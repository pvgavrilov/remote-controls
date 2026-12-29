#import <stdatomic.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <dlfcn.h>
#import <math.h>

static NSString *const RemoteBundleID = @"com.microsoft.rdc.macos";
static const float SwipeDistance = 0.16f;
static const float PinchDistance = 0.050f;
static const double ContactGap = 0.09;
static const float AxisRatio = 1.5f;
static const CGEventFlags ShortcutModifiers = kCGEventFlagMaskCommand |
    kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift;

typedef NS_ENUM(NSInteger, Swipe) { SwipeUp, SwipeDown, SwipeLeft, SwipeRight, SpreadOut, PinchIn, SwipeCount };

static NSString *const SideSwipeKey = @"SwipeSides";
static NSString *const SwipeKeys[SwipeCount] = {
    [SwipeUp] = @"SwipeUp", [SwipeDown] = @"SwipeDown",
    [SwipeLeft] = SideSwipeKey, [SwipeRight] = SideSwipeKey,
    [SpreadOut] = @"SpreadOut", [PinchIn] = @"PinchIn"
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

static atomic_int contactCountNow;
static NSString *const FollowKey = @"FollowMacSwipeCounts";
static atomic_int verticalDirection, radialDirection;
static atomic_int horizontalCounts, verticalCounts;

// Trackpad preferences are undocumented. The value 2 enables a system
// swipe. Three-finger mode can leave four-finger recognition enabled too.
static int SwipeCounts(NSDictionary *prefs, NSString *axis) {
    NSNumber *three = prefs[[NSString stringWithFormat:@"TrackpadThreeFinger%@SwipeGesture", axis]];
    NSNumber *four = prefs[[NSString stringWithFormat:@"TrackpadFourFinger%@SwipeGesture", axis]];
    if (!three && !four) return 1 << 4;
    return ((three.integerValue == 2 && ![prefs[@"TrackpadThreeFingerDrag"] boolValue]) ? 1 << 3 : 0)
        | ((four.integerValue == 2 || !four) ? 1 << 4 : 0);
}

static void ReadSwipeSettings(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDictionary *prefs = nil;
    if ([defaults boolForKey:FollowKey]) {
        prefs = [defaults persistentDomainForName:@"com.apple.AppleMultitouchTrackpad"];
        if (!prefs.count) prefs = [defaults persistentDomainForName:@"com.apple.driver.AppleBluetoothMultitouch.trackpad"];
    }
    atomic_store(&horizontalCounts, SwipeCounts(prefs, @"Horiz"));
    atomic_store(&verticalCounts, SwipeCounts(prefs, @"Vert"));
}

static BOOL PinchContactCount(int count) {
    return count >= 3 && count <= 5;
}

static BOOL MatchesAxis(int axis, int count) {
    if (axis == 3) return PinchContactCount(count);
    if (count != 3 && count != 4) return NO;
    int counts = axis == 1 ? atomic_load(&horizontalCounts) : atomic_load(&verticalCounts);
    return (counts & (1 << count)) != 0;
}

static NSString *CountDescription(int counts) {
    if (counts == (1 << 3)) return @"3";
    if (counts == (1 << 4)) return @"4";
    return counts ? @"3 or 4" : @"off";
}

static unsigned int contactCount, dockCount, blockedCount, sentCount;
static unsigned int spreadCount, pinchCount;
static void ReportGestures(void) {
    NSString *summary = [NSString stringWithFormat:
        @"Gesture starts %u · Dock swipes %u · Filtered %u · Shortcuts sent %u · Spread %u · Pinch %u",
        contactCount, dockCount, blockedCount, sentCount, spreadCount, pinchCount];
    [NSUserDefaults.standardUserDefaults setObject:summary forKey:@"GestureStatus"];
}

// Undocumented Dock swipe fields, as described by github.com/oomol-lab/dockswipe.
// Decide once at the start so we never drop just the end of a Mac transition.
static BOOL FilterDockSwipe(int axis, int phase, BOOL remote, BOOL eligible) {
    static BOOL filtered[4];
    if (axis < 1 || axis > 3) return NO;
    if (phase == 1) {
        BOOL mapped;
        if (axis == 1) {
            mapped = [NSUserDefaults.standardUserDefaults boolForKey:SideSwipeKey];
        } else {
            // The Dock starts tracking before the shortcut threshold is reached.
            int direction = axis == 3 ? atomic_load(&radialDirection) : atomic_load(&verticalDirection);
            Swipe negative = axis == 3 ? PinchIn : SwipeDown;
            Swipe positive = axis == 3 ? SpreadOut : SwipeUp;
            mapped = direction < 0 ? SwipeEnabled(negative) :
                direction > 0 ? SwipeEnabled(positive) :
                (SwipeEnabled(negative) && SwipeEnabled(positive));
        }
        filtered[axis] = remote && eligible && atomic_load(&contactStart) >= macSwitcherUntil && mapped;
        if (remote) {
            dockCount++;
            if (filtered[axis]) blockedCount++;
            ReportGestures();
        }
    }
    BOOL drop = filtered[axis];
    if (phase == 4 || phase == 8) filtered[axis] = NO;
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

typedef struct {
    float x, y, radius;
} ContactGeometry;

static ContactGeometry Geometry(const MTContact *contacts, int count) {
    ContactGeometry g = {0};
    for (int i = 0; i < count; i++) {
        MTPoint p = contacts[i].normalized.position;
        g.x += p.x / count;
        g.y += p.y / count;
    }
    for (int i = 0; i < count; i++) {
        MTPoint p = contacts[i].normalized.position;
        g.radius += hypotf(p.x - g.x, p.y - g.y) / count;
    }
    return g;
}

static int ReadContacts(void *device, MTContact *contacts, int count,
                        double timestamp, int frame) {
    static void *activeDevice;
    static ContactGeometry previous;
    static float dx, dy, dr;
    static double lastSample;
    static BOOL fired;
    if (!contacts || !PinchContactCount(count)) {
        if (activeDevice == device) {
            atomic_store(&contactCountNow, 0);
            // A brief drop to two contacts can occur when fingertips meet.
            // Never count movement during a two-finger zoom.
            if (!contacts || count != 2 || timestamp - lastSample > ContactGap)
                activeDevice = NULL;
        }
        return 0;
    }
    ContactGeometry current = Geometry(contacts, count);
    int previousCount = atomic_load(&contactCountNow);
    BOOL newGesture = activeDevice != device ||
        (!previousCount && timestamp - lastSample > ContactGap);
    lastSample = timestamp;
    if (newGesture || previousCount != count) {
        // Changing the number of fingers moves the centroid without actual
        // motion. Rebase geometry, keeping the distance already travelled.
        previous = current;
        activeDevice = device;
        if (newGesture) {
            dx = dy = dr = 0;
            fired = NO;
            atomic_store(&radialDirection, 0);
            atomic_store(&verticalDirection, 0);
            atomic_store(&contactStart, NSProcessInfo.processInfo.systemUptime);
        }
        atomic_store(&contactCountNow, count);
        if (!newGesture) return 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([controller remotePID]) {
                contactCount++;
                ReportGestures();
            }
        });
        return 0;
    }
    if (fired) return 0;
    dx += current.x - previous.x;
    dy += current.y - previous.y;
    dr += current.radius - previous.radius;
    previous = current;
    // The Dock starts tracking before the full shortcut threshold.
    if (fabsf(dy) > 0.002f) atomic_store(&verticalDirection, dy < 0 ? -1 : 1);
    if (fabsf(dr) > 0.002f) atomic_store(&radialDirection, dr < 0 ? -1 : 1);
    Swipe swipe;
    if (fabsf(dr) > PinchDistance && fabsf(dr) > 0.5f * hypotf(dx, dy)) {
        swipe = dr > 0 ? SpreadOut : PinchIn;
    } else if (fabsf(dy) > SwipeDistance && fabsf(dy) > fabsf(dx) * AxisRatio) {
        swipe = dy > 0 ? SwipeUp : SwipeDown;
    } else if (fabsf(dx) > SwipeDistance && fabsf(dx) > fabsf(dy) * AxisRatio) {
        swipe = dx < 0 ? SwipeLeft : SwipeRight;
    } else {
        return 0;
    }
    int axis = swipe == SwipeUp || swipe == SwipeDown ? 2 :
               swipe == SwipeLeft || swipe == SwipeRight ? 1 : 3;
    if (!MatchesAxis(axis, count)) return 0;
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
    BOOL option;
    NSString *preference;
    NSString *title;
    NSString *group;
} Shortcut;

