# PocketScreen agent guide

PocketScreen is a native SwiftUI client for macOS Screen Sharing on iOS and iPadOS 18 or later. Enable the Mac's built-in Screen Sharing service to connect without installing additional software on the Mac. The app supports English and Simplified Chinese.

- **High Performance** requests up to 60 fps using HEVC over UDP on compatible Macs.
- **Standard** uses the RFB framebuffer over TCP and provides a fallback for locked Macs or impaired media connections.

## Repository map

| Path | Responsibility |
| --- | --- |
| `project.yml` | XcodeGen source of truth for project settings, targets, app Info.plist and the shared scheme. Use the checked-in `PocketScreen.xcodeproj` for ordinary builds. |
| `Config/` | `Signing.xcconfig` supplies the Debug and Release defaults and optionally includes the ignored `Local.xcconfig`. `Local.xcconfig.example` is the signing template. |
| `PocketScreen/App/` | SwiftUI entry point and app model. |
| `PocketScreen/Hosts/`, `PocketScreen/Discovery/`, `PocketScreen/Credentials/` | Saved Mac profiles and host UI, Bonjour discovery, and device-only Keychain storage. |
| `PocketScreen/Session/` | Route selection, RFB preflight, and the `RemoteSessionClient` boundary. `RootshellSessionClient` adapts the vendored package and manages presentation and session recovery. |
| `PocketScreen/Remote/` | Remote desktop UI, UIKit canvas, viewport transforms, touch and keyboard input, and unlock sequencing. |
| `PocketScreen/Resources/` | App metadata, assets, English and Simplified Chinese localization, and bundled license texts. |
| `Vendor/rootshell-vnc/` | Patched local Swift package. `RFBProtocol` defines wire types and parsing, `RFBTransport` handles networking and authentication, `RFBRendering` and `RFBRenderingC` handle decoding and rendering, and `rootshellVNC` provides the package API. |
| `Docs/` | [Architecture](Docs/Architecture.md) and [dual-mode session and input contracts](Docs/DualModeSession.md). |
| `PocketScreenTests/` | Swift Testing unit and local TCP loopback integration tests. |
| `PocketScreenUITests/` | XCTest UI tests using in-process app fixtures. Both test targets belong to the shared `PocketScreen` scheme. |

## Build and test

Use Xcode 27.2 and an installed iOS Simulator runtime. Run commands from the repository root. SwiftPM uses the checked-in `PocketScreen.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`.

For target, scheme, build setting, or generated Info.plist changes, edit `project.yml` and regenerate with XcodeGen 2.45.4. Regenerate when adding or removing files that change the generated project. Review and include the generated changes alongside the changes that required regeneration. Avoid manual edits to generated project files.

```sh
xcodegen generate
```

List available simulators and set `SIMULATOR_ID` to the UUID of an iPhone or iPad simulator from that list.

```sh
xcrun simctl list devices available
SIMULATOR_ID='<simulator UUID>'

xcodebuild -project PocketScreen.xcodeproj -scheme PocketScreen \
  -destination "platform=iOS Simulator,id=${SIMULATOR_ID}" \
  -onlyUsePackageVersionsFromResolvedFile build

xcodebuild -project PocketScreen.xcodeproj -scheme PocketScreen \
  -destination "platform=iOS Simulator,id=${SIMULATOR_ID}" \
  -onlyUsePackageVersionsFromResolvedFile -only-testing:PocketScreenTests test
```

Remove `-only-testing:PocketScreenTests` to include the UI suite. The loopback server and UI fixtures run without a Mac serving Screen Sharing. Run tests on an iPhone simulator and verify layout, input, and presentation changes on an iPad simulator as well.

For a physical device, use the local signing setup below and add your Apple account in Xcode. Enable Developer Mode on the device if prompted. Set `DEVICE_ID` to your device identifier from the destination list.

```sh
xcodebuild -project PocketScreen.xcodeproj -scheme PocketScreen \
  -onlyUsePackageVersionsFromResolvedFile -showdestinations
DEVICE_ID='<device identifier>'

xcodebuild -project PocketScreen.xcodeproj -scheme PocketScreen \
  -destination "platform=iOS,id=${DEVICE_ID}" \
  -onlyUsePackageVersionsFromResolvedFile build
```

To install and run, select the device in Xcode and choose **Run**. Xcode uses automatic signing. For an in-place update, keep the installed app's Team ID, Bundle ID, and application identifier prefix.

## Contribution and security

- Keep app policy in `PocketScreen/` and protocol, transport, and decoder changes in the corresponding vendored modules. Preserve pre-authentication route fallback boundaries, negotiated security policy, and cancellation of stale input when the connection generation changes. See [dual-mode session and input contracts](Docs/DualModeSession.md).
- Update both `en.lproj` and `zh-Hans.lproj` for user-facing copy. Use loopback tests and UI fixtures for repeatable connection coverage. See [contribution guidelines](CONTRIBUTING.md).
- PocketScreen's original code, documentation, and artwork use Apache-2.0. Preserve copyright and attribution notices and retain upstream terms for third-party code. When dependencies change, review `Package.resolved`, third-party notices, and bundled license texts. See [LICENSE](LICENSE), [NOTICE](NOTICE), and [third-party notices](THIRD_PARTY_NOTICES.md).
- The public Bundle ID is `org.pocketscreen.PocketScreen`. For personal signing, copy `Config/Local.xcconfig.example` to the Git-ignored `Config/Local.xcconfig` and set `DEVELOPMENT_TEAM` and `POCKETSCREEN_BUNDLE_IDENTIFIER` there.
- Never commit personal Team IDs, private Bundle IDs, device UDIDs, local absolute paths, or credentials. Keep machine-specific signing and device debugging instructions in the Git-ignored root `AGENTS.local.md`.
- Redact account names, private endpoints, device identifiers, credentials, and identifiable screenshots from shared diagnostics. Report suspected vulnerabilities privately using the process in [SECURITY.md](SECURITY.md).
