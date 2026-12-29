# Remote Controls for Mac

A small menu-bar app for Microsoft's Windows App on macOS. The source and build
script are included. It uses the Windows App bundle ID found on this Mac.

| Input | While Windows App is active |
| --- | --- |
| Four-finger swipe up | Open Windows Task View |
| Four-finger swipe left (off by default) | Show the Windows desktop to the left |
| Four-finger swipe right (off by default) | Show the Windows desktop to the right |
| Command + A | Select all in Windows with Ctrl + A |
| Command + C / V / X | Copy, paste, or cut with Ctrl + C / V / X |
| Command + Z | Undo with Ctrl + Z |
| Command + Shift + Z | Redo with Ctrl + Y |
| Command + S | Save with Ctrl + S |
| Command + F | Find with Ctrl + F |
| Command + Tab | Switch Windows apps with Alt + Tab |
| Command + Shift + Tab | Switch Windows apps in reverse with Alt + Shift + Tab |
| Control + Option + Escape | Exit macOS full screen for the remote window |

Under **Settings → Keyboard Shortcuts**, uncheck any shortcut to leave it
to macOS and Windows App. All nine switches start enabled and persist across
restarts. Switch Apps covers both forward and reverse switching. Hold Command
and tap Tab repeatedly, then release Command to select the app. The full-screen
escape shortcut stays available while remapping is enabled.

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
Remote Controls sends these shortcuts directly to Windows App.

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