static const Shortcut shortcuts[] = {
    {kVK_ANSI_A, NO, NO, @"MapSelectAll", @"⌘A   Select All", @"Editing"},
    {kVK_ANSI_C, NO, NO, @"MapCopy", @"⌘C   Copy", @"Editing"},
    {kVK_ANSI_V, NO, NO, @"MapPaste", @"⌘V   Paste", @"Editing"},
    {kVK_ANSI_X, NO, NO, @"MapCut", @"⌘X   Cut", @"Editing"},
    {kVK_ANSI_Z, NO, NO, @"MapUndo", @"⌘Z   Undo", @"Editing"},
    {kVK_ANSI_Z, YES, NO, @"MapRedo", @"⇧⌘Z   Redo", @"Editing"},
    {kVK_ANSI_S, NO, NO, @"MapSave", @"⌘S   Save", @"Editing"},
    {kVK_ANSI_F, NO, NO, @"MapFind", @"⌘F   Find", @"Editing"},
    {kVK_ANSI_P, NO, NO, @"MapPrint", @"⌘P   Print", @"Editing"},
    {kVK_ANSI_L, NO, NO, @"MapAddressBar", @"⌘L   Focus Address Bar", @"Browser"},
    {kVK_ANSI_N, NO, NO, @"MapNewWindow", @"⌘N   New Window", @"Browser"},
    {kVK_ANSI_N, YES, NO, @"MapPrivateWindow", @"⇧⌘N   Private Window", @"Browser"},
    {kVK_ANSI_D, NO, NO, @"MapBookmark", @"⌘D   Bookmark Page", @"Browser"},
    {kVK_ANSI_R, NO, NO, @"MapReload", @"⌘R   Reload", @"Browser"},
    {kVK_ANSI_R, YES, NO, @"MapHardReload", @"⇧⌘R   Hard Refresh", @"Browser"},
    {kVK_ANSI_T, NO, NO, @"MapNewTab", @"⌘T   New Tab", @"Browser"},
    {kVK_ANSI_T, YES, NO, @"MapReopenTab", @"⇧⌘T   Reopen Closed Tab", @"Browser"},
    {kVK_ANSI_W, NO, NO, @"MapCloseTab", @"⌘W   Close Tab", @"Browser"},
    {kVK_ANSI_Equal, NO, NO, @"MapZoomIn", @"⌘+   Zoom In", @"Browser"},
    {kVK_ANSI_Minus, NO, NO, @"MapZoomOut", @"⌘−   Zoom Out", @"Browser"},
    {kVK_ANSI_0, NO, NO, @"MapZoomReset", @"⌘0   Reset Zoom", @"Browser"},
    {kVK_LeftArrow, NO, NO, @"MapLineStart", @"⌘←   Start of Line", @"Navigation"},
    {kVK_RightArrow, NO, NO, @"MapLineEnd", @"⌘→   End of Line", @"Navigation"},
    {kVK_LeftArrow, NO, YES, @"MapPreviousWord", @"⌥←   Previous Word", @"Navigation"},
    {kVK_RightArrow, NO, YES, @"MapNextWord", @"⌥→   Next Word", @"Navigation"},
    {kVK_ANSI_1, NO, NO, @"MapTab1", @"⌘1   Tab 1", @"Navigation"},
    {kVK_ANSI_2, NO, NO, @"MapTab2", @"⌘2   Tab 2", @"Navigation"},
    {kVK_ANSI_3, NO, NO, @"MapTab3", @"⌘3   Tab 3", @"Navigation"},
    {kVK_ANSI_4, NO, NO, @"MapTab4", @"⌘4   Tab 4", @"Navigation"},
    {kVK_ANSI_5, NO, NO, @"MapTab5", @"⌘5   Tab 5", @"Navigation"},
    {kVK_ANSI_6, NO, NO, @"MapTab6", @"⌘6   Tab 6", @"Navigation"},
    {kVK_ANSI_7, NO, NO, @"MapTab7", @"⌘7   Tab 7", @"Navigation"},
    {kVK_ANSI_8, NO, NO, @"MapTab8", @"⌘8   Tab 8", @"Navigation"},
    {kVK_ANSI_9, NO, NO, @"MapTab9", @"⌘9   Last Tab", @"Navigation"},
    {kVK_Tab, NO, NO, @"MapSwitchApps", @"⌘Tab   Next App", @"Application Switching"},
    {kVK_Tab, YES, NO, @"MapSwitchAppsReverse", @"⇧⌘Tab   Previous App", @"Application Switching"},
};
static const NSInteger shortcutCount = sizeof(shortcuts) / sizeof(shortcuts[0]);

