#import <stdatomic.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <dlfcn.h>
#import <math.h>
#import "Updater.h"

static NSString *const RemoteBundleID = @"com.microsoft.rdc.macos";
// Keep the original unprefixed settings for existing Windows App users.
// Menu actions and event-tap callbacks run on the main thread.
static NSString *profileID;
static NSString *ProfileKey(NSString *key) {
    return !profileID || [profileID isEqual:RemoteBundleID] ? key :
        [NSString stringWithFormat:@"Profile.%@.%@", profileID, key];
}
static NSDictionary *Profiles(void) {
    return [NSUserDefaults.standardUserDefaults dictionaryForKey:@"ClientProfiles"] ?: @{};
}
static BOOL IsClient(NSString *identifier) {
    return identifier && ([identifier isEqual:RemoteBundleID] || Profiles()[identifier] != nil);
}
static const float SwipeDistance = 0.16f;
static const float PinchDistance = 0.085f;
static const double ContactGap = 0.09;
static const float AxisRatio = 1.5f;
static const CGEventFlags ShortcutModifiers = kCGEventFlagMaskCommand |
    kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskShift;

typedef NS_ENUM(NSInteger, Swipe) { SwipeUp, SwipeDown, SwipeLeft, SwipeRight, SpreadOut, PinchIn, TapThree, TapFour, Back, Forward, ZoomIn, ZoomOut, SwipeCount };

