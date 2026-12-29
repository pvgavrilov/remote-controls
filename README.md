# Remote Controls for Mac

Use familiar Mac shortcuts and four-finger gestures in a remote Windows session.
Remote Controls runs in the menu bar and applies remaps only while Microsoft
Windows App is in front. No additional software is required on Windows.

## Install or update

The [v0.5 ZIP](https://github.com/rettyboi/remote-controls/releases/download/v0.5/Remote-Controls-0.5-macOS-arm64.zip)
contains the compiled app and this guide for **Apple silicon Macs running
macOS 26 or later**. The app is locally signed and has no Apple notarization.
macOS may block a downloaded copy from opening.

1. Quit the previous copy from its menu-bar icon. Unzip the download and
   replace the app in its existing location. For a first install, move
   **Remote Controls.app** to Applications.
2. Open the app and click the window panes icon in the menu bar. A pointer
   means active, pause bars mean disabled, and an exclamation mark means
   an input needs attention.
3. If the keyboard needs permission, choose **Settings → Check Input Permissions**.
   Allow Remote Controls in **System Settings → Privacy & Security → Accessibility**
   and, if prompted, **Input Monitoring**. Quit and reopen the app if needed.
4. Check that the keyboard and trackpad both show **ready**. Choose **Enable**
   if remapping is paused. Connect to Windows and try **Control + Option + Escape**
   in full screen first.

## Controls

| Input | While Windows App is active |
| --- | --- |
| Four-finger swipe up | Open Windows Task View |
| Four-finger swipe down | Send Escape to dismiss Task View |
| Four-finger swipe left (off by default) | Show the Windows desktop to the left |
| Four-finger swipe right (off by default) | Show the Windows desktop to the right |
| Command + A | Select all in Windows with Ctrl + A |
| Command + C / V / X | Copy, paste, or cut with Ctrl + C / V / X |
| Command + Z | Undo with Ctrl + Z |
| Command + Shift + Z | Redo with Ctrl + Y |
| Command + S | Save with Ctrl + S |
| Command + F | Find with Ctrl + F |
| Command + W | Close the current tab or document with Ctrl + W |
| Command + T | Open a new tab with Ctrl + T |
| Command + Shift + T | Reopen the last closed tab with Ctrl + Shift + T |
| Command + Tab | Switch Windows apps with Alt + Tab |
| Command + Shift + Tab | Switch Windows apps in reverse with Alt + Shift + Tab |
| Control + Option + Escape | Exit macOS full screen for the remote window |

### Keyboard shortcuts

Open **Settings → Keyboard Shortcuts** to turn individual remaps on or off.
All twelve switches start enabled. Click several settings in a row without reopening the menu. **Switch Apps** covers both directions.
For one second after Windows App gains focus, Command + Tab and Command +
Shift + Tab still switch Mac apps. This lets you switch back immediately
if you opened the wrong app. After that, start a new Command + Tab shortcut
to cycle through Windows apps. Hold Command and tap Tab to cycle, then release
Command to select the app. Other keyboard shortcuts work immediately.
Redo uses Ctrl + Y, which some Windows programs handle differently.

If the request to exit full screen fails, Remote Controls pauses remapping
so you can switch back to the Mac. Choose **Enable** to resume.

### Four-finger swipes

Open **Settings → Four-Finger Swipes** to choose which gestures to send
to Windows. Swipes that start within one second of Windows App gaining focus
stay with macOS for the whole gesture. Up and down are enabled by default.
Swipe down sends Escape even when Task View is closed, so it can also dismiss
a dialog in the active Windows app.

**Swipe Left & Right — Switch Desktops** controls both directions. It starts
off on a new installation. If either side swipe was enabled before updating,
both are enabled after the update. Create two or more Windows desktops to test it. Unchecked directions are left to macOS.
Keyboard and gesture preferences persist across restarts.

If macOS also switches Spaces or opens Mission Control, review **System Settings
→ Trackpad → More Gestures**. Changes there affect all Mac apps.

## Diagnostics

From the folder containing the app, run the following command while the app is open.

```sh
"Remote Controls.app/Contents/MacOS/RemoteControls" --status
```

It reports input readiness, remapping status, swipe settings, and gesture counts
since launch. It does not store keystrokes or individual gesture traces.

## Edit and rebuild

Open **Git Repo** from the menu to access the [source and build script](https://github.com/rettyboi/remote-controls).
With Apple’s Command Line Tools installed, quit the running app, run
`./build.sh` from the repository root, and reopen the rebuilt app. The build uses the local Keychain
identity `Remote Controls Local Signing`. Keep this key, app location and bundle
ID stable across builds. When switching signing identities, you may need to
remove and re-add the app once in Accessibility. On another Mac, set
`SIGNING_IDENTITY` to your own code-signing identity. The private key stays
in Keychain. The trackpad reader uses Apple's private
MultitouchSupport interface, so a future macOS update may require changes.

## Compatibility and credits

Remote Controls is an independent project. Microsoft and Apple do not
sponsor or endorse it. Windows and Microsoft are trademarks of the
Microsoft group of companies. Mac and macOS are trademarks of Apple Inc.

The gesture filter uses undocumented Dock event fields described by
[OOMOL Lab’s dockswipe](https://github.com/oomol-lab/dockswipe)
([MIT license](https://github.com/oomol-lab/dockswipe/blob/main/LICENSE)).
The app reads trackpad contacts through the copy of MultitouchSupport
installed with macOS. Changes to either interface can affect swipe behavior.