static const Shortcut *ShortcutForKey(CGKeyCode key, CGEventFlags mods) {
    CGEventFlags base = mods & ~kCGEventFlagMaskShift;
    if (base != kCGEventFlagMaskCommand && base != kCGEventFlagMaskAlternate) return NULL;
    if (key == kVK_Tab && NSProcessInfo.processInfo.systemUptime < macSwitcherUntil)
        return NULL;
    for (NSInteger i = 0; i < shortcutCount; i++) {
        const Shortcut *entry = &shortcuts[i];
        if (entry->key != key) continue;
        if (entry->option != (base == kCGEventFlagMaskAlternate)) continue;
        // Accept both Command-Equals and Command-Plus on the same physical key.
        if (key != kVK_ANSI_Equal && entry->shift != !!(mods & kCGEventFlagMaskShift)) continue;
        return [NSUserDefaults.standardUserDefaults boolForKey:entry->preference] ? entry : NULL;
    }
    return NULL;
}

// Hold the initial modifier until we know what Windows should receive.
static CGEventFlags sourceFlag;
static BOOL bareNavigation;
static pid_t arrowTargets[2];
static pid_t modifierTarget;
static CGKeyCode sourceKey;
static CGKeyCode mappedModifier;
static CGEventRef pendingModifier;