static NSString *const SideSwipeKey = @"SwipeSides";
static NSString *const SwipeKeys[SwipeCount] = {
    [SwipeUp] = @"SwipeUp", [SwipeDown] = @"SwipeDown",
    [SwipeLeft] = SideSwipeKey, [SwipeRight] = SideSwipeKey,
    [SpreadOut] = @"SpreadOut", [PinchIn] = @"PinchIn",
    [TapThree] = @"TapThree", [TapFour] = @"TapFour",
    [Back] = @"HistorySwipe", [Forward] = @"HistorySwipe",
    [ZoomIn] = @"PinchZoom", [ZoomOut] = @"PinchZoom"
};
static BOOL SwipeEnabled(Swipe swipe) {
    return [NSUserDefaults.standardUserDefaults boolForKey:ProfileKey(SwipeKeys[swipe])];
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
@property NSMenuItem *updateItem;
@property BOOL updating;
@property BOOL exchanging;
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
    NSInteger ticks = [NSUserDefaults.standardUserDefaults integerForKey:ProfileKey(DelayKey)];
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
static NSString *const SplitKey = @"SplitDesktopSwipes";
static atomic_bool splitSwipes;
static atomic_int peakContacts;
// Only the main thread decides whether the Dock or a keyboard fallback
// handles a Mac swipe. Contact processing runs on the trackpad thread.
static NSTimeInterval nativeStart = -1, fallbackStart = -1;
static unsigned macFallbacks, windowsSwipes[4], threeStarts, focusSkipped;
// A Dock zoom is evidence for the current contact sequence only. Only
// ReadContacts fires shortcuts, so both detectors share the one-shot guard.
static atomic_bool dockZoom;
static unsigned int dockZoomStarts, assistedToggles;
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
    BOOL split = [defaults boolForKey:ProfileKey(SplitKey)];
    atomic_store(&splitSwipes, split);
    if (split) {
        atomic_store(&horizontalCounts, 1 << 3);
        atomic_store(&verticalCounts, 1 << 3);
        return;
    }
    NSDictionary *prefs = nil;
    if ([defaults boolForKey:ProfileKey(FollowKey)]) {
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

static BOOL MatchesCurrentGesture(int axis, int count) {
    if (axis != 3 && atomic_load(&splitSwipes) && atomic_load(&peakContacts) >= 4) return NO;
    return MatchesAxis(axis,count);
}

static NSString *CountDescription(int counts) {
    if (counts == (1 << 3)) return @"3";
    if (counts == (1 << 4)) return @"4";
    return counts ? @"3 or 4" : @"off";
}

static unsigned int contactCount, dockCount, blockedCount, sentCount;
static unsigned int spreadCount, pinchCount, fiveStarts, fiveToggles;
static void ReportGestures(void) {
    NSString *summary = [NSString stringWithFormat:
        @"Gesture starts %u · Dock swipes %u · Filtered %u · Shortcuts sent %u · Spread %u · Pinch %u · Five-finger starts %u · Five-finger toggles %u · Dock zooms %u · Assisted %u · Mac fallback %u\nThree-finger starts %u · Windows swipes Left %u / Right %u / Up %u / Down %u · Delayed %u",
        contactCount, dockCount, blockedCount, sentCount, spreadCount, pinchCount, fiveStarts, fiveToggles, dockZoomStarts, assistedToggles, macFallbacks,
        threeStarts, windowsSwipes[SwipeLeft], windowsSwipes[SwipeRight],
        windowsSwipes[SwipeUp], windowsSwipes[SwipeDown], focusSkipped];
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
            mapped = [NSUserDefaults.standardUserDefaults boolForKey:ProfileKey(SideSwipeKey)];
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
        if (remote && axis != 3 && atomic_load(&splitSwipes)) {
            NSTimeInterval began = atomic_load(&contactStart);
            if (fallbackStart == began) filtered[axis] = YES;
            else if (!filtered[axis]) nativeStart = began;
        }
        if (remote) {
            dockCount++;
            if (axis == 3 && filtered[axis]) {
                atomic_store(&dockZoom, true);
                dockZoomStarts++;
            }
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
    float minX, maxX, minY, maxY;
} ContactGeometry;

static ContactGeometry Geometry(const MTContact *contacts, int count) {
    ContactGeometry g = {.minX = 1, .minY = 1};
    for (int i = 0; i < count; i++) {
        MTPoint p = contacts[i].normalized.position;
        g.minX = fminf(g.minX, p.x);
        g.maxX = fmaxf(g.maxX, p.x);
        g.minY = fminf(g.minY, p.y);
        g.maxY = fmaxf(g.maxY, p.y);
        g.x += p.x / count;
        g.y += p.y / count;
    }
    for (int i = 0; i < count; i++) {
        MTPoint p = contacts[i].normalized.position;
        g.radius += hypotf(p.x - g.x, p.y - g.y) / count;
    }
    return g;
}

// Track the entire contact sequence, including fingers landing and lifting
// one at a time. Never interpret the tail of a swipe as a tap or a zoom.
static atomic_uint extras;
static atomic_int clientPID;
static atomic_uint clickSequence;
static BOOL multiFired;
static BOOL ReadExtras(void *device, MTContact *contacts, int count, double timestamp) {
    static void *owner;
    static int peak, last;
    static pid_t target;
    static unsigned clicks, allowed;
    static double start;
    static NSTimeInterval began;
    static ContactGeometry first;
    static BOOL moved, sent;
    if (owner != device) {
        if (!contacts || count < 2) return NO;
        owner = device;
        target = atomic_load(&clientPID);
        allowed = atomic_load(&extras);
        clicks = atomic_load(&clickSequence);
        began = NSProcessInfo.processInfo.systemUptime;
        start = timestamp;
        peak = last = 0;
        moved = sent = multiFired = NO;
    }
    Swipe action = SwipeCount;
    if (!contacts || !count) {
        owner = NULL;
        if (!multiFired && !moved && !sent && timestamp - start <= 0.26 && clicks == atomic_load(&clickSequence))
            action = peak == 3 ? TapThree : peak == 4 ? TapFour : SwipeCount;
    } else {
        peak = MAX(peak, count);
        if (!target || !allowed || sent || count < 2 || peak > 4) { last = count; return sent; }
        ContactGeometry g = Geometry(contacts, count);
        if (last != count) { last = count; first = g; return sent; }
        float x = g.x - first.x, y = g.y - first.y, r = g.radius - first.radius;
        if (hypotf(x, y) > .026f || fabsf(r) > .022f) moved = YES;
        if (peak == 2 && timestamp - start > .06) {
            if (fabsf(r) > .055f && fabsf(r) > hypotf(x, y) * .6f)
                action = r > 0 ? ZoomIn : ZoomOut;
            else if (fabsf(x) > .20f && fabsf(x) > fabsf(y) * 2 && fabsf(r) < .04f)
                action = x < 0 ? Back : Forward;
        }
    }
    if (action == SwipeCount || !(allowed & (1u << action))) return sent;
    sent = YES;
    pid_t pid = target;
    NSTimeInterval when = began;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (pid && pid == [controller remotePID] && when >= macSwitcherUntil)
            [controller performSwipe:action];
    });
    return YES;
}

// Normal four-finger swipes pass straight through to the Dock. If macOS
// hasn't begun a directional gesture (e.g. five fingers), invoke the
// matching Mac shortcut once. Natural horizontal swipes move the content.
static void MacSwipe(Swipe swipe, NSTimeInterval began, pid_t target) {
    if (!target || target != [controller remotePID] || !atomic_load(&splitSwipes) ||
        began != atomic_load(&contactStart) || nativeStart == began || fallbackStart == began ||
        (CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & ShortcutModifiers)) return;
    CGKeyCode key = swipe == SwipeUp ? kVK_UpArrow : swipe == SwipeDown ? kVK_DownArrow :
                    swipe == SwipeLeft ? kVK_RightArrow : kVK_LeftArrow;
    CGEventRef down = CGEventCreateKeyboardEvent(NULL,key,true);
    CGEventRef up = CGEventCreateKeyboardEvent(NULL,key,false);
    if (down && up) {
        fallbackStart = began;
        CGEventSetFlags(down,kCGEventFlagMaskControl | NX_DEVICELCTLKEYMASK);
        CGEventSetFlags(up,kCGEventFlagMaskControl | NX_DEVICELCTLKEYMASK);
        CGEventPost(kCGHIDEventTap,down);
        CGEventPost(kCGHIDEventTap,up);
        macFallbacks++;
        ReportGestures();
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
}

static int ReadContacts(void *device, MTContact *contacts, int count,
                        double timestamp, int frame) {
    BOOL extraSent = ReadExtras(device, contacts, count, timestamp);
    static void *activeDevice;
    static ContactGeometry previous;
    static float dx, dy, dr, maxTravel;
    static BOOL directional, sawFive;
    static float left, right, bottom, top;
    static double lastSample;
    static BOOL fired;
    static pid_t gesturePID;
    BOOL split = atomic_load(&splitSwipes);
    if (!contacts || (!PinchContactCount(count) && !(split && count > 5 && count <= 16))) {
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
            dx = dy = dr = maxTravel = 0;
            left = right = bottom = top = 0;
            directional = sawFive = NO;
            fired = NO;
            atomic_store(&dockZoom, false);
            gesturePID = atomic_load(&clientPID);
            atomic_store(&radialDirection, 0);
            atomic_store(&verticalDirection, 0);
            atomic_store(&contactStart, NSProcessInfo.processInfo.systemUptime);
        }
        atomic_store(&peakContacts, newGesture ? count : MAX(count,atomic_load(&peakContacts)));
        atomic_store(&contactCountNow, count);
        if (!sawFive && count == 5 && !fired) {
            sawFive = YES;
            pid_t target = gesturePID;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (target && target == [controller remotePID]) {
                    fiveStarts++;
                    ReportGestures();
                }
            });
        }
        if (!newGesture) return 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([controller remotePID]) {
                contactCount++;
                if (count == 3) threeStarts++;
                ReportGestures();
            }
        });
        return 0;
    }
    if (fired || extraSent) return 0;
    dx += current.x - previous.x;
    dy += current.y - previous.y;
    dr += current.radius - previous.radius;
    left += current.minX - previous.minX;
    right += current.maxX - previous.maxX;
    bottom += current.minY - previous.minY;
    top += current.maxY - previous.maxY;
    previous = current;
    // The Dock starts tracking before the full shortcut threshold.
    if (fabsf(dy) > 0.002f) atomic_store(&verticalDirection, dy < 0 ? -1 : 1);
    if (fabsf(dr) > 0.002f) atomic_store(&radialDirection, dr < 0 ? -1 : 1);
    Swipe swipe;
    // Once the group travels together, a later curl or a change of
    // direction must not turn a swipe into a desktop toggle.
    maxTravel = fmaxf(maxTravel, hypotf(dx, dy));
    if (maxTravel > 0.065f && maxTravel > 1.2f * fabsf(dr)) directional = YES;
    // With four fingers on one side and a thumb opposite, the center
    // can shift even during a deliberate pinch. Accept a shorter stroke
    // only if opposite edges actually move apart or together. Remember
    // the fifth contact through brief drops, without counting a new
    // finger landing or lifting as movement.
    float sign = dr > 0 ? 1 : -1;
    float opposed = fmaxf(fminf(-sign * left, sign * right),
                          fminf(-sign * bottom, sign * top));
    BOOL fivePinch = sawFive && fabsf(dr) > 0.058f && opposed > 0.035f &&
                     maxTravel < 0.080f && fabsf(dr) > 1.05f * maxTravel;
    // A thumb often moves farther than the other four fingers. Check
    // change in hand span, which is independent of translation. Require
    // actual expansion/contraction even when the Dock recognizes zoom.
    float span = fmaxf(sign * (right - left), sign * (top - bottom));
    BOOL assisted = sawFive && atomic_load(&dockZoom) && fabsf(dr) > 0.016f &&
                    span > 0.040f && maxTravel < 0.090f;
    BOOL asymmetric = sawFive && span > 0.125f && opposed > 0.012f &&
                      fabsf(dr) > 0.036f && maxTravel < 0.065f;
    BOOL ordinary = fabsf(dr) > PinchDistance && fabsf(dr) > 1.35f * maxTravel;
    // Three-finger swipes often end as one finger lifts. Only shorten
    // the travel for a coherent translation, never a pinch or a Mac swipe.
    BOOL trio = split && count == 3 && atomic_load(&peakContacts) == 3 &&
                fabsf(dr) < 0.4f * fmaxf(fabsf(dx), fabsf(dy));
    float distance = trio ? 0.085f : SwipeDistance;
    float ratio = trio ? 1.30f : AxisRatio;
    if (assisted || (!directional && (fivePinch || asymmetric || ordinary))) {
        swipe = dr > 0 ? SpreadOut : PinchIn;
    } else if (fabsf(dy) > distance && fabsf(dy) > fabsf(dx) * ratio) {
        swipe = dy > 0 ? SwipeUp : SwipeDown;
    } else if (fabsf(dx) > distance && fabsf(dx) > fabsf(dy) * ratio) {
        swipe = dx < 0 ? SwipeLeft : SwipeRight;
    } else {
        return 0;
    }
    int axis = swipe == SwipeUp || swipe == SwipeDown ? 2 :
               swipe == SwipeLeft || swipe == SwipeRight ? 1 : 3;
    if (split && axis != 3 && atomic_load(&peakContacts) >= 4) {
        fired = multiFired = YES;
        NSTimeInterval began = atomic_load(&contactStart);
        pid_t target = gesturePID;
        dispatch_async(dispatch_get_main_queue(), ^{ MacSwipe(swipe,began,target); });
        return 0;
    }
    if (!MatchesCurrentGesture(axis, count)) return 0;
    fired = multiFired = YES;
    // Capture this gesture's start before the next contact frame can replace it.
    BOOL fiveDesktop = sawFive && axis == 3;
    NSTimeInterval began = atomic_load(&contactStart);
    pid_t target = gesturePID;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (target && target == [controller remotePID] && began < macSwitcherUntil && axis != 3) {
            focusSkipped++;
            ReportGestures();
        }
        if (target && target == [controller remotePID] && began >= macSwitcherUntil && SwipeEnabled(swipe)) {
            if (fiveDesktop) fiveToggles++;
            if (assisted) assistedToggles++;
            [controller performSwipe:swipe];
        }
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
    CGKeyCode destination;
    CGEventFlags flags;
    BOOL optIn;
} Shortcut;

