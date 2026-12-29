#import <stdatomic.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <dlfcn.h>
#import <math.h>

static NSString *const RemoteBundleID = @"com.microsoft.rdc.macos";
static const float SwipeDistance = 0.16f;
static const float AxisRatio = 1.5f;
static const CGEventFlags ShortcutModifiers = kCGEventFlagMaskCommand |
    kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift;

typedef NS_ENUM(NSInteger, Swipe) { SwipeUp, SwipeDown, SwipeLeft, SwipeRight, SwipeCount };

static NSString *const SideSwipeKey = @"SwipeSides";
static NSString *const SwipeKeys[SwipeCount] = {
    [SwipeUp] = @"SwipeUp", [SwipeDown] = @"SwipeDown",
    [SwipeLeft] = SideSwipeKey, [SwipeRight] = SideSwipeKey
};
static BOOL SwipeEnabled(Swipe swipe) {
    return [NSUserDefaults.standardUserDefaults boolForKey:SwipeKeys[swipe]];
}

// MultitouchSupport's undocumented contact record. The normalized position
// comes before the size and device-specific fields.
typedef struct { float x, y; } MTPoint;
typedef struct { MTPoint position, velocity; } MTVector;
typedef struct {
    int32_t frame;
    double timestamp;
    int32_t identifier, state, fingerID, handID;
    MTVector normalized;
    float size;
    int32_t reserved;
    float angle, majorAxis, minorAxis;
    MTVector absolute;
    int32_t reserved2[2];
    float density;
} MTContact;
_Static_assert(sizeof(MTContact) == 96, "Unexpected contact record layout");

typedef int (*ContactCallback)(void *, MTContact *, int, double, int);
typedef CFArrayRef (*CreateDeviceList)(void);
typedef void (*RegisterCallback)(void *, ContactCallback);
typedef void (*StartDevice)(void *, int);

@interface Controller : NSObject <NSApplicationDelegate, NSMenuItemValidation>
@property NSStatusItem *status;
@property NSMenuItem *toggle;
@property NSButton *delayToggle;
@property NSTextField *delayLabel;
@property NSStepper *delayStepper;
@property NSTextField *trackpadStatus;
@property NSTextField *keyboardStatus;
@property CFMachPortRef tap;
@property CFArrayRef devices;
@property BOOL enabled;
- (pid_t)remotePID;
- (void)performSwipe:(Swipe)swipe;
- (void)exitFullScreen;
@end

static Controller *controller;
// Whole tenths keep the stepper and the zero/off boundary exact.
static NSString *const DelayKey = @"FocusDelayTenths";
static NSString *const LastDelayKey = @"LastFocusDelayTenths";
static const NSInteger MaxDelay = 600;
static NSInteger DelayTenths(void) {
    NSInteger ticks = [NSUserDefaults.standardUserDefaults integerForKey:DelayKey];
    return MAX(0, MIN(ticks, MaxDelay));
}

// Use the same monotonic deadline for Tab presses and four-finger contact starts.
static NSTimeInterval macSwitcherUntil;
static _Atomic(NSTimeInterval) contactStart;
static void RecordActivation(BOOL windowsFront, NSTimeInterval now) {
    NSInteger ticks = windowsFront ? DelayTenths() : 0;
    macSwitcherUntil = ticks ? now + ticks / 10.0 : 0;
}

static atomic_bool fourContacts;
static atomic_int verticalDirection;
static unsigned int contactCount, dockCount, blockedCount, sentCount;
static void ReportGestures(void) {
    NSString *summary = [NSString stringWithFormat:
        @"Four-finger starts %u · Dock swipes %u · Filtered %u · Shortcuts sent %u",
        contactCount, dockCount, blockedCount, sentCount];
    [NSUserDefaults.standardUserDefaults setObject:summary forKey:@"GestureStatus"];
}

// Undocumented Dock swipe fields, as described by github.com/oomol-lab/dockswipe.
// Decide once at the start so we never drop just the end of a Mac transition.
static BOOL FilterDockSwipe(int axis, int phase, BOOL remote, BOOL four) {
    static BOOL filtered;
    if (axis != 1 && axis != 2) return NO;
    if (phase == 1) {
        // Both horizontal directions share a switch. Only vertical swipes
        // need a direction estimate before the shortcut threshold is reached.
        BOOL mapped;
        if (axis == 1) {
            mapped = [NSUserDefaults.standardUserDefaults boolForKey:SideSwipeKey];
        } else {
            int direction = atomic_load(&verticalDirection);
            mapped = direction < 0 ? SwipeEnabled(SwipeDown) :
                direction > 0 ? SwipeEnabled(SwipeUp) :
                (SwipeEnabled(SwipeDown) && SwipeEnabled(SwipeUp));
        }
        filtered = remote && four && atomic_load(&contactStart) >= macSwitcherUntil && mapped;
        if (remote) {
            dockCount++;
            if (filtered) blockedCount++;
            ReportGestures();
        }
    }
    BOOL drop = filtered;
    if (phase == 4 || phase == 8) filtered = NO;
    return drop;
}

