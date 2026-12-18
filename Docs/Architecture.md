# Architecture

PocketScreen is a SwiftUI application with a UIKit canvas for remote rendering and input. The vendored RFB package runs transport negotiation, decoding, and rendering. The app owns connection settings and the session lifecycle.

## Discovery and routes

`BonjourDiscoveryService` browses `_rfb._tcp` and resolves the service at connection time. `MacProfileStore` saves the discovery identity, manual LAN and Tailscale endpoints, username, and viewing preferences under stable profile UUIDs. `NetworkPathSource` supplies a network snapshot to `RoutePlanner`. A path revision distinguishes handoffs with the same network cost. The first local probe gets a 450 ms head start, or 350 ms for a manually entered LAN address on cellular. `RouteOrchestrator` cancels the other route before it reads a password and hands off the winner. Protocol errors end route selection.

`RFBPreflightClient` checks the server banner and offered security types before the app submits credentials. `RootshellSessionClient` uses the selected security policy in the authenticated session. The security type and the negotiated content encryption are separate values.

After sending the media configuration, the app waits up to 3.5 seconds on Tailscale and 2.6 seconds on other routes for an authenticated SRTP or SRTCP packet. If TCP remains connected and no packet authenticates, the app closes the media connection and authenticates again on the selected endpoint with Standard ClientInit (0x81). Standard negotiates its own stream key. A probe can enter the five-minute, in-memory cache only when both negotiated streams bound and sent successfully and neither received media. Authentication errors, local errors, cancellations, lock evidence, app inactivity and path changes disqualify the attempt. After fallback, a visible menu bar or explicit desktop confirmation on the encrypted Standard connection resolves the pending lock state. A cache hit starts directly with 0x81 for this endpoint and path. The active session keeps the result across unlock and settings changes. A path change or Retry High Performance allows a new probe.

`RemoteSessionRun` keeps the desktop page and its temporary credential while an eligible connection is retried. Returning from the background reuses a live connection or allows one automatic retry for an eligible loss. The disconnect card waits for the retry result. A successful replacement clears the obscured disconnect picture after its first complete frame. The profile store merges settings and connection history into the latest matching profile.

## Media and clipboard

`MediaPolicy` chooses the bandwidth profile from the selected route and network cost. For Automatic on a physical Mac display, the app also supplies a 3840 × 2160 pixel budget. The transport checks the known display size before the first media offer, pins the profile for that connection and reports the result to the app. A manual selection bypasses the pixel budget.

On Tailscale the primary UDP socket binds a wildcard address in the peer’s family. A loopback-only companion in the other family shares its port and bounded receive queue. IPv6 sockets use IPV6_V6ONLY. Companion failure leaves the primary usable. NAT keepalives always target the negotiated peer. Fresh, authenticated packets can move protected feedback for their own stream to the exact loopback source via the receiving descriptor for three seconds. A 128-packet replay window accepts previously unseen reordered packets without moving the route. The first valid audio RTP packet starts protected RR+SDES immediately and then every second, even when muted.

The transport freezes cumulative, source-classified counters independently of rate sampling, then atomically writes one generation-ordered record to `Library/Caches/last-media-udp.json`. The record contains relative times, path category, anonymous generation, sizes, socket outcomes, packet counts and a closed set of terminal reasons. It excludes endpoint addresses, identities, keys and payloads.

For constrained HEVC Match Window, the existing Retina target is scaled down to at most 2,000,000 pixels on phones or 3,700,000 pixels on tablets. Both dimensions round down to multiples of 16. The desktop keeps 2× when the resulting workspace fits at least 1024 by 600 points, falling back to 1× otherwise. Command 29 still waits for the initial source count and stabilization delay. Physical capture and Full retain their original targets.

`PosixUDPChannel` requests up to 8 MiB of receive buffer and falls back to smaller sizes when the kernel refuses a request. The read queue delivers batches of up to 64 datagrams in order. A single-source stream replaces an unconsumed decoded picture with the latest complete picture. Compound streams still synchronize the tiles.