static NSString *const StartMenuKey = @"MapStartMenu";
static const Shortcut shortcuts[] = {
    {kVK_ANSI_A, NO, NO, @"MapSelectAll", @"⌘A   Select All", @"Editing", 0, 0, NO},
    {kVK_ANSI_C, NO, NO, @"MapCopy", @"⌘C   Copy", @"Editing", 0, 0, NO},
    {kVK_ANSI_V, NO, NO, @"MapPaste", @"⌘V   Paste", @"Editing", 0, 0, NO},
    {kVK_ANSI_X, NO, NO, @"MapCut", @"⌘X   Cut", @"Editing", 0, 0, NO},
    {kVK_ANSI_Z, NO, NO, @"MapUndo", @"⌘Z   Undo", @"Editing", 0, 0, NO},
    {kVK_ANSI_Z, YES, NO, @"MapRedo", @"⇧⌘Z   Redo", @"Editing", 0, 0, NO},
    {kVK_ANSI_S, NO, NO, @"MapSave", @"⌘S   Save", @"Editing", 0, 0, NO},
    {kVK_ANSI_F, NO, NO, @"MapFind", @"⌘F   Find", @"Editing", 0, 0, NO},
    {kVK_ANSI_P, NO, NO, @"MapPrint", @"⌘P   Print", @"Editing", 0, 0, NO},
    {kVK_ANSI_L, NO, NO, @"MapAddressBar", @"⌘L   Focus Address Bar", @"Browser", 0, 0, NO},
    {kVK_ANSI_N, NO, NO, @"MapNewWindow", @"⌘N   New Window", @"Browser", 0, 0, NO},
    {kVK_ANSI_N, YES, NO, @"MapPrivateWindow", @"⇧⌘N   Private Window", @"Browser", 0, 0, NO},
    {kVK_ANSI_D, NO, NO, @"MapBookmark", @"⌘D   Bookmark Page", @"Browser", 0, 0, NO},
    {kVK_ANSI_R, NO, NO, @"MapReload", @"⌘R   Reload", @"Browser", 0, 0, NO},
    {kVK_ANSI_R, YES, NO, @"MapHardReload", @"⇧⌘R   Hard Refresh", @"Browser", 0, 0, NO},
    {kVK_ANSI_T, NO, NO, @"MapNewTab", @"⌘T   New Tab", @"Browser", 0, 0, NO},
    {kVK_ANSI_T, YES, NO, @"MapReopenTab", @"⇧⌘T   Reopen Closed Tab", @"Browser", 0, 0, NO},
    {kVK_ANSI_W, NO, NO, @"MapCloseTab", @"⌘W   Close Tab", @"Browser", 0, 0, NO},
    {kVK_ANSI_Equal, NO, NO, @"MapZoomIn", @"⌘+   Zoom In", @"Browser", 0, 0, NO},
    {kVK_ANSI_Minus, NO, NO, @"MapZoomOut", @"⌘−   Zoom Out", @"Browser", 0, 0, NO},
    {kVK_ANSI_0, NO, NO, @"MapZoomReset", @"⌘0   Reset Zoom", @"Browser", 0, 0, NO},
    {kVK_LeftArrow, NO, NO, @"MapLineStart", @"⌘←   Start of Line", @"Navigation", 0, 0, NO},
    {kVK_RightArrow, NO, NO, @"MapLineEnd", @"⌘→   End of Line", @"Navigation", 0, 0, NO},
    {kVK_LeftArrow, NO, YES, @"MapPreviousWord", @"⌥←   Previous Word", @"Navigation", 0, 0, NO},
    {kVK_RightArrow, NO, YES, @"MapNextWord", @"⌥→   Next Word", @"Navigation", 0, 0, NO},
    {kVK_ANSI_1, NO, NO, @"MapTab1", @"⌘1   Tab 1", @"Navigation", 0, 0, NO},
    {kVK_ANSI_2, NO, NO, @"MapTab2", @"⌘2   Tab 2", @"Navigation", 0, 0, NO},
    {kVK_ANSI_3, NO, NO, @"MapTab3", @"⌘3   Tab 3", @"Navigation", 0, 0, NO},
    {kVK_ANSI_4, NO, NO, @"MapTab4", @"⌘4   Tab 4", @"Navigation", 0, 0, NO},
    {kVK_ANSI_5, NO, NO, @"MapTab5", @"⌘5   Tab 5", @"Navigation", 0, 0, NO},
    {kVK_ANSI_6, NO, NO, @"MapTab6", @"⌘6   Tab 6", @"Navigation", 0, 0, NO},
    {kVK_ANSI_7, NO, NO, @"MapTab7", @"⌘7   Tab 7", @"Navigation", 0, 0, NO},
    {kVK_ANSI_8, NO, NO, @"MapTab8", @"⌘8   Tab 8", @"Navigation", 0, 0, NO},
    {kVK_ANSI_9, NO, NO, @"MapTab9", @"⌘9   Last Tab", @"Navigation", 0, 0, NO},
    {kVK_ANSI_V, YES, NO, @"PastePlain", @"⇧⌘V   Paste Plain Text", @"Editing", 0, 0, NO},
    {kVK_Delete, NO, NO, @"DeleteWord", @"⌘⌫   Delete Word", @"Editing", 0, 0, NO},
    {kVK_UpArrow, NO, NO, @"DocStart", @"⌘↑   Start of Document", @"Navigation", kVK_Home, kCGEventFlagMaskControl, NO},
    {kVK_DownArrow, NO, NO, @"DocEnd", @"⌘↓   End of Document", @"Navigation", kVK_End, kCGEventFlagMaskControl, NO},
    {kVK_ANSI_LeftBracket, NO, NO, @"GoBack", @"⌘[   Back", @"Browser", kVK_LeftArrow, kCGEventFlagMaskAlternate, NO},
    {kVK_ANSI_RightBracket, NO, NO, @"GoForward", @"⌘]   Forward", @"Browser", kVK_RightArrow, kCGEventFlagMaskAlternate, NO},
    {kVK_ANSI_Q, NO, NO, @"CloseWindow", @"⌘Q   Close Active Window", @"Windows", kVK_F4, kCGEventFlagMaskAlternate, YES},
    {kVK_ANSI_M, NO, NO, @"Minimize", @"⌘M   Restore or Minimize", @"Windows", kVK_DownArrow, kCGEventFlagMaskCommand, YES},
    {kVK_ANSI_4, YES, NO, @"Capture", @"⇧⌘4   Capture Screen", @"Windows", kVK_ANSI_S, kCGEventFlagMaskCommand | kCGEventFlagMaskShift, YES},
    {kVK_ANSI_E, NO, NO, @"Explorer", @"⌘E   File Explorer", @"Windows", kVK_ANSI_E, kCGEventFlagMaskCommand, NO},
    {kVK_Space, NO, NO, StartMenuKey, @"⌘Space   Start Menu Instead of ⌘ Alone", @"Windows", kVK_Escape, kCGEventFlagMaskControl, YES},
    {kVK_Escape, YES, NO, @"TaskManager", @"⇧⌘Esc   Task Manager", @"Windows", kVK_Escape, kCGEventFlagMaskControl | kCGEventFlagMaskShift, NO},
    {kVK_LeftArrow, YES, NO, @"SnapLeft", @"⇧⌘←   Snap Left", @"Window Snapping", kVK_LeftArrow, kCGEventFlagMaskCommand, YES},
    {kVK_RightArrow, YES, NO, @"SnapRight", @"⇧⌘→   Snap Right", @"Window Snapping", kVK_RightArrow, kCGEventFlagMaskCommand, YES},
    {kVK_UpArrow, YES, NO, @"SnapUp", @"⇧⌘↑   Maximize", @"Window Snapping", kVK_UpArrow, kCGEventFlagMaskCommand, YES},
    {kVK_DownArrow, YES, NO, @"SnapDown", @"⇧⌘↓   Restore or Minimize", @"Window Snapping", kVK_DownArrow, kCGEventFlagMaskCommand, YES},
    {kVK_Tab, NO, NO, @"MapSwitchApps", @"⌘Tab   Next App", @"Application Switching", 0, 0, NO},
    {kVK_Tab, YES, NO, @"MapSwitchAppsReverse", @"⇧⌘Tab   Previous App", @"Application Switching", 0, 0, NO},
};
static const NSInteger shortcutCount = sizeof(shortcuts) / sizeof(shortcuts[0]);