static void PostKey(pid_t pid, CGKeyCode key, BOOL down, CGEventFlags flags,
                    BOOL modifier) {
    CGEventRef event = CGEventCreateKeyboardEvent(NULL, key, down);
    if (!event) return;
    if (modifier) CGEventSetType(event, kCGEventFlagsChanged);
    if (flags & kCGEventFlagMaskCommand) flags |= NX_DEVICELCMDKEYMASK;
    if (flags & kCGEventFlagMaskControl) flags |= NX_DEVICELCTLKEYMASK;
    if (flags & kCGEventFlagMaskShift) flags |= NX_DEVICELSHIFTKEYMASK;
    if (flags & kCGEventFlagMaskAlternate) flags |= NX_DEVICELALTKEYMASK;
    CGEventSetFlags(event, flags);
    CGEventPostToPid(pid, event);
    CFRelease(event);
}

static void ChangeModifiers(pid_t pid, CGEventFlags from, CGEventFlags to) {
    const struct { CGEventFlags flag; CGKeyCode key; } modifiers[] = {
        { kCGEventFlagMaskCommand, kVK_Command },
        { kCGEventFlagMaskControl, kVK_Control },
        { kCGEventFlagMaskAlternate, kVK_Option },
        { kCGEventFlagMaskShift, kVK_Shift }
    };
    // Release replaced modifiers before pressing the shortcut's modifiers.
    for (int press = 0; press <= 1; press++) {
        for (size_t index = 0; index < sizeof(modifiers) / sizeof(modifiers[0]); index++) {
            CGEventFlags flag = modifiers[index].flag;
            if ((from & flag) == (to & flag) || !!(to & flag) != press) continue;
            from ^= flag;
            PostKey(pid, modifiers[index].key, press, from, YES);
        }
    }
}

static void SendKey(pid_t pid, CGKeyCode key, CGEventFlags flags, CGEventFlags held) {
    ChangeModifiers(pid, held, flags);
    PostKey(pid, key, YES, flags, NO);
    PostKey(pid, key, NO, flags, NO);
    ChangeModifiers(pid, flags, held);
}

static int ReadContacts(void *device, MTContact *contacts, int count,
                        double timestamp, int frame) {
    static void *activeDevice;
    static float startX, startY;
    static BOOL fired;
    if (count != 4 || !contacts) {
        if (activeDevice == device) {
            activeDevice = NULL;
            atomic_store(&fourContacts, false);
        }
        return 0;
    }
    float x = 0, y = 0;
    for (int index = 0; index < count; index++) {
        x += contacts[index].normalized.position.x / 4;
        y += contacts[index].normalized.position.y / 4;
    }
    if (activeDevice != device) {
        activeDevice = device;
        atomic_store(&verticalDirection, 0);
        atomic_store(&contactStart, NSProcessInfo.processInfo.systemUptime);
        atomic_store(&fourContacts, true);
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([controller remotePID]) {
                contactCount++;
                ReportGestures();
            }
        });
        startX = x;
        startY = y;
        fired = NO;
        return 0;
    }
    if (fired) return 0;

    float dx = x - startX, dy = y - startY;
    // The Dock starts tracking before the full shortcut threshold.
    if (fabsf(dy) > 0.002f) atomic_store(&verticalDirection, dy < 0 ? -1 : 1);
    Swipe swipe;
    if (fabsf(dy) > SwipeDistance && fabsf(dy) > fabsf(dx) * AxisRatio) {
        swipe = dy > 0 ? SwipeUp : SwipeDown;
    } else if (fabsf(dx) > SwipeDistance && fabsf(dx) > fabsf(dy) * AxisRatio) {
        swipe = dx < 0 ? SwipeLeft : SwipeRight;
    } else {
        return 0;
    }
    fired = YES;
    // Capture this gesture's start before the next contact frame can replace it.
    NSTimeInterval began = atomic_load(&contactStart);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (began >= macSwitcherUntil) [controller performSwipe:swipe];
    });
    return 0;
}

typedef struct {
    CGKeyCode key;
    BOOL shift;
    NSString *preference;
    NSString *title;
} Shortcut;

