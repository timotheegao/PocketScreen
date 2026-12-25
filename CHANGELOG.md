# Changelog

Copyright 2026 timotheegao. [Apache-2.0 license](LICENSE) · [PocketScreen repository](https://github.com/timotheegao/PocketScreen)

## 1.4 · Build 20

- Move the remote pointer to the touch location before a click or drag so controls can hit-test the new position when switching fields with the keyboard open.

## 1.4 · Build 19

- Present an edge-to-edge touch desktop with floating controls, local tap feedback and a pointer for indirect input.
- Scroll with one finger, hold to move a window and use three fingers for Spaces, Mission Control or app windows.
- Type with a draggable translucent keyboard, offline Pinyin, Mac modifiers and an optional system input method. Opening a keyboard keeps the desktop size unchanged.
- Look for field focus locally after direct taps. Auto Keyboard can be disabled from the controls.
- Preserve the Build 18 session, media, audio, reconnect, clipboard and unlock paths, including subsequent lock evidence fixes.

## 1.3 · Build 15

- Refresh the entire Standard desktop once after a display resize so that static areas and fine details appear correctly after rotation or a window size change.

## 1.3 · Build 14

- Reconnect securely in Standard after 2.6 seconds without UDP traffic following media setup. Remember silent routes for five minutes and keep the current session in Standard through unlock and display changes.
- Pace Standard updates according to the bitrate setting. Data Saver requests a smaller 1× desktop with Match Window, including when the Mac menu bar is hidden.
- Downsample lock screen images in the background and copy only the affected tiles for sparse refinements on large desktops.

## 1.3 · Build 13

- Reconnect in Standard with fresh encryption keys when the Mac locks or High Performance video stalls. On Tailscale, switch after six seconds without a first picture.
- Cancel pending connections promptly and skip the relay retry delay on local routes.

## 1.3 · Build 12

- Retry once when the first connection stalls before the Mac answers. Give large first screen updates more time while data is arriving.
- Switch to Standard on the existing connection when UDP video stalls or the Mac reports its lock screen.

## 1.3 · Build 11

- Preserve trackpad clicks and long presses during small finger movements. Start pointer travel at the gesture threshold to avoid an initial jump.
- Recognize Chinese Touch ID hints on the Mac lock screen.
- Discard stale cursor positions after a resize and keep the correct display in the disconnect preview.

## 1.3 · Build 10

- Make fine trackpad movements more precise on large desktops. Move the local pointer immediately and filter late position echoes from the Mac.
- Use Data Saver automatically on physical displays above the 4K pixel budget. Display & Connection explains how to request up to 60 fps with Match Window.
- Deliver incoming UDP bursts in smaller batches and prioritize the latest complete single-source video frame.
- Keep the desktop visible while changing display settings or upgrading after unlock. Retry an eligible background disconnect once on return.
- Enlarge the toolbar touch targets and simplify keyboard dismissal in the Mac editor.

## 1.3 · Build 9

- Play or mute Mac system audio in High Performance with either Match Window or Use Mac Display Size. Volume follows the device output and playback pauses if a headset disconnects.
- Automatically choose a video bitrate profile from the selected route and network cost, or select Full or Data Saver.
- Probe local and Tailscale routes before authentication and reconnect from the desktop after a drop.
- Transfer text and a still image using the system Paste control. Manual transfers and audio changes show brief status messages. Automatic foreground clipboard updates stay silent.
- Confirm saved password entry with Face ID, Touch ID, or device passcode when the lock screen can be identified, even when a single user’s display name differs from their login name.
- Use a hardware keyboard immediately on the desktop. Use the shortcut bar with or without the onscreen keyboard. Closing the bar releases locked modifiers.

## 1.2

- Added native iPad window support and Retina Match Client sizing.
- Improved connection diagnostics and setup help, with English and Simplified Chinese interface text.
- Added optional password saving at sign-in and offline dependency notices.
- Introduced the Continuity Glass app icon for the first public source release.

## 1.1

- Added automatic High Performance rendering, Standard fallback, and Match Client sizing.
- Improved session recovery and touch input during mode changes.

## 1.0

- Added direct access to native macOS Screen Sharing from iPhone, using Bonjour, manual LAN addresses, or Tailscale.
- Added trackpad and direct-touch input, keyboard controls, and explicit actions for unlocking a Mac.