static NSString *Chord(CGKeyCode key, CGEventFlags mods) {
    return [NSString stringWithFormat:@"%u-%llu", (unsigned)key, (unsigned long long)mods];
}
static NSDictionary *customMappings;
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
        return [NSUserDefaults.standardUserDefaults boolForKey:ProfileKey(entry->preference)] ? entry : NULL;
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

static NSString *const GuardKey = @"ProtectFullScreenTopEdge";
static BOOL protectTopEdge;
static NSTimeInterval allowMenuUntil;

// When AX access is unavailable, match the client's edge-to-edge content
// plus its separate full-screen title strip. A maximized window alone
// isn't enough. Only inspect geometry and owner IDs, never window titles.
static BOOL ClientCoversDisplay(pid_t pid, CGRect display, CGFloat *windowTop) {
    BOOL strip = NO, content = NO;
    CGFloat top = 0;
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *item in windows) {
        if ([item[(__bridge NSString *)kCGWindowOwnerPID] intValue] != pid) continue;
        CGRect frame;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)item[(__bridge NSString *)kCGWindowBounds],&frame)) continue;
        if (fabs(frame.origin.x-display.origin.x)>1 || fabs(frame.size.width-display.size.width)>1) continue;
        CGFloat inset = CGRectGetMinY(frame)-CGRectGetMinY(display);
        if (inset < -1 || inset > 80) continue;
        int layer = [item[(__bridge NSString *)kCGWindowLayer] intValue];
        if (layer == 0 && fabs(CGRectGetMaxY(frame)-CGRectGetMaxY(display)) <= 1) {
            content = YES;
            top = MAX(CGRectGetMinY(display),CGRectGetMinY(frame));
        }
        if (frame.size.height >= 16 && frame.size.height <= 90 &&
            ((layer == 26 && fabs(inset)<=1) || layer == 0)) strip = YES;
    }
    if (content && strip) *windowTop = top;
    return content && strip;
}

static BOOL FullScreenOnDisplay(pid_t pid, CGRect display, CGFloat *windowTop) {
    if (!AXIsProcessTrusted()) return ClientCoversDisplay(pid,display,windowTop);
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return NO;
    AXUIElementSetMessagingTimeout(app, .12);
    CFTypeRef window = NULL;
    AXUIElementCopyAttributeValue(app,kAXFocusedWindowAttribute,&window);
    CFRelease(app);
    if (!window) return NO;
    AXUIElementRef win = (AXUIElementRef)window;
    AXUIElementSetMessagingTimeout(win,.05);
    CFTypeRef full = NULL, position = NULL, size = NULL;
    AXUIElementCopyAttributeValue(win,CFSTR("AXFullScreen"),&full);
    BOOL valid = full && CFEqual(full,kCFBooleanTrue);
    if (full) CFRelease(full);
    if (valid) {
        CGRect frame;
        AXUIElementCopyAttributeValue(win,kAXPositionAttribute,&position);
        AXUIElementCopyAttributeValue(win,kAXSizeAttribute,&size);
        valid = position && size &&
            AXValueGetValue((AXValueRef)position,kAXValueCGPointType,&frame.origin) &&
            AXValueGetValue((AXValueRef)size,kAXValueCGSizeType,&frame.size) &&
            CGRectContainsPoint(frame,CGPointMake(CGRectGetMidX(display),CGRectGetMidY(display)));
        if (valid) *windowTop = MAX(CGRectGetMinY(display), CGRectGetMinY(frame));
        if (position) CFRelease(position);
        if (size) CFRelease(size);
    }
    CFRelease(window);
    return valid;
}

static BOOL GuardPoint(CGPoint *point, CGRect display, CGFloat windowTop, CGEventFlags flags, NSTimeInterval now) {
    // On a notched display the full-screen content can start below
    // the menu strip. Guard the entire strip, even on a fast pointer jump.
    CGFloat limit = windowTop + 3;
    if (point->y < CGRectGetMinY(display) || point->y >= limit) return NO;
    if (flags & kCGEventFlagMaskAlternate) {
        allowMenuUntil = now + 1.5;
        return NO;
    }
    if (now < allowMenuUntil) return NO;
    point->y = limit;
    return YES;
}

// Query AX outside the event tap: the client may itself be waiting for
// the pending pointer event. Keep only full-screen display geometry.
static pid_t guardPID;
static CGRect guardDisplay;
static CGFloat guardTop;
static NSTimeInterval guardExpires;

static void RefreshGuard(void) {
    static BOOL busy;
    pid_t pid = atomic_load(&clientPID);
    if (!pid || !protectTopEdge || !controller.enabled) { guardPID = 0; return; }
    if (busy) return;
    busy = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        CGDirectDisplayID screens[16];
        uint32_t count = 0;
        CGRect display = CGRectZero;
        CGFloat top = 0;
        CGGetActiveDisplayList(16,screens,&count);
        for (uint32_t i=0;i<count;i++) {
            CGRect bounds = CGDisplayBounds(screens[i]);
            if (FullScreenOnDisplay(pid,bounds,&top)) { display = bounds; break; }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            busy = NO;
            if (!protectTopEdge || pid != atomic_load(&clientPID)) return;
            guardPID = CGRectIsEmpty(display) ? 0 : pid;
            guardDisplay = display;
            guardTop = top;
            guardExpires = NSProcessInfo.processInfo.systemUptime + 1;
        });
    });
}

static NSUInteger edgeSequence;
static BOOL waitingAtEdge, menuAccessible;

static void CancelHover(void) {
    if (waitingAtEdge) edgeSequence++;
    waitingAtEdge = NO;
}

static void GuardMenuBar(CGEventRef event) {
    if (!protectTopEdge || !controller.enabled || !guardPID || guardPID != atomic_load(&clientPID)) {
        CancelHover();
        return;
    }
    CGPoint point = CGEventGetLocation(event);
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (now >= guardExpires || !CGRectContainsPoint(guardDisplay,point) || point.y > guardTop + 48) {
        CancelHover();
        menuAccessible = NO;
        allowMenuUntil = 0;
        return;
    }
    if (menuAccessible) return;
    if (!GuardPoint(&point,guardDisplay,guardTop,CGEventGetFlags(event),now)) {
        if (now < allowMenuUntil) menuAccessible = YES;
        if (menuAccessible || point.y > guardTop + 3) CancelHover();
        return;
    }
    // Preserve the event's horizontal movement. Repeated cursor warps
    // suppress trackpad input, so adjust only this event's vertical position.
    CGEventSetLocation(event,point);
    if (waitingAtEdge) return;
    waitingAtEdge = YES;
    NSUInteger sequence = ++edgeSequence;
    pid_t pid = guardPID;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,450*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
        if (sequence != edgeSequence) return;
        waitingAtEdge = NO;
        if (!protectTopEdge || !controller.enabled || pid != guardPID || pid != [controller remotePID] ||
            NSProcessInfo.processInfo.systemUptime >= guardExpires || NSEvent.pressedMouseButtons) return;
        CGEventRef cursor = CGEventCreate(NULL);
        if (!cursor) return;
        CGPoint current = CGEventGetLocation(cursor);
        CFRelease(cursor);
        if (!CGRectContainsPoint(guardDisplay,current) || fabs(current.y - (guardTop + 3)) > 0.5) return;
        menuAccessible = YES;
        // Reveal once at the current x, without suppressing real mouse input.
        current.y = CGRectGetMinY(guardDisplay);
        CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
        if (!source) return;
        CGEventSourceSetLocalEventsSuppressionInterval(source,0);
        CGEventRef reveal = CGEventCreateMouseEvent(source,kCGEventMouseMoved,current,kCGMouseButtonLeft);
        if (reveal) {
            CGEventPost(kCGHIDEventTap,reveal);
            CFRelease(reveal);
        }
        CFRelease(source);
    });
}