static const Shortcut shortcuts[] = {
    {kVK_ANSI_A, NO, @"MapSelectAll", @"⌘A   Select All"},
    {kVK_ANSI_C, NO, @"MapCopy", @"⌘C   Copy"},
    {kVK_ANSI_V, NO, @"MapPaste", @"⌘V   Paste"},
    {kVK_ANSI_X, NO, @"MapCut", @"⌘X   Cut"},
    {kVK_ANSI_Z, NO, @"MapUndo", @"⌘Z   Undo"},
    {kVK_ANSI_Z, YES, @"MapRedo", @"⇧⌘Z   Redo"},
    {kVK_ANSI_S, NO, @"MapSave", @"⌘S   Save"},
    {kVK_ANSI_F, NO, @"MapFind", @"⌘F   Find"},
    {kVK_ANSI_W, NO, @"MapCloseTab", @"⌘W   Close Tab"},
    {kVK_ANSI_T, NO, @"MapNewTab", @"⌘T   New Tab"},
    {kVK_ANSI_T, YES, @"MapReopenTab", @"⇧⌘T   Reopen Closed Tab"},
    {kVK_Tab, NO, @"MapSwitchApps", @"⌘Tab   Switch Apps"}
};
static const NSInteger shortcutCount = sizeof(shortcuts) / sizeof(shortcuts[0]);

static const Shortcut *ShortcutForKey(CGKeyCode key, CGEventFlags mods) {
    if ((mods & ~kCGEventFlagMaskShift) != kCGEventFlagMaskCommand) return NULL;
    if (key == kVK_Tab && NSProcessInfo.processInfo.systemUptime < macSwitcherUntil)
        return NULL;
    for (NSInteger i = 0; i < shortcutCount; i++) {
        const Shortcut *entry = &shortcuts[i];
        if (entry->key != key) continue;
        if (key != kVK_Tab && entry->shift != !!(mods & kCGEventFlagMaskShift)) continue;
        return [NSUserDefaults.standardUserDefaults boolForKey:entry->preference] ? entry : NULL;
    }
    return NULL;
}

// Delay Command until we know whether Windows should see Win, Alt or Ctrl.
static pid_t commandTarget;
static CGKeyCode commandKey;
static CGKeyCode mappedModifier;
static CGEventRef pendingCommand;

// Windows App can distinguish left/right modifiers. Replace both the
// generic Command bit and the device-specific bits on every chord event.
static CGEventFlags MappedFlags(CGEventRef event, CGKeyCode modifier) {
    CGEventFlags flags = CGEventGetFlags(event);
    flags &= ~(kCGEventFlagMaskCommand | NX_DEVICELCMDKEYMASK | NX_DEVICERCMDKEYMASK);
    if (modifier == kVK_Option) return flags | kCGEventFlagMaskAlternate | NX_DEVICELALTKEYMASK;
    if (modifier == kVK_Control) return flags | kCGEventFlagMaskControl | NX_DEVICELCTLKEYMASK;
    return flags;
}

// Windows Redo is Ctrl+Y. Bracket a complete Y press with Shift up/down
// so the physical Shift and Command keys can be released in either order.
static void PostRedo(CGEventTapProxy proxy, CGEventRef original) {
    CGEventFlags held = MappedFlags(original, kVK_Control);
    CGEventFlags ctrl = held & ~(kCGEventFlagMaskShift | NX_DEVICELSHIFTKEYMASK | NX_DEVICERSHIFTKEYMASK);
    CGKeyCode shift = (held & NX_DEVICERSHIFTKEYMASK) ? kVK_RightShift : kVK_Shift;
    CGEventRef modifier = CGEventCreateCopy(pendingCommand);
    CGEventRef y = CGEventCreateKeyboardEvent(NULL, kVK_ANSI_Y, true);
    if (modifier && y) {
        CGEventSetIntegerValueField(modifier, kCGKeyboardEventKeycode, shift);
        CGEventSetFlags(modifier, ctrl);
        CGEventTapPostEvent(proxy, modifier);
        CGEventSetFlags(y, ctrl);
        CGEventTapPostEvent(proxy, y);
        CGEventSetType(y, kCGEventKeyUp);
        CGEventTapPostEvent(proxy, y);
        CGEventSetFlags(modifier, held);
        CGEventTapPostEvent(proxy, modifier);
    }
    if (modifier) CFRelease(modifier);
    if (y) CFRelease(y);
}

static void FinishCommand(CGEventFlags remaining) {
    if (mappedModifier) PostKey(commandTarget, mappedModifier, NO, remaining, YES);
    if (pendingCommand) CFRelease(pendingCommand);
    pendingCommand = NULL;
    mappedModifier = 0;
    commandTarget = 0;
}

