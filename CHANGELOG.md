# Changelog

Copyright 2026 timotheegao. [Apache-2.0 license](LICENSE) · [PocketScreen repository](https://github.com/timotheegao/PocketScreen)

## 1.3 (build 8, release candidate)

- Reduced the minimum portrait workspace width on iPhone to 720 points. Added three-finger panning, finer trackpad movement, keyboard-aware zoom, and external keyboard input with the onscreen keyboard closed.
- Added Low Bandwidth Video, manual video retry after Standard fallback, and one automatic retry for eligible network interruptions after the first picture.
- Backported selected RTP recovery fixes and tests. Display & Connection now includes packet gaps and frames dropped during recovery.
- Added manual plain-text clipboard transfers and an optional, locally authenticated unlock action. The shortcut requires a saved password and a Mac-reported login screen. Focus the password field before using it.

Physical-device validation with a Mac is pending.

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
