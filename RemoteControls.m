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

typedef NS_ENUM(NSInteger, Swipe) { SwipeUp, SwipeLeft, SwipeRight };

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

@interface Controller : NSObject <NSApplicationDelegate>
@property NSStatusItem *status;
@property NSMenuItem *toggle;
@property NSMenuItem *bridge;
@property NSMenuItem *inputStatus;
@property CFMachPortRef tap;
@property CFArrayRef devices;
@property BOOL enabled;
@property BOOL windowsBridge;
- (pid_t)remotePID;
- (void)performSwipe:(Swipe)swipe;
- (void)exitFullScreen;
@end

static Controller *controller;

static void PostKey(pid_t pid, CGKeyCode key, BOOL down, CGEventFlags flags,
                    BOOL modifier) {
    CGEventRef event = CGEventCreateKeyboardEvent(NULL, key, down);
    if (!event) return;
    if (modifier) CGEventSetType(event, kCGEventFlagsChanged);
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
        if (activeDevice == device) activeDevice = NULL;
        return 0;
    }
    float x = 0, y = 0;
    for (int index = 0; index < count; index++) {
        x += contacts[index].normalized.position.x / 4;
        y += contacts[index].normalized.position.y / 4;
    }
    if (activeDevice != device) {
        activeDevice = device;
        startX = x;
        startY = y;
        fired = NO;
        return 0;
    }
    if (fired) return 0;

    float dx = x - startX, dy = y - startY;
    Swipe swipe;
    if (dy > SwipeDistance && dy > fabsf(dx) * AxisRatio) {
        swipe = SwipeUp;
    } else if (fabsf(dx) > SwipeDistance && fabsf(dx) > fabsf(dy) * AxisRatio) {
        swipe = dx < 0 ? SwipeLeft : SwipeRight;
    } else {
        return 0;
    }
    fired = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ [controller performSwipe:swipe]; });
    return 0;
}

static CGEventRef HandleKey(CGEventTapProxy proxy, CGEventType type,
                            CGEventRef event, void *context) {
    static BOOL consumeTabUp, consumeEscapeUp;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        consumeTabUp = consumeEscapeUp = NO;
        CGEventTapEnable(controller.tap, true);
        return event;
    }
    CGKeyCode key = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (type == kCGEventKeyUp) {
        if (key == kVK_Tab && consumeTabUp) { consumeTabUp = NO; return NULL; }
        if (key == kVK_Escape && consumeEscapeUp) { consumeEscapeUp = NO; return NULL; }
        return event;
    }
    pid_t pid = [controller remotePID];
    if (!pid) return event;

    CGEventFlags mods = CGEventGetFlags(event) & ShortcutModifiers;
    if (key == kVK_Escape && mods == (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate)) {
        consumeEscapeUp = YES;
        if (!CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) {
            dispatch_async(dispatch_get_main_queue(), ^{ [controller exitFullScreen]; });
        }
        return NULL;
    }
    if (key == kVK_Tab && (mods & ~kCGEventFlagMaskShift) == kCGEventFlagMaskCommand) {
        consumeTabUp = YES;
        SendKey(pid, kVK_Tab, kCGEventFlagMaskControl | (mods & kCGEventFlagMaskShift), mods);
        return NULL;
    }
    return event;
}

@implementation Controller
- (pid_t)remotePID {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    return self.enabled && [front.bundleIdentifier isEqualToString:RemoteBundleID]
        ? front.processIdentifier : 0;
}

- (void)performSwipe:(Swipe)swipe {
    pid_t pid = [self remotePID];
    if (!pid) return;
    CGEventFlags held = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & ShortcutModifiers;
    if (self.windowsBridge) {
        CGKeyCode key = swipe == SwipeUp ? kVK_F10 : swipe == SwipeLeft ? kVK_F11 : kVK_F12;
        SendKey(pid, key, kCGEventFlagMaskControl | kCGEventFlagMaskShift, held);
        return;
    }
    // Swiping left brings in the desktop to the right, as in macOS Spaces.
    CGKeyCode key = swipe == SwipeUp ? kVK_Tab :
        swipe == SwipeLeft ? kVK_RightArrow : kVK_LeftArrow;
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
    self.toggle.title = self.enabled ? @"Pause Remapping" : @"Resume Remapping";
    self.bridge.state = self.windowsBridge ? NSControlStateValueOn : NSControlStateValueOff;
    self.status.button.title = self.enabled ? @"Remote" : @"Remote Paused";
}

- (void)toggleEnabled:(id)sender {
    self.enabled = !self.enabled;
    [self updateMenu];
}

- (void)toggleBridge:(id)sender {
    self.windowsBridge = !self.windowsBridge;
    [NSUserDefaults.standardUserDefaults setBool:self.windowsBridge forKey:@"WindowsBridge"];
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
                                    CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp),
                                    HandleKey, NULL);
        if (self.tap) {
            CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, self.tap, 0);
            CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
            CFRelease(source);
        }
    }
    self.inputStatus.title = [NSString stringWithFormat:@"Keyboard %@ · Trackpad %@",
        self.tap ? @"ready" : @"needs permission", self.devices ? @"ready" : @"unavailable"];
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

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    self.enabled = YES;
    self.windowsBridge = [NSUserDefaults.standardUserDefaults boolForKey:@"WindowsBridge"];
    self.status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] init];
    self.status.menu = menu;
    self.inputStatus = [menu addItemWithTitle:@"" action:NULL keyEquivalent:@""];
    self.toggle = [menu addItemWithTitle:@"" action:@selector(toggleEnabled:) keyEquivalent:@""];
    self.toggle.target = self;
    self.bridge = [menu addItemWithTitle:@"Use Windows Bridge"
                                 action:@selector(toggleBridge:) keyEquivalent:@""];
    self.bridge.target = self;
    [menu addItemWithTitle:@"Check Input Permissions" action:@selector(requestPermissions:)
             keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Quit Remote Controls" action:@selector(terminate:)
             keyEquivalent:@"q"].target = NSApp;
    [self startTrackpad];
    [self startKeyboard];
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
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