static CGEventRef HandleKey(CGEventTapProxy proxy, CGEventType type,
                            CGEventRef event, void *context) {
    static BOOL consumeEscapeUp, consumeRedoUp;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        FinishCommand(0);
        consumeEscapeUp = consumeRedoUp = NO;
        CGEventTapEnable(controller.tap, true);
        return event;
    }
    if (type == 30) {
        if (CGEventGetIntegerValueField(event, (CGEventField)110) != 23) return event;
        int axis = (int)CGEventGetIntegerValueField(event, (CGEventField)123);
        int phase = (int)CGEventGetIntegerValueField(event, (CGEventField)132);
        return FilterDockSwipe(axis, phase, [controller remotePID] != 0,
                               atomic_load(&fourContacts)) ? NULL : event;
    }
    CGKeyCode key = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (key == kVK_ANSI_Z && consumeRedoUp && type == kCGEventKeyUp) {
        consumeRedoUp = NO;
        return NULL;
    }
    if (type == kCGEventKeyDown && key == kVK_ANSI_Z && consumeRedoUp) {
        if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) return NULL;
        consumeRedoUp = NO;
    }
    if (type == kCGEventKeyUp) {
        if (mappedModifier && commandTarget == [controller remotePID])
            CGEventSetFlags(event, MappedFlags(event, mappedModifier));
        if (key == kVK_Escape && consumeEscapeUp) { consumeEscapeUp = NO; return NULL; }
        return event;
    }
    pid_t pid = [controller remotePID];
    if (commandTarget && commandTarget != pid) FinishCommand(0);
    if (!pid) return event;

    CGEventFlags mods = CGEventGetFlags(event) & ShortcutModifiers;
    CGEventFlags other = mods & ~kCGEventFlagMaskCommand;
    BOOL changed = type == kCGEventFlagsChanged;
    if (changed && (key == kVK_Command || key == kVK_RightCommand)) {
        if (mods & kCGEventFlagMaskCommand) {
            if (other & ~kCGEventFlagMaskShift) return event;
            if (!commandTarget) {
                pendingCommand = CGEventCreateCopy(event);
                if (!pendingCommand) return event;
                commandKey = key;
                commandTarget = pid;
            }
            return NULL;
        }
        if (!commandTarget) return event;
        if (mappedModifier) {
            // Release the same modifier that replaced Command.
            CGEventSetIntegerValueField(event, kCGKeyboardEventKeycode, mappedModifier);
            CGEventSetFlags(event, MappedFlags(event, 0));
            mappedModifier = 0;
        } else {
            CGEventTapPostEvent(proxy, pendingCommand);
        }
        FinishCommand(mods);
        return event;
    }
    if (commandTarget) {
        if (changed && (key == kVK_Shift || key == kVK_RightShift)) {
            CGEventSetFlags(event, MappedFlags(event, mappedModifier));
            return event;
        }
        const Shortcut *shortcut = type == kCGEventKeyDown ? ShortcutForKey(key, mods) : NULL;
        CGKeyCode next = shortcut ? (key == kVK_Tab ? kVK_Option : kVK_Control) : 0;
        // Allow multiple shortcuts while Command stays physically held.
        if (mappedModifier && next != mappedModifier) {
            CGEventSetFlags(pendingCommand, MappedFlags(event, 0));
            CGEventTapPostEvent(proxy, pendingCommand);
            mappedModifier = 0;
        }
        if (next) {
            if (!mappedModifier) {
                CGEventSetIntegerValueField(pendingCommand, kCGKeyboardEventKeycode, next);
                CGEventSetFlags(pendingCommand, MappedFlags(event, next));
                CGEventTapPostEvent(proxy, pendingCommand);
                mappedModifier = next;
            }
            if (shortcut->key == kVK_ANSI_Z && shortcut->shift) {
                PostRedo(proxy, event);
                consumeRedoUp = YES;
                return NULL;
            }
            CGEventSetFlags(event, MappedFlags(event, next));
            return event;
        }
        // Restore normal Command behavior for other shortcuts and clicks.
        CGEventSetIntegerValueField(pendingCommand, kCGKeyboardEventKeycode, commandKey);
        CGEventSetFlags(pendingCommand, CGEventGetFlags(event));
        CGEventTapPostEvent(proxy, pendingCommand);
        FinishCommand(other);
    }
    if (type != kCGEventKeyDown) return event;
    if (key == kVK_Escape && mods == (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate)) {
        consumeEscapeUp = YES;
        if (!CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) {
            dispatch_async(dispatch_get_main_queue(), ^{ [controller exitFullScreen]; });
        }
        return NULL;
    }
    return event;
}

