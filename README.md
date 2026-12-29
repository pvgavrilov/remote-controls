# Remote Controls for Mac

A small menu-bar app for Microsoft's Windows App on macOS. The source and build
script are included. It uses the Windows App bundle ID found on this Mac.

| Input | While Windows App is active |
| --- | --- |
| Four-finger swipe up | Open Windows Task View |
| Four-finger swipe left | Show the Windows desktop to the right |
| Four-finger swipe right | Show the Windows desktop to the left |
| Command + Tab | Send Ctrl + Tab to Windows |
| Command + Shift + Tab | Send Ctrl + Shift + Tab to Windows |
| Control + Option + Escape | Exit macOS full screen for the remote window |

If the full-screen request fails, the escape shortcut pauses the remaps so
Command + Tab works on the Mac again. Resume from the Remote menu. You can also
move your pointer to the top edge in full screen and use the Mac window controls.

## Set up

1. Open **Remote Controls.app** from the extracted folder. The **Remote** item
   appears in the Mac menu bar.
2. In that menu, choose **Check Input Permissions**. Allow Remote Controls under
   **System Settings → Privacy & Security → Accessibility** and, if macOS asks,
   **Input Monitoring**. Quit and reopen the helper if permission status does
   not refresh. The menu should show **Keyboard ready · Trackpad ready**.
3. Try the four controls with Windows App focused. Try **Control + Option +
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
script on the **Windows PC** and select **Remote → Use Windows Bridge** on the
Mac. The bridge sends Ctrl + Shift + F10, F11, and F12 in place of the
Windows-key gesture shortcuts. The script turns those inputs into Windows
Task View and desktop switching. These three bindings are active on the
Windows PC while the bridge script runs.

## Edit and rebuild

Adjust the mappings or swipe sensitivity in RemoteControls.m. Quit the
running helper, then run ./build.sh from this directory (requires Apple's
Command Line Tools) and reopen the rebuilt app. macOS may ask for permissions
again after rebuilding. The trackpad reader uses Apple's private
MultitouchSupport interface, so a future macOS update may require changes.
