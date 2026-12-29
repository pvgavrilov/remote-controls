# Remote Controls for Mac

A small menu-bar app for Microsoft's Windows App on macOS. The source and build
script are included. It uses the Windows App bundle ID found on this Mac.

| Input | While Windows App is active |
| --- | --- |
| Four-finger swipe up | Open Windows Task View |
| Four-finger swipe left (off by default) | Show the Windows desktop to the left |
| Four-finger swipe right (off by default) | Show the Windows desktop to the right |
| Command + Tab | Switch Windows apps with Alt + Tab |
| Command + Shift + Tab | Switch Windows apps in reverse with Alt + Shift + Tab |
| Control + Option + Escape | Exit macOS full screen for the remote window |

Hold Command and tap Tab repeatedly, then release Command to select the app.

If the full-screen request fails, the escape shortcut pauses the remaps so
Command + Tab works on the Mac again. Choose **Enable** from the Remote Controls menu. You can also
move your pointer to the top edge in full screen and use the Mac window controls.

Choose **Git Repo** below **Enable** or **Disable** to open the
[private GitHub repository](https://github.com/rettyboi/remote-controls)
in your default browser.

## Four-finger swipes

Click the window panes icon and open **Settings → Four-Finger Swipes**. Check each direction
you want to send to Windows. Changes apply immediately and persist across
restarts. Unchecked directions use your normal macOS gesture settings.
These switches also apply when Windows Bridge is on.

## Set up

1. Open **Remote Controls.app** from the extracted folder. Look for three window panes and a pointer
   in the Mac menu bar.
2. In that menu, choose **Settings → Check Input Permissions**. Allow Remote Controls under
   **System Settings → Privacy & Security → Accessibility** and, if macOS asks,
   **Input Monitoring**. Quit and reopen the helper if permission status does
   not refresh. The menu should show **Trackpad = ready** and **Keyboard = ready**.
3. Try the enabled controls with Windows App focused. Try **Control + Option +
   Escape** first in full screen. Create at least two Windows desktops before
   testing side swipes.
4. If a swipe also switches your Mac's Spaces or activates Mission Control,
   change the conflicting gesture to three fingers where available, or turn it
   off under **System Settings → Trackpad → More Gestures**. macOS applies
   those Trackpad settings across apps. The helper's mappings apply only
   while Windows App is the frontmost Mac app.

## Windows bridge

Start with the built-in direct mode. If Windows App does not forward the
gesture-generated Windows-key shortcuts, use the included AutoHotkey v2
script on the **Windows PC** and select **Settings → Use Windows Bridge** on the
Mac. The bridge sends Ctrl + Shift + F10, F11, and F12 in place of the
Windows-key gesture shortcuts. The script turns those inputs into Windows
Task View and desktop switching. These three bindings are active on the
Windows PC while the bridge script runs.

## Edit and rebuild

Adjust the mappings or swipe sensitivity in RemoteControls.m. Quit the
running helper, then run ./build.sh from this directory (requires Apple's
Command Line Tools) and reopen the rebuilt app. The build uses the local Keychain
identity `Remote Controls Local Signing`. Keep this key, app location and bundle
ID stable across builds. When switching signing identities, you may need to
remove and re-add the app once in Accessibility. On another Mac, set
`SIGNING_IDENTITY` to your own code-signing identity. The private key stays
in Keychain. The trackpad reader uses Apple's private
MultitouchSupport interface, so a future macOS update may require changes.

## Read the current status

The icon shows a pointer when active, pause bars when paused, and an
exclamation mark when an input needs attention. Hover for full details. The read-only
status section lists trackpad and keyboard readiness.
From the build directory, run
`"Remote Controls.app/Contents/MacOS/RemoteControls" --status`.
This reports input readiness, enabled shortcuts, and gesture counts since
launch. It does not store keystrokes or individual gesture traces.