// A monochrome template lets macOS handle light, dark and selected states.
static NSImage *MenuIcon(BOOL enabled, BOOL needsAttention) {
    NSImage *icon = [NSImage imageWithSize:NSMakeSize(18, 18) flipped:NO
        drawingHandler:^BOOL(NSRect bounds) {
            [NSColor.blackColor set];
            // The lower-right pane becomes the current control indicator.
            NSRect panes[] = {NSMakeRect(1, 10, 6.5, 6.5),
                              NSMakeRect(9, 10, 6.5, 6.5),
                              NSMakeRect(1, 2, 6.5, 6.5)};
            for (int i = 0; i < 3; i++) {
                [[NSBezierPath bezierPathWithRoundedRect:panes[i] xRadius:0.85 yRadius:0.85] fill];
            }
            if (needsAttention) {
                [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(11, 4, 2.5, 5)
                                                xRadius:1 yRadius:1] fill];
                [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(11, 0.5, 2.5, 2.5)] fill];
            } else if (enabled) {
                NSBezierPath *pointer = [NSBezierPath bezierPath];
                [pointer moveToPoint:NSMakePoint(9, 8.75)];
                [pointer lineToPoint:NSMakePoint(17.5, 5.25)];
                [pointer lineToPoint:NSMakePoint(14, 4.25)];
                [pointer lineToPoint:NSMakePoint(16.75, 1.5)];
                [pointer lineToPoint:NSMakePoint(15.25, 0)];
                [pointer lineToPoint:NSMakePoint(12.5, 2.75)];
                [pointer lineToPoint:NSMakePoint(11.5, 0)];
                [pointer closePath];
                [pointer fill];
            } else {
                for (int x = 9; x <= 13; x += 4) {
                    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x, 2, 2.5, 6.5)
                                                    xRadius:0.6 yRadius:0.6] fill];
                }
            }
            return YES;
        }];
    icon.template = YES;
    return icon;
}

@implementation Controller
- (pid_t)remotePID {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    return self.enabled && [front.bundleIdentifier isEqualToString:RemoteBundleID]
        ? front.processIdentifier : 0;
}

- (void)performSwipe:(Swipe)swipe {
    pid_t pid = [self remotePID];
    if (!pid || !SwipeEnabled(swipe)) return;
    CGEventFlags held = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & ShortcutModifiers;
    sentCount++;
    ReportGestures();
    if (swipe == SwipeDown) {
        SendKey(pid, kVK_Escape, 0, held);
        return;
    }
    // Match the destination desktop to the swipe direction.
    CGKeyCode key = swipe == SwipeUp ? kVK_Tab :
        swipe == SwipeLeft ? kVK_LeftArrow : kVK_RightArrow;
    CGEventFlags flags = kCGEventFlagMaskCommand;
    if (swipe != SwipeUp) flags |= kCGEventFlagMaskControl;
    SendKey(pid, key, flags, held);
}

- (void)exitFullScreen {
    pid_t pid = [self remotePID];
    if (!pid) return;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef window = NULL;
    AXError result = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window);
    if (result == kAXErrorSuccess && window) {
        result = AXUIElementSetAttributeValue((AXUIElementRef)window,
                                               CFSTR("AXFullScreen"), kCFBooleanFalse);
        CFRelease(window);
    }
    CFRelease(app);
    if (result != kAXErrorSuccess) {
        // Release the remaps so the normal Mac escape routes are available.
        self.enabled = NO;
        [self updateMenu];
    }
}

- (void)updateMenu {
    self.toggle.title = self.enabled ? @"Disable" : @"Enable";
    NSButton *toggleButton = (NSButton *)self.toggle.view.subviews.firstObject;
    toggleButton.title = self.toggle.title;
    toggleButton.enabled = self.tap != NULL;
    NSStatusBarButton *button = self.status.button;
    button.image = MenuIcon(self.enabled, !self.tap || !self.devices);
    button.imagePosition = NSImageOnly;
    button.toolTip = [@"Remote Controls · " stringByAppendingString:self.statusSummary];
    [button setAccessibilityLabel:button.toolTip];
    // Publish only the displayed state, never input events.
    [NSUserDefaults.standardUserDefaults setObject:@{
        @"pid": @(NSProcessInfo.processInfo.processIdentifier),
        @"summary": [self statusSummary],
        @"delay": [NSString stringWithFormat:@"Focus delay · %@", self.delayLabel.stringValue],
        @"swipes": [NSString stringWithFormat:@"Four-finger shortcuts · Up %@ · Down %@ · Left & Right %@",
                     SwipeEnabled(SwipeUp) ? @"on" : @"off",
                     SwipeEnabled(SwipeDown) ? @"on" : @"off",
                     SwipeEnabled(SwipeRight) ? @"on" : @"off"]
    } forKey:@"MenuStatus"];
}

- (NSString *)statusSummary {
    return [NSString stringWithFormat:@"%@ · %@ · Remapping %@",
            self.trackpadStatus.stringValue, self.keyboardStatus.stringValue, self.enabled ? @"active" : @"paused"];
}