static CGEventRef HandleKey(CGEventTapProxy proxy, CGEventType type,
                            CGEventRef event, void *context) {
    if (type == kCGEventMouseMoved) {
        GuardMenuBar(event);
        return event;
    }
    static BOOL consumed[128];
    static BOOL consumeEscapeUp, consumeRedoUp;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        FinishModifier(0);
        memset(consumed, 0, sizeof consumed);
        consumeEscapeUp = consumeRedoUp = NO;
        CGEventTapEnable(controller.tap, true);
        return event;
    }
    if (type == kCGEventLeftMouseDown || type == kCGEventRightMouseDown || type == kCGEventOtherMouseDown) {
        CancelHover();
        atomic_fetch_add(&clickSequence, 1);
    }
    if (type == 30) {
        if (CGEventGetIntegerValueField(event, (CGEventField)110) != 23) return event;
        int axis = (int)CGEventGetIntegerValueField(event, (CGEventField)123);
        int phase = (int)CGEventGetIntegerValueField(event, (CGEventField)132);
        return FilterDockSwipe(axis, phase, [controller remotePID] != 0,
                               MatchesCurrentGesture(axis, atomic_load(&contactCountNow))) ? NULL : event;
    }
    CGKeyCode key = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (key < 128 && consumed[key]) {
        if (type == kCGEventKeyUp) { consumed[key] = NO; return NULL; }
        if (type == kCGEventKeyDown && CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat)) return NULL;
        if (type == kCGEventKeyDown) consumed[key] = NO;
    }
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
        // A pending Command with no mapped chord would otherwise be
        // replayed on release and open Start in the remote session.
        BOOL suppressCommand = !mappedModifier && sourceFlag == kCGEventFlagMaskCommand &&
            [NSUserDefaults.standardUserDefaults boolForKey:ProfileKey(StartMenuKey)];
        if (bareNavigation || suppressCommand) {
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
        NSDictionary *custom = type == kCGEventKeyDown && sourceFlag == kCGEventFlagMaskCommand &&
            (mods & ~kCGEventFlagMaskShift) == sourceFlag ? customMappings[Chord(key, mods)] : nil;
        // Send complete chords when the destination key or modifiers differ.
        // Keep the physical Command press pending for the next shortcut.
        if (custom || (shortcut && shortcut->destination)) {
            CGEventFlags held = other | (mappedModifier == kVK_Control ? kCGEventFlagMaskControl :
                                          mappedModifier == kVK_Option ? kCGEventFlagMaskAlternate : 0);
            if (mappedModifier) ChangeModifiers(pid, held, other);
            mappedModifier = 0;
            bareNavigation = YES;
            if (key < 128) consumed[key] = YES;
            SendKey(pid, custom ? [custom[@"key"] unsignedShortValue] : shortcut->destination,
                    custom ? [custom[@"mods"] unsignedLongLongValue] : shortcut->flags, other);
            return NULL;
        }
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

static void Notice(NSString *title, NSString *message) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = title;
    alert.informativeText = message;
    [NSApp activate];
    [alert runModal];
}

static NSArray<NSString *> *KeyNames(void) {
    return [@"A B C D E F G H I J K L M N O P Q R S T U V W X Y Z 0 1 2 3 4 5 6 7 8 9 ← → ↑ ↓ Space Return Delete Escape Home End PageUp PageDown F1 F2 F3 F4 F5 F6 F7 F8 F9 F10 F11 F12 - = [ ] / . , Tab" componentsSeparatedByString:@" "];
}
static const CGKeyCode keyCodes[] = {
    kVK_ANSI_A,kVK_ANSI_B,kVK_ANSI_C,kVK_ANSI_D,kVK_ANSI_E,kVK_ANSI_F,kVK_ANSI_G,
    kVK_ANSI_H,kVK_ANSI_I,kVK_ANSI_J,kVK_ANSI_K,kVK_ANSI_L,kVK_ANSI_M,kVK_ANSI_N,
    kVK_ANSI_O,kVK_ANSI_P,kVK_ANSI_Q,kVK_ANSI_R,kVK_ANSI_S,kVK_ANSI_T,kVK_ANSI_U,
    kVK_ANSI_V,kVK_ANSI_W,kVK_ANSI_X,kVK_ANSI_Y,kVK_ANSI_Z,
    kVK_ANSI_0,kVK_ANSI_1,kVK_ANSI_2,kVK_ANSI_3,kVK_ANSI_4,kVK_ANSI_5,kVK_ANSI_6,
    kVK_ANSI_7,kVK_ANSI_8,kVK_ANSI_9,kVK_LeftArrow,kVK_RightArrow,kVK_UpArrow,kVK_DownArrow,
    kVK_Space,kVK_Return,kVK_Delete,kVK_Escape,kVK_Home,kVK_End,kVK_PageUp,kVK_PageDown,
    kVK_F1,kVK_F2,kVK_F3,kVK_F4,kVK_F5,kVK_F6,kVK_F7,kVK_F8,kVK_F9,kVK_F10,kVK_F11,kVK_F12,
    kVK_ANSI_Minus,kVK_ANSI_Equal,kVK_ANSI_LeftBracket,kVK_ANSI_RightBracket,kVK_ANSI_Slash,
    kVK_ANSI_Period,kVK_ANSI_Comma,kVK_Tab
};

static NSPopUpButton *ShortcutPicker(NSView *parent, CGFloat x, CGFloat y, CGFloat width, NSArray *titles) {
    NSPopUpButton *button = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(x,y,width,28) pullsDown:NO];
    [button addItemsWithTitles:titles];
    [parent addSubview:button];
    return button;
}

static NSString *ProfileName(void) {
    return [profileID isEqual:RemoteBundleID] ? @"Windows App" : Profiles()[profileID] ?: profileID;
}

@implementation Controller
- (pid_t)remotePID {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    return self.enabled && [front.bundleIdentifier isEqual:profileID]
        ? front.processIdentifier : 0;
}

