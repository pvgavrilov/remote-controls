# Macindows

Use familiar Mac shortcuts and trackpad gestures in a remote Windows session.
Macindows runs in the menu bar and applies remaps only while Microsoft
Windows App or another configured remote client is in front. No additional software is required on Windows.

## Install or update

The [v0.11 ZIP](https://github.com/pvgavrilov/macindows/releases/download/v0.11/Macindows-0.11-macOS-arm64.zip)
contains the compiled app and this guide for **Apple silicon Macs running
macOS 26 or later**. The app is locally signed and has no Apple notarization.
macOS may block a downloaded copy from opening.

**Upgrading from Remote Controls v0.8 or earlier?** Quit Remote Controls,
install Macindows once using the ZIP, and retire the old copy. Both apps use
the same settings and should not run together. Check Launch at Login after
the move. If macOS asks, grant permissions to Macindows.

1. Unzip the download and move **Macindows.app** to Applications.
2. Open the app and click the window panes icon in the menu bar. A pointer
   means active, pause bars mean disabled, and an exclamation mark means
   an input needs attention.
3. If the keyboard needs permission, choose **Settings → Check Input Permissions**.
   Allow Macindows in **System Settings → Privacy & Security → Accessibility**
   and, if prompted, **Input Monitoring**. Quit and reopen the app if needed.
4. Check that the keyboard and trackpad both show **ready**. Choose **Enable**
   if remapping is paused. Connect to Windows and try **Control + Option + Escape**
   in full screen first.

## Controls

| Input | While Windows App is active |
| --- | --- |
| Swipe up | Open Windows Task View |
| Swipe down | Send Escape to dismiss Task View |
| Swipe left or right (off by default) | Switch to the Windows desktop in that direction |
| Spread three to five fingers | Toggle the Windows desktop with Win + D |
| Pinch three to five fingers | Toggle the Windows desktop with Win + D |
| Two-finger swipe left / right (optional) | Back / forward with Alt + Left / Right |
| Two-finger spread / pinch (optional) | Zoom in / out one step with Ctrl + Equals / Minus |
| Three-finger tap (optional) | Middle click at the pointer |
| Four-finger tap (optional) | Open Start with Ctrl + Escape |
| Command + A | Select all in Windows with Ctrl + A |
| Command + C / V / X | Copy, paste, or cut with Ctrl + C / V / X |
| Command + Z | Undo with Ctrl + Z |
| Command + Shift + Z | Redo with Ctrl + Y |
| Command + S | Save with Ctrl + S |
| Command + F | Find with Ctrl + F |
| Command + P | Print with Ctrl + P |
| Command + L | Focus the address bar with Ctrl + L |
| Command + N | Open a new window with Ctrl + N |
| Command + Shift + N | Open a private window in Chrome or Edge with Ctrl + Shift + N |
| Command + D | Bookmark the page with Ctrl + D |
| Command + Shift + R | Hard refresh with Ctrl + Shift + R |
| Command + Plus / Minus / 0 | Zoom in, zoom out, or reset with Ctrl + Plus / Minus / 0 |
| Command + 1 through 8 | Select a numbered tab with Ctrl + 1 through 8 |
| Command + 9 | Select the last tab with Ctrl + 9 |
| Command + Left / Right | Go to the beginning or end of the line with Home / End |
| Option + Left / Right | Move by word with Ctrl + Left / Right |
| Command + R | Reload the current page with Ctrl + R |
| Command + W | Close the current tab or document with Ctrl + W |
| Command + T | Open a new tab with Ctrl + T |
| Command + Shift + T | Reopen the last closed tab with Ctrl + Shift + T |
| Command + Tab | Switch Windows apps with Alt + Tab |
| Command + Shift + Tab | Switch Windows apps in reverse with Alt + Shift + Tab |
| Command + Shift + V | Paste plain text with Ctrl + Shift + V where supported |
| Command + Backspace | Delete the preceding word with Ctrl + Backspace |
| Command + Up / Down | Document start / end with Ctrl + Home / End |
| Command + [ / ] | Back / forward with Alt + Left / Right |
| Command + E | File Explorer with Win + E |
| Command + Space (optional) | Open Start with Ctrl + Escape and ignore Command alone |
| Command + Shift + Escape | Task Manager with Ctrl + Shift + Escape |
| Command + Q (optional) | Close active window with Alt + F4 |
| Command + M (optional) | Restore or minimize with Win + Down |
| Command + Shift + 4 (optional) | Screen snip with Win + Shift + S |
| Command + Shift + arrows (optional) | Snap, maximize or restore with Win + arrows |
| Control + Option + Escape | Exit macOS full screen for the remote window |

### Keyboard shortcuts

Open **Settings → Keyboard Shortcuts**. All 52 shortcuts have individual switches.
Changes persist across restarts. Optional shortcuts start off to preserve familiar Mac commands.

- **Editing** includes clipboard actions, undo, redo, save, find, and print.
- **Browser** includes the address bar, windows, tabs, bookmarks, reload, and zoom.
- **Navigation** includes line and word movement and nine numbered tab shortcuts.
- **Application Switching** has separate forward and reverse switches.

- **Windows** includes File Explorer, Task Manager, screen capture and window controls.
- **Window Snapping** has a switch for each arrow direction.

The groups organize the menu. Mappings apply throughout Windows App, so the
result depends on which Windows program has focus. Zoom In accepts both
Command + Equals and Command + Plus on a US keyboard.

Enable **Windows → ⌘Space Start Menu Instead of ⌘ Alone** to replace Spotlight
while the selected remote client is active. A custom ⌘Space mapping takes priority.

Hold Command and tap Tab to cycle through Windows apps, then release Command
to select the app. Redo uses Ctrl + Y, which some Windows programs handle differently.

If the request to exit full screen fails, Macindows pauses remapping
so you can switch back to the Mac. Choose **Enable** to resume.

### Custom shortcuts and app profiles

Choose **Settings → Custom Shortcuts → Add Shortcut**. Pick Command or
Shift + Command and a key, then choose the Windows modifiers and key.
Command + Tab is reserved for the app switcher. A custom mapping takes
priority over its built-in equivalent. Save the same input again to replace
it, or select its **Remove** entry to return to the built-in behavior.

**Settings → Profile → Add Remote App** adds a local remote desktop client.
Each app has its own shortcuts, gestures, and focus delay. Select a profile
to edit it. Focusing a configured client selects its profile automatically.
Removing an app stops remapping for it and retains its settings for later.
The main Enable/Disable command applies to every profile. Remapping covers
the entire client, including local dialogs. Clients may forward keys differently.

### Startup and updates

**Settings → Launch at Login** uses macOS Login Items. Approve the item
in System Settings if requested.

Choose **Settings → Check for Updates**.
When a newer GitHub release is available, select **Install & Restart** to
download it and replace the app in its current folder. Choose **Later** to
skip it or **View Release** to read the release notes. Macindows keeps
your settings. In-app installation is available starting with v0.9.

The updater needs a writable installation folder and a release ZIP named
`Macindows-<version>-macOS-arm64.zip`. It verifies the GitHub SHA-256
digest, app signature, signing certificate, bundle ID and version before
replacing the app. It restores the previous copy if macOS reports a launch
failure. A build signed with a different certificate needs a manual update.
The updater checks for newer version numbers only, so replacing the ZIP for
an existing tag won’t trigger an update.

### Full-screen menu bar

Turn on **Settings → Delay Full-Screen Menu Bar** to avoid revealing the Mac
menu bar when reaching for controls at the top of a full-screen remote window.
Pause at the top for 0.45 seconds to reveal the bar, or hold Option while
moving to the top for immediate access. Move away or click to cancel the
pending reveal. This setting is off by default and saved per app profile.

### Focus delay

**Settings → Focus Delay** keeps Command + Tab, Shift + Command + Tab, and
trackpad gestures on the Mac briefly after Windows App gains focus. Other
shortcuts work immediately. Swipes that start during the delay stay on the
Mac until you lift your fingers.

The default is 1 second. Use the arrows to adjust the delay in 0.1-second
steps up to 60 seconds. Set it to zero or uncheck the box to disable it.
Checking the box again restores the last nonzero duration. Changes persist
across restarts and apply the next time Windows App gains focus.

### Trackpad gestures

Under **Settings → Trackpad Gestures**, turn on **3 Fingers for Windows,
4+ for Mac** to split directional swipes for this profile. Enable **Swipe
Left & Right** to switch Windows desktops with three fingers. Three fingers
up opens Task View and down sends Escape. Four or more fingers stay on the
Mac for Spaces, Mission Control and App Exposé. If the Dock hasn't begun a
swipe, Macindows uses the standard macOS Control + arrow shortcuts. Keep
those shortcuts enabled. Pinch and spread remain separate.

With the split off, **Follow macOS Swipe Settings** reads
the directional finger counts on launch and whenever Windows App gains focus.
Some Macs recognize both three and four fingers. Uncheck it for four-finger
swipes only. The helper reads local trackpad preferences without changing them.
If those preferences are unavailable, it falls back to four fingers.

- Up and down start enabled. Down sends Escape even outside Task View.
- **Swipe Left & Right** controls both directions. It starts off on new installs.
- **Spread Out** and **Pinch In** have separate switches. Both accept three
  to five contacts, including a thumb. Lift your fingers between gestures.
  Spread or pinch deliberately. Once the fingers travel together in a
  swipe, curling them at the end should not toggle the desktop.
  Both gestures send Win + D to show or hide the desktop.

- Two-finger navigation and zoom and three- and four-finger taps start off.
  These can overlap with macOS or client gestures. Enable one at a time
  and turn it off if you see duplicate actions. Lift between zoom steps.

The focus delay applies to all these gestures. Disabled gestures are left to macOS.

## Diagnostics

From the folder containing the app, run the following command while the app is open.

```sh
"Macindows.app/Contents/MacOS/Macindows" --status
```

It reports input readiness, remapping status, swipe settings, and gesture counts
since launch. Five-finger starts count gestures that reached five contacts.
Five-finger toggles count desktop shortcuts sent for those gestures.
Dock zooms count filtered macOS zoom gestures. Assisted counts five-finger
toggles that used the macOS signal together with measured finger movement.
The app does not store keystrokes or individual gesture traces.

## Build from source

Install Apple's Command Line Tools and clone the [repository](https://github.com/pvgavrilov/macindows).
Quit any running copy before rebuilding. From the repository root, use a
code-signing identity available in your login Keychain.

```sh
security find-identity -p codesigning
SIGNING_IDENTITY="Your code-signing identity" ./build.sh
open "Macindows.app"
```

The default identity is `Remote Controls Local Signing` if you omit
`SIGNING_IDENTITY`. Keep the identity, app location, and bundle ID stable
to help preserve Accessibility permissions. Switching identities may require
removing and re-adding the app in Accessibility.

## macOS integration

The keyboard shortcut handler uses a session event tap. Trackpad support
loads the private MultitouchSupport framework from macOS at runtime.
The app also filters undocumented Dock swipe events. Future macOS changes
may affect either gesture interface. The repository and release ZIP do not
include Apple frameworks or SDK headers.

## Compatibility and credits

Macindows is an independent project. Microsoft and Apple do not
sponsor or endorse it. Windows and Microsoft are trademarks of the
Microsoft group of companies. Mac and macOS are trademarks of Apple Inc.

The gesture filter uses undocumented Dock event fields described by
[OOMOL Lab’s dockswipe](https://github.com/oomol-lab/dockswipe)
([MIT license](https://github.com/oomol-lab/dockswipe/blob/main/LICENSE)).

## License

Macindows is available under the [MIT License](LICENSE).