- (NSMenuItem *)statusSection {
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *name = version.length ? [NSString stringWithFormat:@"Remote Controls (v%@)", version]
                                    : @"Remote Controls";
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:name action:NULL keyEquivalent:@""];
    item.enabled = NO;
    NSView *panel = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 174, 79)];
    NSTextField *title = [NSTextField labelWithString:name];
    title.font = [NSFont systemFontOfSize:NSFont.systemFontSize weight:NSFontWeightSemibold];
    title.frame = NSMakeRect(10, 57, ceil(title.intrinsicContentSize.width), 19);
    [panel addSubview:title];
    NSTextField *heading = [NSTextField labelWithString:@"Status:"];
    self.trackpadStatus = [NSTextField labelWithString:@""];
    self.keyboardStatus = [NSTextField labelWithString:@""];
    CGFloat y = 37;
    for (NSTextField *line in @[heading, self.trackpadStatus, self.keyboardStatus]) {
        line.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize
                                    weight:line == heading ? NSFontWeightSemibold : NSFontWeightRegular];
        line.textColor = NSColor.secondaryLabelColor;
        line.selectable = NO;
        CGFloat x = line == heading ? 16 : 27;
        line.frame = NSMakeRect(x, y, NSWidth(panel.frame) - x - 8, 16);
        line.autoresizingMask = NSViewWidthSizable;
        [panel addSubview:line];
        y -= 17;
    }
    item.view = panel;
    return item;
}

// A control inside a menu item handles clicks without ending menu tracking.
// Keep the item's action too, for standard keyboard activation.
- (void)clickSetting:(NSButton *)button {
    NSMenuItem *item = button.enclosingMenuItem;
    if (item && [self validateMenuItem:item]) {
        [NSApp sendAction:item.action to:item.target from:item];
    }
}

- (void)addControlToItem:(NSMenuItem *)item checkbox:(BOOL)checkbox {
    NSButton *button = checkbox
        ? [NSButton checkboxWithTitle:item.title target:self action:@selector(clickSetting:)]
        : [NSButton buttonWithTitle:@"Disable" target:self action:@selector(clickSetting:)];
    if (!checkbox) {
        button.bordered = NO;
        button.alignment = NSTextAlignmentLeft;
    }
    button.font = [NSFont menuFontOfSize:0];
    button.state = item.state;
    button.toolTip = item.toolTip;
    CGFloat width = MAX(165, ceil(button.intrinsicContentSize.width) + 28);
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, width, 26)];
    button.frame = NSMakeRect(10, 0, width - 18, 26);
    button.autoresizingMask = NSViewWidthSizable;
    [row addSubview:button];
    item.view = row;
}

- (void)refreshDelay {
    NSInteger ticks = DelayTenths();
    self.delayToggle.state = ticks ? NSControlStateValueOn : NSControlStateValueOff;
    self.delayStepper.integerValue = ticks;
    self.delayLabel.stringValue = ticks ? [NSString stringWithFormat:@"%.1f s", ticks / 10.0] : @"0 s · Off";
    self.delayStepper.accessibilityValueDescription = self.delayLabel.stringValue;
}

- (void)changeDelay:(NSControl *)sender {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSInteger ticks = self.delayStepper.integerValue;
    if (sender == self.delayToggle) {
        ticks = self.delayToggle.state == NSControlStateValueOn
            ? [defaults integerForKey:LastDelayKey] : 0;
    }
    [defaults setInteger:ticks forKey:DelayKey];
    if (ticks > 0) [defaults setInteger:ticks forKey:LastDelayKey];
    else macSwitcherUntil = 0;
    [self refreshDelay];
    [self updateMenu];
}

- (NSMenuItem *)delaySetting {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:@"Focus Delay" action:NULL keyEquivalent:@""];
    NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 226, 34)];
    self.delayToggle = [NSButton checkboxWithTitle:@"Focus Delay" target:self action:@selector(changeDelay:)];
    self.delayToggle.font = [NSFont menuFontOfSize:0];
    self.delayToggle.frame = NSMakeRect(10, 4, 120, 26);
    self.delayLabel = [NSTextField labelWithString:@""];
    self.delayLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    self.delayLabel.alignment = NSTextAlignmentRight;
    self.delayLabel.frame = NSMakeRect(130, 9, 60, 17);
    self.delayStepper = [[NSStepper alloc] initWithFrame:NSMakeRect(196, 3, 20, 28)];
    self.delayStepper.minValue = 0;
    self.delayStepper.maxValue = MaxDelay;
    self.delayStepper.increment = 1;
    self.delayStepper.valueWraps = NO;
    self.delayStepper.target = self;
    self.delayStepper.action = @selector(changeDelay:);
    self.delayStepper.accessibilityLabel = @"Focus delay in seconds";
    for (NSControl *control in @[self.delayToggle, self.delayLabel, self.delayStepper]) {
        control.toolTip = @"Keep ⌘Tab and four-finger swipes on the Mac after Windows App gains focus. Set to 0 to disable.";
        [row addSubview:control];
    }
    item.view = row;
    [self refreshDelay];
    return item;
}