- (void)performSwipe:(Swipe)swipe {
    pid_t pid = [self remotePID];
    if (!pid || !SwipeEnabled(swipe)) return;
    CGEventFlags held = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState) & ShortcutModifiers;
    sentCount++;
    if (swipe >= SwipeUp && swipe <= SwipeRight) windowsSwipes[swipe]++;
    if (swipe == SpreadOut) spreadCount++;
    if (swipe == PinchIn) pinchCount++;
    ReportGestures();
    if (swipe == TapThree) {
        CGEventRef cursor = CGEventCreate(NULL);
        if (!cursor) return;
        CGPoint point = CGEventGetLocation(cursor);
        CFRelease(cursor);
        CGEventRef click = CGEventCreateMouseEvent(NULL, kCGEventOtherMouseDown, point, kCGMouseButtonCenter);
        if (!click) return;
        CGEventPostToPid(pid, click);
        CGEventSetType(click, kCGEventOtherMouseUp);
        CGEventPostToPid(pid, click);
        CFRelease(click);
        return;
    }
    if (swipe == TapFour) {
        SendKey(pid, kVK_Escape, kCGEventFlagMaskControl, held);
        return;
    }
    if (swipe == Back || swipe == Forward) {
        SendKey(pid, swipe == Back ? kVK_LeftArrow : kVK_RightArrow, kCGEventFlagMaskAlternate, held);
        return;
    }
    if (swipe == ZoomIn || swipe == ZoomOut) {
        SendKey(pid, swipe == ZoomIn ? kVK_ANSI_Equal : kVK_ANSI_Minus, kCGEventFlagMaskControl, held);
        return;
    }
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
    unsigned mask = 0;
    for (Swipe i = TapThree; i < SwipeCount; i++) if (SwipeEnabled(i)) mask |= 1u << i;
    atomic_store(&extras, mask);
    atomic_store(&clientPID, [self remotePID]);
    RefreshGuard();
    self.toggle.title = self.enabled ? @"Disable" : @"Enable";
    NSStatusBarButton *button = self.status.button;
    button.image = MenuIcon(self.enabled, !self.tap || !self.devices);
    button.imagePosition = NSImageOnly;
    button.toolTip = [@"Macindows · " stringByAppendingString:self.statusSummary];
    [button setAccessibilityLabel:button.toolTip];
    // Publish only the displayed state, never input events.
    [NSUserDefaults.standardUserDefaults setObject:@{
        @"pid": @(NSProcessInfo.processInfo.processIdentifier),
        @"summary": [self statusSummary],
        @"delay": [NSString stringWithFormat:@"Focus delay · %@", self.delayLabel.stringValue],
        @"swipes": [NSString stringWithFormat:@"Gestures · %@ · Desktop 3–5 · Vertical %@ · Horizontal %@ · Up %@ · Down %@ · Left & Right %@ · Spread %@ · Pinch %@",
                     atomic_load(&splitSwipes) ? @"Windows 3 / Mac 4+" : @"Standard",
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
    NSString *name = version.length ? [NSString stringWithFormat:@"Macindows (v%@)", version]
                                    : @"Macindows";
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
            ? [defaults integerForKey:ProfileKey(LastDelayKey)] : 0;
    }
    [defaults setInteger:ticks forKey:ProfileKey(DelayKey)];
    if (ticks > 0) [defaults setInteger:ticks forKey:ProfileKey(LastDelayKey)];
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
    BOOL enabled = ![defaults boolForKey:ProfileKey(preference)];
    [defaults setBool:enabled forKey:ProfileKey(preference)];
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
        item.state = [NSUserDefaults.standardUserDefaults boolForKey:ProfileKey(entry->preference)]
            ? NSControlStateValueOn : NSControlStateValueOff;
        if (entry->key == kVK_Space) item.toolTip = @"Ignore Command alone and send Ctrl + Escape for ⌘Space. This replaces Spotlight while the remote app is active.";
        if (entry->key == kVK_Tab) item.toolTip = @"Command + Tab and Shift + Command + Tab stay on the Mac during the focus delay.";
        [self addCheckboxToItem:item];
    }
    return menu;
}

- (void)toggleSwipe:(NSMenuItem *)item {
    Swipe swipe = item.tag;
    BOOL enabled = !SwipeEnabled(swipe);
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:ProfileKey(SwipeKeys[swipe])];
    item.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
    [(NSButton *)item.view.subviews.firstObject setState:item.state];
    [self updateMenu];
}

- (void)toggleSplit:(NSMenuItem *)item {
    BOOL split = !atomic_load(&splitSwipes);
    [NSUserDefaults.standardUserDefaults setBool:split forKey:ProfileKey(SplitKey)];
    ReadSwipeSettings();
    item.state = split;
    [(NSButton *)item.view.subviews.firstObject setState:item.state];
    NSMenuItem *follow = [item.menu itemWithTitle:@"Follow macOS Swipe Settings"];
    [(NSButton *)follow.view.subviews.firstObject setEnabled:!split];
    [self updateMenu];
}

- (void)toggleFollowMac:(NSMenuItem *)item {
    if (atomic_load(&splitSwipes)) return;
    BOOL enabled = ![NSUserDefaults.standardUserDefaults boolForKey:ProfileKey(FollowKey)];
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:ProfileKey(FollowKey)];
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
        {SpreadOut, @"Spread Out (3–5) — Toggle Desktop"},
        {PinchIn, @"Pinch In (3–5) — Toggle Desktop"},
        {Back, @"Two Fingers — Left Back / Right Forward"},
        {ZoomIn, @"Two-Finger Pinch — Zoom"},
        {TapThree, @"Three-Finger Tap — Middle Click"},
        {TapFour, @"Four-Finger Tap — Start Menu"}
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
    follow.state = [NSUserDefaults.standardUserDefaults boolForKey:ProfileKey(FollowKey)]
        ? NSControlStateValueOn : NSControlStateValueOff;
    follow.toolTip = @"Use macOS finger counts for vertical and horizontal swipes. Uncheck for four-finger directional swipes. Spread and pinch accept three to five contacts.";
    [self addCheckboxToItem:follow];
    [(NSButton *)follow.view.subviews.firstObject setEnabled:!atomic_load(&splitSwipes)];
    NSMenuItem *split = [menu addItemWithTitle:@"3 Fingers for Windows, 4+ for Mac"
        action:@selector(toggleSplit:) keyEquivalent:@""];
    split.target = self;
    split.state = atomic_load(&splitSwipes);
    split.toolTip = @"Use three fingers for enabled Windows swipes in all directions. Four or more stay on the Mac. Spread and pinch are unchanged.";
    [self addCheckboxToItem:split];
    return menu;
}

- (void)toggleEnabled:(id)sender {
    CancelHover();
    menuAccessible = NO;
    allowMenuUntil = 0;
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
                                    CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(30) | CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) |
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
    if (item.action == @selector(toggleFollowMac:)) return !atomic_load(&splitSwipes);
    if (item == self.updateItem) return !self.updating;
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
    CancelHover();
    menuAccessible = NO;
    allowMenuUntil = 0;
    NSRunningApplication *app = notification.userInfo[NSWorkspaceApplicationKey];
    BOOL windowsFront = IsClient(app.bundleIdentifier);
    if (windowsFront && ![profileID isEqual:app.bundleIdentifier]) [self selectProfile:app.bundleIdentifier];
    RecordActivation(windowsFront, NSProcessInfo.processInfo.systemUptime);
    atomic_store(&clientPID, [self remotePID]);
    RefreshGuard();
    if (windowsFront) {
        ReadSwipeSettings();
        [self updateMenu];
    }
    if (modifierTarget && modifierTarget != [self remotePID]) FinishModifier(0);
}

- (void)selectProfile:(NSString *)identifier {
    FinishModifier(0);
    profileID = [identifier copy];
    [self rebuildSettings];
    [self updateMenu];
}

- (void)chooseClient:(NSMenuItem *)item {
    [self selectProfile:item.representedObject];
}

- (void)addClient:(id)sender {
    NSOpenPanel *panel = NSOpenPanel.openPanel;
    panel.allowedContentTypes = @[UTTypeApplicationBundle];
    panel.directoryURL = [NSURL fileURLWithPath:@"/Applications"];
    panel.message = @"Choose a remote desktop client. Remapping applies throughout that app, including its local windows.";
    panel.prompt = @"Add Profile";
    [NSApp activate];
    if ([panel runModal] != NSModalResponseOK) return;
    NSString *identifier = [NSBundle bundleWithURL:panel.URL].bundleIdentifier;
    if (!identifier.length || [identifier isEqual:NSBundle.mainBundle.bundleIdentifier]) {
        Notice(@"Choose a different app", @"Select a remote desktop client with a bundle identifier.");
        return;
    }
    if (!IsClient(identifier)) {
        NSMutableDictionary *clients = Profiles().mutableCopy;
        clients[identifier] = panel.URL.lastPathComponent.stringByDeletingPathExtension;
        [NSUserDefaults.standardUserDefaults setObject:clients forKey:@"ClientProfiles"];
    }
    [self selectProfile:identifier];
}

- (void)removeClient:(id)sender {
    if ([profileID isEqual:RemoteBundleID]) return;
    NSMutableDictionary *clients = Profiles().mutableCopy;
    [clients removeObjectForKey:profileID];
    [NSUserDefaults.standardUserDefaults setObject:clients forKey:@"ClientProfiles"];
    [self selectProfile:RemoteBundleID];
}

