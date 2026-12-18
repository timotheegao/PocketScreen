# Third-party notices

PocketScreen is licensed under Apache-2.0. Copyright 2026 timotheegao. Third-party components retain the terms below. [PocketScreen license](LICENSE) · [Source repository](https://github.com/timotheegao/PocketScreen)

PocketScreen redistributes the local copy of rootshell-vnc and uses the SwiftPM packages below at the revisions in [Package.resolved](PocketScreen.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved). The linked notice files are included in the built app and can be read offline.

| Component | Version | License and attribution |
| --- | --- | --- |
| [rootshell-vnc](https://github.com/kitknox/rootshell-vnc/tree/93d900fdebafef20239df732f0a72cb071b29796) | 0.1.52 plus local changes | [MIT, Rootshell LLC and Kit Knox](PocketScreen/Resources/Licenses/rootshell-vnc.txt) |
| [BigInt](https://github.com/attaswift/BigInt/tree/e07e00fa1fd435143a2dcf8b7eec9a7710b2fdfe) | 5.7.0 | [MIT, Károly Lőrentey](PocketScreen/Resources/Licenses/BigInt.txt) |
| [SwiftNIO](https://github.com/apple/swift-nio/tree/e932d3c4d8f77433c8f7093b5ebcbf91463948a0) | 2.95.0 | [Apache-2.0 and upstream NOTICE, with MIT and BSD-3-Clause notices for nested components](PocketScreen/Resources/Licenses/swift-nio.txt) |
| [SwiftNIO SSL](https://github.com/apple/swift-nio-ssl/tree/173cc69a058623525a58ae6710e2f5727c663793) | 2.36.0 | [Apache-2.0 and upstream NOTICE, with BoringSSL license and acknowledgments](PocketScreen/Resources/Licenses/swift-nio-ssl.txt) |
| [SwiftNIO Transport Services](https://github.com/apple/swift-nio-transport-services/tree/60c3e187154421171721c1a38e800b390680fb5d) | 1.26.0 | [Apache-2.0](PocketScreen/Resources/Licenses/swift-nio-transport-services.txt) |
| [Swift Atomics](https://github.com/apple/swift-atomics/tree/0442cb5a3f98ab802acb777929fdb446bda11a34) | 1.3.1 | [Apache-2.0 with Swift runtime library exception](PocketScreen/Resources/Licenses/swift-atomics.txt) |
| [Swift Collections](https://github.com/apple/swift-collections/tree/1fafba0208bc3daf47ecd707fc41d2f40c4337e7) | 1.7.7 | [Apache-2.0 with Swift runtime library exception](PocketScreen/Resources/Licenses/swift-collections.txt) |
| [Swift System](https://github.com/apple/swift-system/tree/640e5755b5826f4437eaeedd366fd776737db62c) | 1.9.0 | [Apache-2.0 with Swift runtime library exception](PocketScreen/Resources/Licenses/swift-system.txt), resolved by SwiftPM |

SwiftNIO's notices cover llhttp and uSHET's `cpp_magic.h` under MIT and FreeBSD's SHA-1 implementation under BSD-3-Clause. The app links SwiftNIO's core and TLS products. SwiftNIO's HTTP and WebSocket products are outside the app target's dependency graph, and their notices are retained here for completeness.

SwiftNIO SSL vendors [BoringSSL at revision `817ab07e`](https://github.com/google/boringssl/blob/817ab07ebb53da35afea409ab9328f578492832d/LICENSE). This product includes software developed by the OpenSSL Project for use in the OpenSSL Toolkit and cryptographic software written by Eric Young.

## Vendored rootshell-vnc

The [vendor directory](Vendor/rootshell-vnc) preserves the upstream license. PocketScreen carries the runtime sources and localization resources, with local changes to the package manifest, display sizing, frame presentation, input retirement, diagnostics, and session handoff. It omits the upstream example app, tests, and diagnostic tools.

PocketScreen 1.3 includes the following MIT-licensed changes to the vendored sources.

- `VNCConfiguration.swift` also permits playback on a single physical display in adaptive mode. Standard and combined physical displays remain excluded.
- `AppleRemoteAudioPlayer.swift` describes mode 8 as 48 kHz stereo AAC-ELD without SBR, gates playback on its audio queue, reports playback phase and renderer diagnostics, and flushes and deactivates on mute or stop. `AppleRemoteAudioRTP.swift` documents the negotiated profile.
- `VNCSession.swift` forwards playback permission and state, exposes tagged Apple clipboard replies, and fences callbacks and late transport setup.
- `TransportSession.swift` closes a canceled transport that finishes connecting before handshake or authentication.
- `PosixUDPChannel.swift` probes receive buffer sizes, publishes ordered batches during sustained reads, and defers descriptor closure until the read source cancels.
- `AppleMediaBandwidthProfile.swift`, `VNCConfiguration.swift` and `TransportSession.swift` support an optional pixel budget for the Full profile. The transport fixes the profile and tile count at the offer. `VNCSession.swift` reports the effective profile and uses it for frame geometry and recovery.
- `FramebufferRenderer.swift`, `StandardFramebufferPipeline.swift` and `VNCSession.swift` forward Apple cursor positions separately from cursor shapes. The renderer and session discard positions that precede a framebuffer resize, including within a single update. `VNCSession.swift` exposes bounded input draining and keeps only the latest unconsumed single-source frame.
- `TCPConnection.swift` cancels pending dials. `VNCSession.swift` and `TransportSession.swift` establish a new Standard connection and negotiate fresh encryption on media fallback.
- Build 14 changes `TransportSession.swift`, `TransportSessionInfo.swift`, `StandardFramebufferPipeline.swift` and `VNCConfiguration.swift` to pace Standard updates, preserve layout ordering, adjust Tight JPEG hints, and bound and report decoder credit.
- `RemoteDisplaySize.swift` adds a pixel-limited 1× target. `VNCSession.swift` exposes silent UDP startup timing and visual lock evidence, and rechecks transport ownership during startup recovery. `AppleLoginScreenDetector.swift` bounds Vision input resolution.
- `AppleAdaptiveDCTDecoder.swift`, `FramebufferRenderer.swift` and `FramebufferSurfacePool.swift` track bounded dirty regions for progressive tile updates. The surface pool also pins CPU fallback pixels for background readers.
- Build 15 changes `TransportSession.swift` to request one full reference frame after renewing the Standard subscription for a resized virtual or physical display.
- Builds 16 and 17 update `AppleMediaNetworkProfile.swift`, `PosixUDPChannel.swift`, `TransportSession.swift`, `TransportSessionInfo.swift`, `VNCConfiguration.swift` and `VNCSession.swift` for dual-stack Tailscale forwarding, authenticated per-stream feedback, replay protection, audio reports and startup diagnostics. `MediaUDPDiagnostics.swift` implements redacted socket snapshots.
- Build 17 extends `RemoteDisplaySize.swift` with constrained video sizing. `MessageWriter.swift`, `TransportSession.swift`, `StandardCadence.swift`, `StandardFramebufferPipeline.swift` and `VNCSession.swift` implement Apple Standard scaling, generation-aware presentation and adaptive subscription intervals.
- Build 18 updates `AppleMessages.swift`, `TransportSession.swift` and `VNCSession.swift` to distinguish physical and transport geometry, reselect displays, confirm Standard scaling and hold the previous surface until a resized DCT base is complete. `AppleAdaptiveDCTDecoder.swift` and `FramebufferRenderer.swift` rebuild active tile grids on resize while retaining connection-wide tables. `AppleLoginScreenDetector.swift` and `VNCSession.swift` report completed scans of nonblank Standard frames and confirmed virtual displays. `PosixUDPChannel.swift` retains authenticated feedback routes across idle periods, retries failed sends and applies matching socket options to both families.