- (void)toggleShortcut:(NSMenuItem *)item {
    NSString *preference = shortcuts[item.tag].preference;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    BOOL enabled = ![defaults boolForKey:preference];
    [defaults setBool:enabled forKey:preference];
    item.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [(NSButton *)item.view.subviews.firstObject setState:item.state];
}

- (NSMenu *)shortcutMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Keyboard Shortcuts"];
    menu.showsStateColumn = NO;
    for (NSInteger i = 0; i < shortcutCount; i++) {
        const Shortcut *entry = &shortcuts[i];
        NSMenuItem *item = [menu addItemWithTitle:entry->title
            action:@selector(toggleShortcut:) keyEquivalent:@""];
        item.target = self;
        item.tag = i;
        item.state = [NSUserDefaults.standardUserDefaults boolForKey:entry->preference]
            ? NSControlStateValueOn : NSControlStateValueOff;
        if (entry->key == kVK_Tab) item.toolTip = @"Command + Tab and Shift + Command + Tab stay on the Mac during the focus delay.";
        [self addControlToItem:item checkbox:YES];
    }
    return menu;
}

- (void)toggleSwipe:(NSMenuItem *)item {
    Swipe swipe = item.tag;
    BOOL enabled = !SwipeEnabled(swipe);
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:SwipeKeys[swipe]];
    item.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [(NSButton *)item.view.subviews.firstObject setState:item.state];
    [self updateMenu];
}

- (NSMenu *)swipeMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Four-Finger Swipes"];
    menu.showsStateColumn = NO;
    NSArray *labels = @[@"Swipe Up — Task View",
                        @"Swipe Down — Escape",
                        @"Swipe Left & Right — Switch Desktops"];
    for (Swipe swipe = SwipeUp; swipe < (NSInteger)labels.count; swipe++) {
        NSMenuItem *item = [menu addItemWithTitle:labels[swipe]
            action:@selector(toggleSwipe:) keyEquivalent:@""];
        item.target = self;
        item.tag = swipe;
        item.state = SwipeEnabled(swipe) ? NSControlStateValueOn : NSControlStateValueOff;
        [self addControlToItem:item checkbox:YES];
    }
    return menu;
}

- (void)toggleEnabled:(id)sender {
    FinishCommand(0);
    self.enabled = !self.enabled;
    [self updateMenu];
}

- (void)requestPermissions:(id)sender {
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{
        (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES
    });
    if (!CGPreflightListenEventAccess()) CGRequestListenEventAccess();
    [self startKeyboard];
}

- (void)startKeyboard {
    if (!self.tap) {
        self.tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap,
                                    kCGEventTapOptionDefault,
                                    CGEventMaskBit(30) | CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
                                    CGEventMaskBit(kCGEventFlagsChanged) | CGEventMaskBit(kCGEventLeftMouseDown) |
                                    CGEventMaskBit(kCGEventRightMouseDown) | CGEventMaskBit(kCGEventOtherMouseDown),
                                    HandleKey, NULL);
        if (self.tap) {
            CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, self.tap, 0);
            CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
            CFRelease(source);
        }
    }
    self.trackpadStatus.stringValue = self.devices ? @"Trackpad = ready" : @"Trackpad = unavailable";
    self.keyboardStatus.stringValue = self.tap ? @"Keyboard = ready" : @"Keyboard = needs permission";
    NSView *panel = self.keyboardStatus.superview;
    CGFloat width = MAX(self.trackpadStatus.intrinsicContentSize.width,
                        self.keyboardStatus.intrinsicContentSize.width);
    CGFloat titleWidth = NSMaxX(panel.subviews.firstObject.frame) + 10;
    [panel setFrameSize:NSMakeSize(MAX(titleWidth, ceil(width) + 41), 79)];
    // Avoid enabling gestures before the emergency keyboard shortcut works.
    if (!self.tap) self.enabled = NO;
    [self updateMenu];
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    return item != self.toggle || self.tap != NULL;
}

- (void)startTrackpad {
    void *library = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport",
                           RTLD_NOW | RTLD_LOCAL);
    if (!library) return;
    CreateDeviceList create = (CreateDeviceList)dlsym(library, "MTDeviceCreateList");
    RegisterCallback attach = (RegisterCallback)dlsym(library, "MTRegisterContactFrameCallback");
    StartDevice start = (StartDevice)dlsym(library, "MTDeviceStart");
    if (!create || !attach || !start) return;
    CFArrayRef devices = create();
    if (!devices) return;
    CFIndex count = CFArrayGetCount(devices);
    if (!count) { CFRelease(devices); return; }
    self.devices = devices;
    for (CFIndex index = 0; index < count; index++) {
        void *device = (void *)CFArrayGetValueAtIndex(devices, index);
        attach(device, ReadContacts);
        start(device, 0);
    }
}

