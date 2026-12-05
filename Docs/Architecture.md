# Architecture

PocketScreen is a SwiftUI application with a UIKit canvas for remote rendering and input. The vendored RFB package runs transport negotiation, decoding, and rendering. The app owns connection settings and the session lifecycle.

## Discovery and routes

`BonjourDiscoveryService` browses `_rfb._tcp` and resolves the service at connection time. `MacProfileStore` saves the discovery identity, manual LAN and Tailscale endpoints, username, and viewing preferences under stable profile UUIDs. Route planning can try a second endpoint after a pre-authentication network failure. Authentication and protocol failures end the attempt.

`RFBPreflightClient` checks the server banner and offered security types before the app submits credentials. `RootshellSessionClient` uses the selected security policy in the authenticated session. The security type and the negotiated content encryption are separate values.

## Presentation and input

`RootshellSessionClient` manages the Standard framebuffer and High Performance video paths. `RemoteCanvasView` hosts the selected rendering layer, coordinates normalized viewport and pointer handling, and preserves the last complete frame during a controlled transport replacement.

`UnlockSequencer` keeps wake, password entry, and Return as separate actions. A disconnect, an app-initiated focus change, or scene deactivation cancels pending input. Passwords saved by user choice are looked up in Keychain by profile UUID and username under an app-specific service. See [Dual-mode sessions and input](DualModeSession.md) for presentation and recovery details.

## Test fixtures

The in-process session fixtures exercise the host list, errors, view state, and input without a remote Mac. The loopback RFB server exercises real local TCP connections, including fragmented banners, authentication outcomes, and framebuffer updates. The simulator suite requires no host Mac with Screen Sharing enabled.