- (void)addProfilesTo:(NSMenu *)settings {
    NSMenu *profiles = [[NSMenu alloc] initWithTitle:@"App Profiles"];
    [settings addItemWithTitle:[@"Profile · " stringByAppendingString:ProfileName()]
                        action:NULL keyEquivalent:@""].submenu = profiles;
    NSDictionary *clients = Profiles();
    NSArray *ids = [@[RemoteBundleID] arrayByAddingObjectsFromArray:
        [clients.allKeys sortedArrayUsingSelector:@selector(compare:)]];
    for (NSString *identifier in ids) {
        NSMenuItem *item = [profiles addItemWithTitle:clients[identifier] ?: @"Windows App"
            action:@selector(chooseClient:) keyEquivalent:@""];
        item.representedObject = identifier;
        item.toolTip = identifier;
        item.target = self;
        item.state = [profileID isEqual:identifier];
    }
    [profiles addItem:NSMenuItem.separatorItem];
    [profiles addItemWithTitle:@"Add Remote App…" action:@selector(addClient:) keyEquivalent:@""].target = self;
    if (![profileID isEqual:RemoteBundleID])
        [profiles addItemWithTitle:@"Remove from Remote Apps" action:@selector(removeClient:) keyEquivalent:@""].target = self;
}

- (void)saveMappings:(NSDictionary *)mappings {
    [NSUserDefaults.standardUserDefaults setObject:mappings forKey:ProfileKey(@"CustomMappings")];
    [self rebuildSettings];
    [self updateMenu];
}

- (void)removeMapping:(NSMenuItem *)item {
    NSMutableDictionary *mappings = customMappings.mutableCopy;
    [mappings removeObjectForKey:item.representedObject];
    [self saveMappings:mappings];
}

- (void)addMapping:(id)sender {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Add a shortcut";
    alert.informativeText = [NSString stringWithFormat:@"Applies to %@. Custom shortcuts override matching shortcuts until removed. Command-Tab is reserved.", ProfileName()];
    NSView *form = [[NSView alloc] initWithFrame:NSMakeRect(0,0,326,78)];
    for (int i=0; i<2; i++) {
        NSTextField *label = [NSTextField labelWithString:i ? @"Windows" : @"Mac"];
        label.frame = NSMakeRect(0,i ? 10 : 49,68,18);
        [form addSubview:label];
    }
    NSPopUpButton *input = ShortcutPicker(form,70,44,136,@[@"⌘", @"⇧⌘"]);
    NSPopUpButton *source = ShortcutPicker(form,210,44,114,[KeyNames() subarrayWithRange:NSMakeRange(0,KeyNames().count-1)]);
    NSPopUpButton *output = ShortcutPicker(form,70,5,136,@[@"Ctrl",@"Alt",@"Win",@"Shift",@"Ctrl + Shift",@"Alt + Shift",@"Win + Shift",@"Ctrl + Alt",@"Win + Ctrl",@"None"]);
    NSPopUpButton *dest = ShortcutPicker(form,210,5,114,KeyNames());
    CGEventFlags ctrl = kCGEventFlagMaskControl, alt = kCGEventFlagMaskAlternate;
    CGEventFlags win = kCGEventFlagMaskCommand, shift = kCGEventFlagMaskShift;
    CGEventFlags flags[] = {ctrl,alt,win,shift,ctrl|shift,alt|shift,win|shift,ctrl|alt,win|ctrl,0};
    alert.accessoryView = form;
    [alert addButtonWithTitle:@"Save"];
    [alert addButtonWithTitle:@"Cancel"];
    [NSApp activate];
    if ([alert runModal] != NSAlertFirstButtonReturn) return;
    NSString *chord = Chord(keyCodes[source.indexOfSelectedItem], win | (input.indexOfSelectedItem ? shift : 0));
    NSString *title = [NSString stringWithFormat:@"%@%@ → %@%@",input.titleOfSelectedItem,source.titleOfSelectedItem,
        flags[output.indexOfSelectedItem] ? [output.titleOfSelectedItem stringByAppendingString:@" + "] : @"",dest.titleOfSelectedItem];
    NSMutableDictionary *mappings = customMappings.mutableCopy;
    mappings[chord] = @{@"title":title, @"key":@(keyCodes[dest.indexOfSelectedItem]), @"mods":@(flags[output.indexOfSelectedItem])};
    [self saveMappings:mappings];
}

- (void)addCustomTo:(NSMenu *)settings {
    NSMenu *custom = [[NSMenu alloc] initWithTitle:@"Custom Shortcuts"];
    [settings addItemWithTitle:custom.title action:NULL keyEquivalent:@""].submenu = custom;
    [custom addItemWithTitle:@"Add Shortcut…" action:@selector(addMapping:) keyEquivalent:@""].target = self;
    if (customMappings.count) [custom addItem:NSMenuItem.separatorItem];
    for (NSString *key in [customMappings.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSMenuItem *item = [custom addItemWithTitle:[@"Remove " stringByAppendingString:customMappings[key][@"title"]]
            action:@selector(removeMapping:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = key;
    }
}

- (void)toggleLogin:(NSMenuItem *)item {
    SMAppService *service = SMAppService.mainAppService;
    NSError *error = nil;
    if (service.status == SMAppServiceStatusEnabled) [service unregisterAndReturnError:&error];
    else if (service.status != SMAppServiceStatusRequiresApproval) [service registerAndReturnError:&error];
    if (error) Notice(@"Couldn’t change Launch at Login", error.localizedDescription);
    else if (service.status == SMAppServiceStatusRequiresApproval) [SMAppService openSystemSettingsLoginItems];
    item.state = service.status == SMAppServiceStatusEnabled;
    [(NSButton *)item.view.subviews.firstObject setState:item.state];
}

- (void)setUpdateStatus:(NSString *)status {
    self.updating = status != nil;
    self.updateItem.title = status ?: @"Check for Updates…";
}

- (void)finishUpdateWithError:(NSString *)message {
    [self setUpdateStatus:nil];
    Notice(@"Couldn’t install the update", message);
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)sender {
    return self.exchanging ? NSTerminateCancel : NSTerminateNow;
}

- (void)installCandidate:(NSURL *)candidate at:(NSURL *)current {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *stage = candidate.URLByDeletingLastPathComponent;
    self.exchanging = YES;
    [self setUpdateStatus:@"Restarting…"];
    if (!ExchangeApps(current, candidate)) {
        self.exchanging = NO;
        [fm removeItemAtURL:stage error:NULL];
        [self finishUpdateWithError:@"Couldn’t replace the app. Check that its folder is writable."];
        return;
    }
    NSWorkspaceOpenConfiguration *config = NSWorkspaceOpenConfiguration.configuration;
    config.createsNewApplicationInstance = YES;
    config.activates = NO;
    [NSWorkspace.sharedWorkspace openApplicationAtURL:current configuration:config completionHandler:^(NSRunningApplication *app, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.exchanging = NO;
            if (!app || error || app.terminated || app.processIdentifier == getpid()) {
                BOOL restored = ExchangeApps(current, candidate);
                if (restored) [fm removeItemAtURL:stage error:NULL];
                else [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[candidate]];
                [self finishUpdateWithError:restored ? @"The new app couldn’t start. Your previous version was restored." :
                    [@"The previous version is still available at " stringByAppendingString:candidate.path]];
                return;
            }
            [fm removeItemAtURL:stage error:NULL];
            [NSApp terminate:nil];
        });
    }];
}

- (void)downloadVersion:(NSString *)version asset:(NSDictionary *)asset {
    NSURL *current = NSBundle.mainBundle.bundleURL;
    NSString *link = [NSString stringWithFormat:@"%@download/v%@/%@", ReleasesURL, version, asset[@"name"]];
    NSURLRequest *request = [NSURLRequest requestWithURL:[NSURL URLWithString:link]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:60];
    [self setUpdateStatus:@"Downloading Update…"];
    [[NSURLSession.sharedSession downloadTaskWithRequest:request completionHandler:^(NSURL *file, NSURLResponse *response, NSError *error) {
        if (error || !file || [(NSHTTPURLResponse *)response statusCode] != 200) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self finishUpdateWithError:error.localizedDescription ?: @"The release download failed. Try again later."];
            });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self setUpdateStatus:@"Verifying Update…"]; });
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *stage = [current.URLByDeletingLastPathComponent URLByAppendingPathComponent:
            [@".macindows-update-" stringByAppendingString:NSUUID.UUID.UUIDString] isDirectory:YES];
        if (![fm createDirectoryAtURL:stage withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:NULL]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self finishUpdateWithError:@"Move Macindows to a writable folder, such as Applications in your home folder, then reopen it."];
            });
            return;
        }
        NSURL *candidate = [stage URLByAppendingPathComponent:@"Macindows.app" isDirectory:YES];
        NSString *problem = StageUpdate(file, asset, version, current, candidate);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (problem) {
                [fm removeItemAtURL:stage error:NULL];
                [self finishUpdateWithError:problem];
            } else [self installCandidate:candidate at:current];
        });
    }] resume];
}