- (void)focusChanged:(NSNotification *)notification {
    NSRunningApplication *app = notification.userInfo[NSWorkspaceApplicationKey];
    RecordActivation([app.bundleIdentifier isEqualToString:RemoteBundleID],
                     NSProcessInfo.processInfo.systemUptime);
    if (commandTarget && commandTarget != [self remotePID]) FinishCommand(0);
}

- (void)openRepository:(id)sender {
    NSURL *url = [NSURL URLWithString:@"https://github.com/rettyboi/remote-controls"];
    if (![NSWorkspace.sharedWorkspace openURL:url]) NSBeep();
}

- (void)quitHelper:(id)sender {
    [NSApp terminate:sender];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    FinishCommand(0);
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![defaults objectForKey:SideSwipeKey]) {
        BOOL sides = [defaults boolForKey:@"SwipeLeft"] || [defaults boolForKey:@"SwipeRight"];
        [defaults setBool:sides forKey:SideSwipeKey];
    }
    [defaults registerDefaults:@{
        DelayKey: @10, LastDelayKey: @10,
        SwipeKeys[SwipeUp]: @YES, SwipeKeys[SwipeDown]: @YES
    }];
    NSMutableDictionary *keyboardDefaults = [NSMutableDictionary dictionary];
    for (NSInteger i = 0; i < shortcutCount; i++) keyboardDefaults[shortcuts[i].preference] = @YES;
    [NSUserDefaults.standardUserDefaults registerDefaults:keyboardDefaults];
    self.enabled = ![NSUserDefaults.standardUserDefaults boolForKey:@"StartPaused"];
    self.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] init];
    self.status.menu = menu;
    menu.showsStateColumn = NO;
    [menu addItem:[self statusSection]];
    [menu addItem:NSMenuItem.separatorItem];
    self.toggle = [menu addItemWithTitle:@"" action:@selector(toggleEnabled:) keyEquivalent:@""];
    self.toggle.target = self;
    [self addControlToItem:self.toggle checkbox:NO];
    [menu addItemWithTitle:@"Git Repo" action:@selector(openRepository:)
             keyEquivalent:@""].target = self;

    NSMenu *settings = [[NSMenu alloc] initWithTitle:@"Settings"];
    [menu addItemWithTitle:settings.title action:NULL keyEquivalent:@""].submenu = settings;
    NSMenu *keyboard = [self shortcutMenu];
    [settings addItemWithTitle:keyboard.title action:NULL keyEquivalent:@""].submenu = keyboard;
    NSMenu *swipes = [self swipeMenu];
    [settings addItemWithTitle:swipes.title action:NULL keyEquivalent:@""].submenu = swipes;
    [settings addItem:[self delaySetting]];
    [settings addItemWithTitle:@"Check Input Permissions" action:@selector(requestPermissions:)
                 keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Quit" action:@selector(quitHelper:) keyEquivalent:@"q"].target = self;
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self
        selector:@selector(focusChanged:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    ReportGestures();
    [self startTrackpad];
    [self startKeyboard];
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc == 2 && strcmp(argv[1], "--status") == 0) {
            NSDictionary *state = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"MenuStatus"];
            pid_t pid = [state[@"pid"] intValue];
            NSRunningApplication *app = pid > 0 ?
                [NSRunningApplication runningApplicationWithProcessIdentifier:pid] : nil;
            if (![app.bundleIdentifier isEqualToString:NSBundle.mainBundle.bundleIdentifier]
                || app.terminated || !state[@"summary"]) {
                fprintf(stderr, "No status available from a running Remote Controls app.\n");
                return 1;
            }
            puts([state[@"summary"] UTF8String]);
            if (state[@"delay"]) puts([state[@"delay"] UTF8String]);
            if (state[@"swipes"]) puts([state[@"swipes"] UTF8String]);
            NSString *gestures = [NSUserDefaults.standardUserDefaults stringForKey:@"GestureStatus"];
            if (gestures) puts(gestures.UTF8String);
            return 0;
        }
        if (argc == 2 && strcmp(argv[1], "--check-trackpad") == 0) {
            Controller *probe = [Controller new];
            [probe startTrackpad];
            printf("Trackpads detected: %ld\n", probe.devices ? CFArrayGetCount(probe.devices) : 0);
            return probe.devices ? 0 : 1;
        }
        NSApplication *application = NSApplication.sharedApplication;
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        controller = [Controller new];
        application.delegate = controller;
        [application run];
    }
    return 0;
}