// Windows App can distinguish left/right modifiers. Replace both the
// generic Command bit and the device-specific bits on every chord event.
static CGEventFlags MappedFlags(CGEventRef event, CGKeyCode modifier) {
    CGEventFlags flags = CGEventGetFlags(event);
    if (sourceFlag == kCGEventFlagMaskAlternate)
        flags &= ~(kCGEventFlagMaskAlternate | NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK);
    else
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
    CGEventRef modifier = CGEventCreateCopy(pendingModifier);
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

static void FinishModifier(CGEventFlags remaining) {
    if (mappedModifier) PostKey(modifierTarget, mappedModifier, NO, remaining, YES);
    if (pendingModifier) CFRelease(pendingModifier);
    pendingModifier = NULL;
    mappedModifier = 0;
    modifierTarget = 0;
    sourceFlag = 0;
    bareNavigation = NO;
}

static CGEventRef HandleKey(CGEventTapProxy proxy, CGEventType type,
                            CGEventRef event, void *context) {
    static BOOL consumeEscapeUp, consumeRedoUp;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        FinishModifier(0);
        consumeEscapeUp = consumeRedoUp = NO;
        CGEventTapEnable(controller.tap, true);
        return event;
    }
    if (type == 30) {
        if (CGEventGetIntegerValueField(event, (CGEventField)110) != 23) return event;
        int axis = (int)CGEventGetIntegerValueField(event, (CGEventField)123);
        int phase = (int)CGEventGetIntegerValueField(event, (CGEventField)132);
        return FilterDockSwipe(axis, phase, [controller remotePID] != 0,
                               MatchesAxis(axis, atomic_load(&contactCountNow))) ? NULL : event;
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
    int arrow = key == kVK_LeftArrow ? 0 : key == kVK_RightArrow ? 1 : -1;
    if (type == kCGEventKeyUp) {
        // Match the rewritten key down even when Command is released first.
        if (arrow >= 0 && arrowTargets[arrow]) {
            if (arrowTargets[arrow] == [controller remotePID])
                CGEventSetIntegerValueField(event, kCGKeyboardEventKeycode, arrow ? kVK_End : kVK_Home);
            arrowTargets[arrow] = 0;
        }
        if ((mappedModifier || bareNavigation) && modifierTarget == [controller remotePID])
            CGEventSetFlags(event, MappedFlags(event, mappedModifier));
        if (key == kVK_Escape && consumeEscapeUp) { consumeEscapeUp = NO; return NULL; }
        return event;
    }
    pid_t pid = [controller remotePID];
    if (modifierTarget && modifierTarget != pid) FinishModifier(0);
    if (!pid) return event;

    CGEventFlags mods = CGEventGetFlags(event) & ShortcutModifiers;
    if (arrow >= 0 && type == kCGEventKeyDown &&
        !CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) arrowTargets[arrow] = 0;
    BOOL isOption = key == kVK_Option || key == kVK_RightOption;
    CGEventFlags physical = isOption ? kCGEventFlagMaskAlternate : kCGEventFlagMaskCommand;
    CGEventFlags other = mods & ~(modifierTarget ? sourceFlag : physical);
    BOOL changed = type == kCGEventFlagsChanged;
    if (changed && (key == kVK_Command || key == kVK_RightCommand || isOption) &&
        (!modifierTarget || physical == sourceFlag)) {
        if (mods & physical) {
            if (isOption && !ShortcutForKey(kVK_LeftArrow, mods) && !ShortcutForKey(kVK_RightArrow, mods))
                return event;
            if (other & ~kCGEventFlagMaskShift) return event;
            if (!modifierTarget) {
                pendingModifier = CGEventCreateCopy(event);
                if (!pendingModifier) return event;
                sourceFlag = physical;
                sourceKey = key;
                modifierTarget = pid;
            }
            return NULL;
        }
        if (!modifierTarget) return event;
        if (bareNavigation) {
            FinishModifier(mods);
            return NULL;
        }
        if (mappedModifier) {
            // Release the same modifier that replaced Command.
            CGEventSetIntegerValueField(event, kCGKeyboardEventKeycode, mappedModifier);
            CGEventSetFlags(event, MappedFlags(event, 0));
            mappedModifier = 0;
        } else {
            CGEventTapPostEvent(proxy, pendingModifier);
        }
        FinishModifier(mods);
        return event;
    }
    if (modifierTarget) {
        if (changed && (key == kVK_Shift || key == kVK_RightShift)) {
            CGEventSetFlags(event, MappedFlags(event, mappedModifier));
            return event;
        }
        const Shortcut *shortcut = type == kCGEventKeyDown ? ShortcutForKey(key, mods) : NULL;
        BOOL lineJump = shortcut && arrow >= 0 && !shortcut->option;
        CGKeyCode next = shortcut && !lineJump ? (key == kVK_Tab ? kVK_Option : kVK_Control) : 0;
        // Allow multiple shortcuts while Command stays physically held.
        if (mappedModifier && next != mappedModifier) {
            CGEventSetFlags(pendingModifier, MappedFlags(event, 0));
            CGEventTapPostEvent(proxy, pendingModifier);
            mappedModifier = 0;
        }
        bareNavigation = lineJump;
        if (lineJump) {
            arrowTargets[arrow] = pid;
            CGEventSetIntegerValueField(event, kCGKeyboardEventKeycode, arrow ? kVK_End : kVK_Home);
            CGEventSetFlags(event, MappedFlags(event, 0));
            return event;
        }
        if (next) {
            if (!mappedModifier) {
                CGEventSetIntegerValueField(pendingModifier, kCGKeyboardEventKeycode, next);
                CGEventSetFlags(pendingModifier, MappedFlags(event, next));
                CGEventTapPostEvent(proxy, pendingModifier);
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
        // Restore normal modifier behavior for other shortcuts and clicks.
        CGEventSetIntegerValueField(pendingModifier, kCGKeyboardEventKeycode, sourceKey);
        CGEventSetFlags(pendingModifier, CGEventGetFlags(event));
        CGEventTapPostEvent(proxy, pendingModifier);
        FinishModifier(other);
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
    if (swipe == SpreadOut) spreadCount++;
    if (swipe == PinchIn) pinchCount++;
    ReportGestures();
    if (swipe == SpreadOut || swipe == PinchIn) {
        SendKey(pid, kVK_ANSI_D, kCGEventFlagMaskCommand, held);
        return;
    }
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
        @"swipes": [NSString stringWithFormat:@"Gestures · Vertical %@ · Horizontal %@ · Up %@ · Down %@ · Left & Right %@ · Spread %@ · Pinch %@",
                     CountDescription(atomic_load(&verticalCounts)),
                     CountDescription(atomic_load(&horizontalCounts)),
                     SwipeEnabled(SwipeUp) ? @"on" : @"off",
                     SwipeEnabled(SwipeDown) ? @"on" : @"off",
                     SwipeEnabled(SwipeRight) ? @"on" : @"off",
                     SwipeEnabled(SpreadOut) ? @"on" : @"off",
                     SwipeEnabled(PinchIn) ? @"on" : @"off"]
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

- (void)addCheckboxToItem:(NSMenuItem *)item {
    NSButton *button = [NSButton checkboxWithTitle:item.title target:self action:@selector(clickSetting:)];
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
        control.toolTip = @"Keep ⌘Tab and gestures on the Mac after Windows App gains focus. Set to 0 to disable.";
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
        NSMenu *group = [menu itemWithTitle:entry->group].submenu;
        if (!group) {
            group = [[NSMenu alloc] initWithTitle:entry->group];
            group.showsStateColumn = NO;
            [menu addItemWithTitle:entry->group action:NULL keyEquivalent:@""].submenu = group;
        }
        NSMenuItem *item = [group addItemWithTitle:entry->title
            action:@selector(toggleShortcut:) keyEquivalent:@""];
        item.target = self;
        item.tag = i;
        item.state = [NSUserDefaults.standardUserDefaults boolForKey:entry->preference]
            ? NSControlStateValueOn : NSControlStateValueOff;
        if (entry->key == kVK_Tab) item.toolTip = @"Command + Tab and Shift + Command + Tab stay on the Mac during the focus delay.";
        [self addCheckboxToItem:item];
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

- (void)toggleFollowMac:(NSMenuItem *)item {
    BOOL enabled = ![NSUserDefaults.standardUserDefaults boolForKey:FollowKey];
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:FollowKey];
    ReadSwipeSettings();
    item.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [(NSButton *)item.view.subviews.firstObject setState:item.state];
    [self updateMenu];
}

- (NSMenu *)swipeMenu {
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Trackpad Gestures"];
    menu.showsStateColumn = NO;
    const struct { Swipe gesture; NSString *title; } rows[] = {
        {SwipeUp, @"Swipe Up — Task View"},
        {SwipeDown, @"Swipe Down — Escape"},
        {SwipeLeft, @"Swipe Left & Right — Switch Desktops"},
        {SpreadOut, @"Spread Out — Toggle Desktop"},
        {PinchIn, @"Pinch In — Toggle Desktop"}
    };
    for (size_t i = 0; i < sizeof(rows) / sizeof(rows[0]); i++) {
        Swipe swipe = rows[i].gesture;
        NSMenuItem *item = [menu addItemWithTitle:rows[i].title
            action:@selector(toggleSwipe:) keyEquivalent:@""];
        item.target = self;
        item.tag = swipe;
        item.state = SwipeEnabled(swipe) ? NSControlStateValueOn : NSControlStateValueOff;
        [self addCheckboxToItem:item];
    }
    [menu addItem:NSMenuItem.separatorItem];
    NSMenuItem *follow = [menu addItemWithTitle:@"Follow macOS Swipe Settings"
        action:@selector(toggleFollowMac:) keyEquivalent:@""];
    follow.target = self;
    follow.state = [NSUserDefaults.standardUserDefaults boolForKey:FollowKey]
        ? NSControlStateValueOn : NSControlStateValueOff;
    follow.toolTip = @"Use macOS finger counts for vertical and horizontal swipes. Uncheck for four-finger directional swipes. Spread and pinch accept three to five contacts.";
    [self addCheckboxToItem:follow];
    return menu;
}

- (void)toggleEnabled:(id)sender {
    FinishModifier(0);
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
    BOOL windowsFront = [app.bundleIdentifier isEqualToString:RemoteBundleID];
    RecordActivation(windowsFront, NSProcessInfo.processInfo.systemUptime);
    if (windowsFront) {
        ReadSwipeSettings();
        [self updateMenu];
    }
    if (modifierTarget && modifierTarget != [self remotePID]) FinishModifier(0);
}

- (void)openRepository:(id)sender {
    NSURL *url = [NSURL URLWithString:@"https://github.com/pvgavrilov/remote-controls"];
    if (![NSWorkspace.sharedWorkspace openURL:url]) NSBeep();
}

- (void)quitHelper:(id)sender {
    [NSApp terminate:sender];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    FinishModifier(0);
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (![defaults objectForKey:SideSwipeKey]) {
        BOOL sides = [defaults boolForKey:@"SwipeLeft"] || [defaults boolForKey:@"SwipeRight"];
        [defaults setBool:sides forKey:SideSwipeKey];
    }
    [defaults registerDefaults:@{
        DelayKey: @10, LastDelayKey: @10, FollowKey: @YES,
        SwipeKeys[SwipeUp]: @YES, SwipeKeys[SwipeDown]: @YES,
        SwipeKeys[SpreadOut]: @YES, SwipeKeys[PinchIn]: @YES
    }];
    ReadSwipeSettings();
    NSMutableDictionary *keyboardDefaults = [NSMutableDictionary dictionary];
    for (NSInteger i = 0; i < shortcutCount; i++) keyboardDefaults[shortcuts[i].preference] = @YES;
    if (![defaults objectForKey:@"MapSwitchAppsReverse"] && [defaults objectForKey:@"MapSwitchApps"])
        [defaults setBool:[defaults boolForKey:@"MapSwitchApps"] forKey:@"MapSwitchAppsReverse"];
    [defaults registerDefaults:keyboardDefaults];
    self.enabled = ![NSUserDefaults.standardUserDefaults boolForKey:@"StartPaused"];
    self.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] init];
    self.status.menu = menu;
    menu.showsStateColumn = NO;
    [menu addItem:[self statusSection]];
    [menu addItem:NSMenuItem.separatorItem];
    self.toggle = [menu addItemWithTitle:@"" action:@selector(toggleEnabled:) keyEquivalent:@""];
    self.toggle.target = self;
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
