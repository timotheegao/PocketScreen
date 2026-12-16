# Architecture

PocketScreen is a SwiftUI application with a UIKit canvas for remote rendering and input. The vendored RFB package runs transport negotiation, decoding, and rendering. The app owns connection settings and the session lifecycle.

## Discovery and routes

`BonjourDiscoveryService` browses `_rfb._tcp` and resolves the service at connection time. `MacProfileStore` saves the discovery identity, manual LAN and Tailscale endpoints, username, and viewing preferences under stable profile UUIDs. `NetworkPathSource` supplies a network snapshot to `RoutePlanner`. The first local probe gets a 450 ms head start, or 350 ms for a manually entered LAN address on cellular. `RouteOrchestrator` cancels the other route before it reads a password and hands off the winner. Protocol errors end route selection.

`RFBPreflightClient` checks the server banner and offered security types before the app submits credentials. `RootshellSessionClient` uses the selected security policy in the authenticated session. The security type and the negotiated content encryption are separate values.

`RemoteSessionRun` keeps the desktop page and its temporary credential while an eligible connection is retried. A successful replacement clears the obscured disconnect picture after its first complete frame. The profile store merges settings and connection history into the latest matching profile.

## Media and clipboard

`MediaPolicy` chooses the bandwidth profile from the selected route and network cost. `RemoteAudioController` grants local playback only after a current High Performance frame, while the page is active and the Mac is unlocked. Both Match Window and a single physical display use the same playback gate. The package owns the iOS audio session and renders 48 kHz stereo AAC-ELD with 480 frames per RTP payload. Muting flushes the renderer. Resuming anchors a fresh timeline to the next accepted packet.

`RemoteClipboard` manages foreground eligibility and matches Apple request IDs before sending a paste chord. The system paste control delivers local items through item providers. Incoming items are written to the local-only pasteboard. Manual transfers publish short, content-free confirmations or errors. Automatic updates are silent.

## Presentation and input

`RootshellSessionClient` manages the Standard framebuffer and High Performance video paths. `RemoteCanvasView` hosts the selected rendering layer, coordinates normalized viewport and pointer handling, and preserves the last complete frame during a controlled transport replacement.

`RemoteKeyboard` owns keys across hardware presses, modifier locks, and timed shortcuts. A non-text responder serves hardware input and a separate text field hosts the software keyboard and IME.

`LockEvidence` keeps an episode across a transport replacement. `UnlockSequencer` checks the recognized field after waking and clicking before it sends a locally authorized saved password. Manual wake, password entry, and Return remain separate actions. A disconnect, an app-initiated focus change, or scene deactivation cancels pending input. Passwords saved by user choice are looked up in Keychain by profile UUID and username under an app-specific service. See [Dual-mode sessions and input](DualModeSession.md) for presentation and recovery details.

## Test fixtures

The in-process session fixtures exercise the host list, errors, view state, and input without a remote Mac. The loopback RFB server exercises real local TCP connections, including fragmented banners, authentication outcomes, and framebuffer updates. The simulator suite also encodes a tone with AudioToolbox, drives the AVFoundation sample buffer renderer across two playback intervals, and checks Vision against a synthetic 5K image. It requires no host Mac with Screen Sharing enabled.
