# PocketScreen

[简体中文](README.zh-CN.md)

PocketScreen is a native iPhone and iPad client for macOS Screen Sharing. It connects to the service built into your Mac, so there is no Mac app or agent to install.

- **Two rendering modes.** High Performance requests up to 60 fps over HEVC/UDP on supported Macs. Standard uses the RFB framebuffer over TCP and is available as a fallback for lock screens and impaired media connections. If no UDP packets arrive for 2.6 seconds after media setup, PocketScreen reconnects in Standard. It remembers that route for five minutes. Choose Retry High Performance to probe again.
- **Local network and Tailscale.** Discover Macs with Bonjour, enter an address manually, or save both local and Tailscale addresses for a Mac. Automatic mode gives the local route a short head start before probing Tailscale. Sign-in starts only after route selection. A fallback to Standard signs in again on that route.
- **Native controls.** Switch between trackpad and direct touch, use keyboard shortcuts, and fit a remote desktop to an iPad window with Match Client when the Mac supports it. The interface is available in English and Simplified Chinese.
- **Mac audio and bitrate.** Use the floating controls to play Mac audio in High Performance with either Match Window or Use Mac Display Size. Standard mode has no audio. Automatic bitrate uses Data Saver on Tailscale, cellular, metered connections, and networks with Low Data Mode enabled. High Performance also uses Data Saver for physical displays above 3840 × 2160 pixels in total. Choose Full or Data Saver in Display & Connection.
- **5K displays.** macOS may limit a physical 5K desktop to 30 fps. On supported Macs, Match Window requests up to 60 fps with 2× Retina in Full. Data Saver limits the video to 2 MP on iPhone and 3.7 MP on iPad. Standard with Data Saver requests 1× to reduce TCP traffic. The previous picture stays visible during the switch.
- **Clipboard and keyboard.** Use the system Paste control to send text or one still image, or get the Mac clipboard manually. Automatic receiving is optional and works while viewing an active Mac desktop. A hardware keyboard works directly on the desktop, and the onscreen keyboard offers five shortcut groups.
- **Local credentials.** PocketScreen can remember your Mac password in the device's Keychain. On a supported encrypted connection, use Face ID, Touch ID, or your device passcode before sending a saved password to a recognized Mac lock screen.

## Requirements

