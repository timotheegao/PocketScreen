# PocketScreen

[简体中文](README.zh-CN.md)

PocketScreen is a native iPhone and iPad client for macOS Screen Sharing. It connects to the service built into your Mac, so there is no Mac app or agent to install.

- **Two rendering modes.** High Performance requests up to 60 fps over HEVC/UDP on supported Macs. Low Bandwidth Video trades detail in motion for lower bandwidth. Standard uses the RFB framebuffer over TCP and serves as a fallback for lock screens and impaired media connections.
- **Local network and Tailscale.** Discover Macs with Bonjour, enter an address manually, or save both local and Tailscale addresses for a Mac. Automatic mode tries the local route first and can fall back before authentication.
- **Native controls.** Switch between trackpad and direct touch, use an external keyboard, and fit the desktop to an iPhone or iPad window with Match Client on supported Macs. The interface is available in English and Simplified Chinese.
- **Local credentials.** PocketScreen can remember your Mac password in the device's Keychain.

## Requirements

- iPhone or iPad running iOS or iPadOS 18 or later.
- A Mac with Screen Sharing enabled. Apple's High Performance mode requires Apple silicon and macOS Sonoma 14 or later. Actual mode depends on the server's capabilities and network. [Apple's Screen Sharing guide](https://support.apple.com/en-us/guide/mac-help/mh14066/mac)
- To build from source, use a Mac with Xcode 27.2 and an iOS Simulator runtime. XcodeGen 2.45.4 is needed when changing the project spec.

## Connect to a Mac

1. On the Mac, open **System Settings → General → Sharing**, turn off **Remote Management** if enabled, and turn on **Screen Sharing**. Open its details and choose which Mac accounts can connect. [Apple's setup guide](https://support.apple.com/en-us/guide/mac-help/mh11848/mac)
2. On the same Wi-Fi or LAN, allow PocketScreen to access the local network and choose your Mac under **Local Discovery**. You can also add a LAN address manually. Screen Sharing uses TCP port 5900 by default.
3. To connect over Tailscale, join the same tailnet on both devices and enter the Mac's Tailscale IP or MagicDNS name. The tailnet must allow traffic to the Mac. [MagicDNS documentation](https://tailscale.com/docs/features/magicdns)
4. Sign in with an allowed Mac account. At the lock screen, open **Unlock**, wake the screen if needed, and **tap the Mac password field yourself**. Check that it has focus before choosing **Fill Password**, then **Return**.

If the Mac explicitly reports a login screen and you saved its password, you can tap **Verify, Fill & Press Return** after focusing the field. Authenticate on this device to send the saved password and Return. Screen recognition alone never enables this shortcut. For passwords outside printable ASCII, use the keyboard.

## Using the desktop

- Pinch to zoom, then drag with three fingers to pan the view. Two fingers scroll on the Mac. When the onscreen keyboard covers the desktop, the view follows your last visible click and returns when you dismiss the keyboard.
- Under **More Actions**, send or fetch up to 1 MiB of plain text per action. After sending, paste on the Mac with ⌘V. Fetching requires a Mac that supports clipboard requests. Clipboard transfer is disabled during unlock.
- Open **Display & Connection** to choose a bandwidth setting or **Retry Video** after a fallback. After the first picture, a timeout or I/O error can trigger one automatic reconnect to the same address. A clean server close requires manual reconnection.

## Build and test

Open `PocketScreen.xcodeproj`, select the shared **PocketScreen** scheme and an iPhone or iPad simulator, then choose **Run**. The checked-in project and lockfile supply the simulator defaults. SwiftPM fetches the pinned packages on the first build.

Run app unit and loopback integration tests on a simulator from `xcrun simctl list devices available`. Remove the `-only-testing` option to include the UI suite. Run the transport tests separately on macOS.

```sh
xcodebuild -project PocketScreen.xcodeproj -scheme PocketScreen \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -onlyUsePackageVersionsFromResolvedFile -only-testing:PocketScreenTests test

swift test --package-path Vendor/rootshell-vnc --filter PocketScreenMediaRecoveryTests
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