- (void)checkUpdates:(id)sender {
    if (self.updating) return;
    [self setUpdateStatus:@"Checking for Updates…"];
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/repos/pvgavrilov/macindows/releases/latest"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:15];
    [request setValue:@"Macindows-macOS" forHTTPHeaderField:@"User-Agent"];
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        NSString *tag = [json isKindOfClass:NSDictionary.class] ? json[@"tag_name"] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setUpdateStatus:nil];
            if (error || [(NSHTTPURLResponse *)response statusCode] != 200 || !Matches(tag, @"v[0-9]+([.][0-9]+){1,2}")) {
                Notice(@"Couldn’t check for updates", error.localizedDescription ?: @"GitHub didn’t return a valid release. Try again later.");
                return;
            }
            NSString *installed = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
            NSString *version = [tag substringFromIndex:1];
            BOOL newer = [version compare:installed options:NSNumericSearch] == NSOrderedDescending;
            NSDictionary *asset = newer ? ReleaseAsset(json, version) : nil;
            NSAlert *alert = [NSAlert new];
            alert.messageText = newer ? [@"Macindows " stringByAppendingString:tag] : @"No newer release";
            NSString *info = [NSString stringWithFormat:@"Installed version %@\nLatest GitHub release %@", installed, tag];
            if (newer) info = [info stringByAppendingString:asset ?
                @"\n\nDownload and verify the update, then restart Macindows? Your settings will be kept." :
                @"\n\nNo compatible Apple silicon download with a checksum is available."];
            alert.informativeText = info;
            if (asset) [alert addButtonWithTitle:@"Install & Restart"];
            [alert addButtonWithTitle:asset ? @"Later" : @"OK"];
            [alert addButtonWithTitle:@"View Release"];
            [NSApp activate];
            NSModalResponse choice = [alert runModal];
            if (asset && choice == NSAlertFirstButtonReturn) [self downloadVersion:version asset:asset];
            if (choice == (asset ? NSAlertThirdButtonReturn : NSAlertSecondButtonReturn))
                [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[ReleasesURL stringByAppendingString:@"latest"]]];
        });
    }] resume];
}

- (void)toggleTopEdge:(NSMenuItem *)item {
    CancelHover();
    menuAccessible = NO;
    allowMenuUntil = 0;
    protectTopEdge = !protectTopEdge;
    [NSUserDefaults.standardUserDefaults setBool:protectTopEdge forKey:ProfileKey(GuardKey)];
    RefreshGuard();
    item.state = protectTopEdge;
    [(NSButton *)item.view.subviews.firstObject setState:item.state];
}

- (void)addExtrasTo:(NSMenu *)settings {
    protectTopEdge = [NSUserDefaults.standardUserDefaults boolForKey:ProfileKey(GuardKey)];
    NSMenuItem *edge = [settings addItemWithTitle:@"Delay Full-Screen Menu Bar"
        action:@selector(toggleTopEdge:) keyEquivalent:@""];
    edge.target = self;
    edge.state = protectTopEdge;
    edge.toolTip = @"Pause at the top for 0.45 seconds to show the Mac menu bar. Hold Option to show it immediately.";
    [self addCheckboxToItem:edge];
    NSMenuItem *login = [settings addItemWithTitle:@"Launch at Login" action:@selector(toggleLogin:) keyEquivalent:@""];
    login.target = self;
    login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled;
    [self addCheckboxToItem:login];
    self.updateItem = [settings addItemWithTitle:self.updateItem.title ?: @"Check for Updates…"
                                         action:@selector(checkUpdates:) keyEquivalent:@""];
    self.updateItem.target = self;
}

- (void)rebuildSettings {
    NSMenu *menu = self.status.menu;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *values = [NSMutableDictionary dictionary];
    values[ProfileKey(DelayKey)] = values[ProfileKey(LastDelayKey)] = @10;
    values[ProfileKey(FollowKey)] = @YES;
    for (Swipe i = SwipeUp; i <= PinchIn; i++)
        values[ProfileKey(SwipeKeys[i])] = @(i != SwipeLeft && i != SwipeRight);
    for (NSInteger i = 0; i < shortcutCount; i++)
        values[ProfileKey(shortcuts[i].preference)] = @(!shortcuts[i].optIn);
    [defaults registerDefaults:values];
    ReadSwipeSettings();
    customMappings = [defaults dictionaryForKey:ProfileKey(@"CustomMappings")] ?: @{};
    NSMenu *settings = [[NSMenu alloc] initWithTitle:@"Settings"];
    NSMenuItem *root = [menu itemWithTitle:settings.title] ?:
        [menu addItemWithTitle:settings.title action:NULL keyEquivalent:@""];
    root.submenu = settings;
    [self addProfilesTo:settings];
    NSMenu *keyboard = [self shortcutMenu];
    [settings addItemWithTitle:keyboard.title action:NULL keyEquivalent:@""].submenu = keyboard;
    NSMenu *swipes = [self swipeMenu];
    [settings addItemWithTitle:swipes.title action:NULL keyEquivalent:@""].submenu = swipes;
    [self addCustomTo:settings];
    [settings addItem:[self delaySetting]];
    [settings addItem:NSMenuItem.separatorItem];
    [settings addItemWithTitle:@"Check Input Permissions" action:@selector(requestPermissions:)
                 keyEquivalent:@""].target = self;

    [self addExtrasTo:settings];
}

- (void)openRepository:(id)sender {
    NSURL *url = [NSURL URLWithString:@"https://github.com/pvgavrilov/macindows"];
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
    profileID = RemoteBundleID;
    if (![defaults objectForKey:SideSwipeKey]) {
        BOOL sides = [defaults boolForKey:@"SwipeLeft"] || [defaults boolForKey:@"SwipeRight"];
        [defaults setBool:sides forKey:ProfileKey(SideSwipeKey)];
    }
    if (![defaults objectForKey:@"MapSwitchAppsReverse"] && [defaults objectForKey:@"MapSwitchApps"])
        [defaults setBool:[defaults boolForKey:@"MapSwitchApps"] forKey:@"MapSwitchAppsReverse"];
    NSString *frontID = NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier;
    if (IsClient(frontID)) profileID = frontID;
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

    [self rebuildSettings];
    [menu addItemWithTitle:@"Quit" action:@selector(quitHelper:) keyEquivalent:@"q"].target = self;
    [NSWorkspace.sharedWorkspace.notificationCenter addObserver:self
        selector:@selector(focusChanged:) name:NSWorkspaceDidActivateApplicationNotification object:nil];
    ReportGestures();
    [self startTrackpad];
    [self startKeyboard];
    [NSTimer scheduledTimerWithTimeInterval:.35 repeats:YES block:^(NSTimer *timer) {
        RefreshGuard();
    }];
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
                fprintf(stderr, "No status available from a running Macindows app.\n");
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