`RemoteAudioController` grants local playback only after a current High Performance frame, while the page is active and the Mac is unlocked. Both Match Window and a single physical display use the same playback gate. The package owns the iOS audio session and renders 48 kHz stereo AAC-ELD with 480 frames per RTP payload. Muting flushes the renderer. Resuming anchors a fresh timeline to the next accepted packet. Video presentation runs independently of the audio clock.

`RemoteClipboard` manages foreground eligibility and matches Apple request IDs before sending a paste chord. The system paste control delivers local items through item providers. Incoming items are written to the local-only pasteboard. Manual transfers publish short, content-free confirmations or errors. Automatic updates are silent.

## Presentation and input

`RootshellSessionClient` manages the Standard framebuffer and High Performance video paths. `RemoteCanvasView` hosts the selected rendering layer, coordinates normalized viewport and pointer handling, and preserves the last complete frame during a controlled transport replacement.

Standard decodes 1011 updates in order with bounded transport credit. Data Saver starts at 60 ms and requests a 1× virtual display with Match Window. Sustained motion and timely presentation over 1.2-second windows earn 33 ms and then 20 ms. Credit pressure, stale frames or idle input restore 60 ms. Only the subscription changes, leaving the reference and progressive refinements intact. Full requests 20 ms and 2×. DisplayInfo2 can allow a resize before the physical reference picture arrives. Login Window and pending lock prompts block this request. Resizing grants no permission to enter a password or upgrade the transport.

On an encrypted Apple 3.889 Standard connection, a single physical display at the origin above 2.5 million pixels can use Type 8 at 0.5× in Data Saver. This includes a physical lock screen. Full restores 1×. Type 3, Type 9 and cursor position 1100 use transport pixels. The input boundary rounds the local coordinate divided by scale, clamped to desktop bounds, including password targets. Scroll deltas keep their original units. Scaling releases buttons, pauses input and waits for matching DesktopSize and a complete reference. A failed change restores native size or retires the transport with scaling disabled.

The canvas updates the local cursor layer on each input sample. An iOS 18 `UIUpdateLink` sends the final pointer position and accumulated scroll delta before the Core Animation transaction commits. Button and phase transitions flush pending motion first. A generation change discards it. Apple cursor position updates are independent of shape updates. The canvas stores 192 transmitted positions and uses measured echo delays plus jitter allowance to choose a 350–1000 ms window. It ignores matching echoes and waits for 100 ms of local inactivity before reconciling an unfamiliar position.

`RemoteKeyboard` owns keys across hardware presses, modifier locks, and timed shortcuts. A non-text responder serves hardware input and a separate text field hosts the software keyboard and IME.

`LockEvidence` keeps an episode across a transport replacement. `UnlockSequencer` checks the recognized field after waking and clicking before it sends a locally authorized saved password. Manual wake, password entry, and Return remain separate actions. A disconnect, an app-initiated focus change, or scene deactivation cancels pending input. Passwords saved by user choice are looked up in Keychain by profile UUID and username under an app-specific service. See [Dual-mode sessions and input](DualModeSession.md) for presentation and recovery details.

## Test fixtures

The in-process session fixtures exercise the host list, errors, view state, and input without a remote Mac. Loopback tests cover TCP connection replacement, pointer delivery and ordered UDP bursts. A bidirectional relay adds 200 ms of propagation in each direction and limits each direction to 4 Mbps. The fixture uses 2048-bit RSA Type 33 authentication and chained Apple ComCryption records for startup, Standard framebuffer updates and input. `VideoLatencyTests` encodes numbered HEVC frames with VideoToolbox and checks the decoded pixels, latency and display layer submissions after RTP reassembly. Display submission time excludes physical scanout. The simulator suite also encodes a tone with AudioToolbox, drives the AVFoundation sample buffer renderer across two playback intervals, and checks Vision against a synthetic 5K image.