- iPhone or iPad running iOS or iPadOS 18 or later.
- A Mac with Screen Sharing enabled. Apple's High Performance mode requires Apple silicon and macOS Sonoma 14 or later. Actual mode depends on the server's capabilities and network. [Apple's Screen Sharing guide](https://support.apple.com/en-us/guide/mac-help/mh14066/mac)
- To build from source, use a Mac with Xcode 27.2 and an iOS Simulator runtime. XcodeGen 2.45.4 is needed when changing the project spec.

## Connect to a Mac

1. On the Mac, open **System Settings → General → Sharing**, turn off **Remote Management** if enabled, and turn on **Screen Sharing**. Open its details and choose which Mac accounts can connect. [Apple's setup guide](https://support.apple.com/en-us/guide/mac-help/mh11848/mac)
2. On the same Wi-Fi or LAN, allow PocketScreen to access the local network and choose your Mac under **Local Discovery**. You can also add a LAN address manually. Screen Sharing uses TCP port 5900 by default.
3. To connect over Tailscale, join the same tailnet on both devices and enter the Mac's Tailscale IP or MagicDNS name. The tailnet must allow traffic to the Mac. [MagicDNS documentation](https://tailscale.com/docs/features/magicdns)
4. Sign in with an allowed Mac account. Use **Unlock** for separate wake, password fill, and Return controls when the lock screen needs manual input. If the connection drops, use **Reconnect** on the desktop page.

## Touch desktop

Tap the small handle on the right edge, or tap the desktop with three fingers, to open the floating controls. Tap the Mac name for display settings. Choose **More Actions → Touch Gestures** for the in-app guide.

| Gesture | Action |
| --- | --- |
| Tap, double-tap, two-finger tap | Click, double-click, secondary click |
| Slide one finger, tap during momentum | Scroll, stop scrolling |
| Hold briefly then drag, or tap then drag | Move a window or select text |
| Pinch, then slide two fingers | Zoom, pan the magnified desktop |
| Swipe left or right with three fingers | Next or previous Space |
| Swipe up or down with three fingers | Mission Control or application windows |

Three-finger swipes send Control with an arrow key. The corresponding Mission Control keyboard shortcuts must be enabled on the Mac. Use the control panel if iPadOS reserves a gesture. Direct touch hides the local pointer until a mouse or trackpad enters the canvas. A server that embeds a pointer into the video controls its visibility. If a physical display has a different shape, pinch out to enlarge or pinch in to see the entire display. **Fit to Screen** resets the view.

The floating keyboard leaves the desktop at its negotiated size. When it opens automatically, it moves clear of the tapped field if space permits and keeps the position you chose for the next manual opening. Drag its handle to move it and double-tap the handle to reset. Tap **中** for local Pinyin or the keyboard icon for the system input method. The offline dictionary covers common characters and phrases. Use the system input method for personal vocabulary or longer compositions. A hardware keyboard works without opening either keyboard.

**Auto Keyboard** inspects a small area around a direct tap on the device for a focus outline or blinking caret. It can miss custom fields or react to similar graphics. Use **Keyboard** manually, or turn off **Auto Keyboard** in the panel. The new desktop defaults to direct touch, including on existing profiles. Choose Trackpad in the Mac editor to make it the default again.

## Build and test

Open `PocketScreen.xcodeproj`, select the shared **PocketScreen** scheme and an iPhone or iPad simulator, then choose **Run**. The checked-in project and lockfile supply the simulator defaults. SwiftPM fetches the pinned packages on the first build.

Run all unit and loopback integration tests on a simulator from `xcrun simctl list devices available`. Remove the `-only-testing` option to include the UI suite.

```sh
xcodebuild -project PocketScreen.xcodeproj -scheme PocketScreen \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -onlyUsePackageVersionsFromResolvedFile -only-testing:PocketScreenTests test
```

### Sign for your own iPhone or iPad

1. Copy `Config/Local.xcconfig.example` to `Config/Local.xcconfig`. Git ignores the local file.
2. Set `DEVELOPMENT_TEAM` to your Apple Developer Team ID and `POCKETSCREEN_BUNDLE_IDENTIFIER` to your app's bundle ID, for example `com.example.PocketScreen`.
3. Add your Apple account in Xcode, enable Developer Mode on your iPhone or iPad if prompted, select the device, and choose **Run**. Xcode uses automatic signing.

For an in-place update, use the same team, bundle ID and application identifier prefix as the installed app. Install over the existing copy to retain the app container and access to remembered passwords. [Apple's App ID prefix documentation](https://developer.apple.com/library/archive/technotes/tn2311/_index.html)

## Architecture

| Location | Role |
| --- | --- |
| `PocketScreen/Hosts`, `Discovery`, `Credentials` | Saved Macs, Bonjour discovery, and Keychain storage |
| `PocketScreen/Session`, `Remote` | Route selection, RFB preflight, session recovery, rendering, and input |
| `PocketScreen/Resources` | App metadata, assets, translations, and offline license notices |
| `Vendor/rootshell-vnc` | Patched Swift/C RFB client, Apple Screen Sharing transport, and renderers |
| `PocketScreenTests`, `PocketScreenUITests` | Unit, loopback integration, and fixture-driven UI tests |
| `Config`, `project.yml` | Xcode signing settings and the XcodeGen project spec |

See [Architecture](Docs/Architecture.md) and the [dual-mode session notes](Docs/DualModeSession.md) for implementation details.

## Privacy and security

PocketScreen connects to your Mac using the selected network route and runs no relay server. Tailscale manages its own transport and may relay encrypted traffic when its peers cannot reach each other directly. [Tailscale relay documentation](https://tailscale.com/docs/reference/derp-servers)

Saved host metadata stays in the app's local container. If you choose **Remember Password**, the password is stored in the device-only Keychain and is available while the device is unlocked. Screen Sharing negotiates transport protection with the Mac. Use a trusted LAN or tailnet and keep port 5900 off the public internet.

## Credits and license

PocketScreen uses a modified copy of [rootshell-vnc v0.1.52](https://github.com/kitknox/rootshell-vnc/tree/93d900fdebafef20239df732f0a72cb071b29796) by Rootshell LLC and Kit Knox. See [Third-Party Notices](THIRD_PARTY_NOTICES.md) for the dependency versions and terms. The same notices are available offline under **Connection Help → About PocketScreen → Open Source Licenses**.

PocketScreen's code, documentation, and original artwork are licensed under Apache-2.0. Copyright 2026 timotheegao. Third-party components retain their upstream terms. [License](LICENSE) · [Notice](NOTICE) · [Source repository](https://github.com/timotheegao/PocketScreen)
