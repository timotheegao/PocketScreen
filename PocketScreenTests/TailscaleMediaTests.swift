import CommonCrypto
import CryptoKit
import Darwin
import Foundation
import Network
import RFBProtocol
@testable import RFBTransport
import Synchronization
import Testing
@testable import PocketScreen

/// The Mac binds its concrete interface. The viewer shares both ports on
/// wildcard sockets. The forwarder binds loopback on an unrelated source port.
@Suite(.serialized)
@MainActor
struct TailscaleMediaTests {
    private static let ports: [UInt16] = [5900, 5901]
    private static let keepalive = Data([0x80, 201, 0, 1, 0, 0, 0, 0])

    @Test func tailnetAddressBoundaries() throws {
        for (octet, expected) in [(63, false), (64, true), (127, true), (128, false)] {
            let host = try #require(IPv4Address(Data([100, UInt8(octet), 0, 1])))
            #expect(AppleMediaNetworkProfile.isTailscaleHost(host.debugDescription) == expected)
        }
        for (octet, expected) in [(0xdf, false), (0xe0, true), (0xe1, false)] {
            let ip = Data([0xfd, 0x7a, 0x11, 0x5c, 0xa1, UInt8(octet)]) + Data(repeating: 1, count: 10)
            let host = try #require(IPv6Address(ip))
            #expect(AppleMediaNetworkProfile.isTailscaleHost("[\(host.debugDescription)]") == expected)
        }
        #expect(AppleMediaNetworkProfile.isTailscaleHost("Studio.TS.NET."))
        #expect(!AppleMediaNetworkProfile.isTailscaleHost("studio.ts.net.invalid"))
    }

    @Test func ipv6ForwardingAndClosingAParkedReader() async throws {
        let ip = Data([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) + Data(repeating: 1, count: 10)
        let host = try #require(IPv6Address(ip))
        let channel = PosixUDPChannel(
            localPort: 0, remoteHost: host.debugDescription, remotePort: 5901,
            remoteAddressFamily: .ipv6, allowLoopbackForwarding: true, enableReusePort: true)
        try await channel.start()
        defer { Task { await channel.close() } }
        let fd = socket(AF_INET6, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw Fault.system(errno) }
        defer { Darwin.close(fd) }
        var target = sockaddr_in6()
        target.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        target.sin6_family = sa_family_t(AF_INET6)
        target.sin6_addr = in6addr_loopback
        target.sin6_port = try #require(await channel.localPort).bigEndian
        let sent = withUnsafePointer(to: &target) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.sendto(fd, [UInt8(42)], 1, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        try #require(sent == 1)
        try await wait { channel.ingressCounts.loopback == 1 }
        #expect(try await channel.receive() == Data([42]))
        let waiting = Task { try await channel.receiveDatagramBatch() }
        try await wait { channel.receiveWaiterCountForTesting == 1 }
        await channel.close()
        await #expect(throws: VNCProtocolError.self) { try await waiting.value }
        #expect(channel.receiveWaiterCountForTesting == 0)
    }

    @Test func lateForwardedSRTPKeepsHighPerformanceAndReturnsProtectedFeedbackToPeer() async throws {
        let fixture = try MediaFixture([.apple(), .apple(.symmetricMedia)])
        for (port, peer) in fixture.peers { try peer.openReturnPath(host: fixture.host, port: port) }
        let client = RootshellSessionClient()
        defer { client.disconnect() }
        try await PosixUDPChannel.$mediaPeerForTesting.withValue(fixture.host) {
            try await client.connect(to: fixture.profile) { "fixture" }
        }
        try await wait { fixture.server.didReceiveMediaAnswer }
        let start = try #require(await client.diagnosticSnapshot()?.statistics?.transport.udpProbeStarted)
        // Model a first packet that misses the old 2.6 s deadline.
        try await Task.sleep(until: start + .milliseconds(2850), clock: .continuous)
        for port in Self.ports {
            let peer = try #require(fixture.peers[port])
            #expect(peer.drain().first == Self.keepalive)
            let wire = try fixture.protectedRTP(port, sequence: 1)
            try fixture.forwarder.send(wire, to: port)
        }
        try await Task.sleep(until: start + .milliseconds(4100), clock: .continuous)
        let stats = try #require(await client.diagnosticSnapshot()?.statistics?.transport)
        #expect(stats.receivedMediaDatagram && stats.isHighPerformanceMode)
        #expect(stats.videoSourceCount == 1 && stats.audioPacketsReceived == 1)
        #expect(stats.mediaUDP.loopbackPackets == 2 && stats.mediaUDP.srtpAccepted == 2)
        #expect(client.state == .connected && fixture.server.clientInits == [0xc1])
        for port in Self.ports {
            let peer = try #require(fixture.peers[port])
            let key = try #require(fixture.server.frameTraffic.mediaKeys[port]?.outbound)
            let feedback = try AppleSRTCPContext(mediaKey: key)
            #expect(peer.drain().contains { (try? feedback.unprotect($0)) != nil })
        }
        #expect(fixture.forwarder.drain().isEmpty)
        client.disconnect()
        try await wait { fixture.server.closedCount == 2 && !MediaFixture.hasWildcardReceiver }
    }

    @Test func forgedLoopbackMediaCannotPreventStandardRedial() async throws {
        let fixture = try MediaFixture([.apple(), .apple(.symmetricMedia), .apple(.tiled)])
        for (port, peer) in fixture.peers { try peer.openReturnPath(host: fixture.host, port: port) }
        let client = RootshellSessionClient()
        defer { client.disconnect() }
        try await PosixUDPChannel.$mediaPeerForTesting.withValue(fixture.host) {
            try await client.connect(to: fixture.profile) { "fixture" }
        }
        try await wait { fixture.server.didReceiveMediaAnswer }
        let start = try #require(await client.diagnosticSnapshot()?.statistics?.transport.udpProbeStarted)
        let wrongPort = try TestSocket(host: fixture.host)
        for port in Self.ports {
            let valid = try fixture.protectedRTP(port, sequence: 1)
            // A valid tag cannot bypass the direct source-port filter.
            try wrongPort.send(valid, to: port)
            for var wire in [valid, try fixture.protectedReport(port)] {
                wire[wire.count - 1] ^= 1
                try fixture.forwarder.send(wire, to: port)
            }
            try fixture.forwarder.send(Data([0, 1, 2, 3, 4]), to: port)
        }
        try await Task.sleep(for: .milliseconds(2100))
        let stats = try #require(await client.diagnosticSnapshot()?.statistics?.transport)
        #expect(!stats.receivedMediaDatagram && stats.videoSourceCount == 0 && stats.audioPacketsReceived == 0)
        #expect(stats.mediaUDP.peerPackets == 0 && stats.mediaUDP.loopbackPackets == 6)
        #expect(stats.mediaUDP.srtpRejected == 2 && stats.mediaUDP.srtcpRejected == 2)
        #expect(stats.mediaUDP.malformed == 2)
        for peer in fixture.peers.values {
            let packets = peer.drain()
            #expect(packets.count >= 2 && packets.allSatisfy { $0 == Self.keepalive })
        }
        try await wait { client.isInputReady }
        let elapsed = start.duration(to: try #require(fixture.server.frameTraffic.standardInit))
        #expect(elapsed >= .milliseconds(3500) && elapsed < .milliseconds(4700))
        #expect(fixture.server.clientInits == [0xc1, 0x81] && client.presentation.path == .standard)
        #expect(!MediaFixture.hasWildcardReceiver)
    }

    @Test func forwardedAndDirectPacketsReachRealRTPAndSenderClockSinks() async throws {
        let fixture = try MediaFixture([.apple(.symmetricMedia)])
        let session = TransportSession(
            host: IPv4Address.loopback.debugDescription, port: fixture.server.port, password: "fixture", username: "fixture",
            preferredEncodings: [.appleH264, .mediaStreamOffer, .raw], appleMediaBandwidthProfile: .constrained,
            usesTailscaleRoute: true, securityPolicy: .macAuthentication)
        defer { Task { await session.disconnect() } }
        let packets = Mutex<[Data]>([])
        let clocks = Mutex<[AppleMediaSenderClockMapping]>([])
        await session.setAppleMediaRTPSink { packet in packets.withLock { $0.append(packet) } }
        await session.setAppleMediaSenderClockSink { clock in clocks.withLock { $0.append(clock) } }
        try await PosixUDPChannel.$mediaPeerForTesting.withValue(fixture.host) {
            try await session.connect()
        }
        try await wait { fixture.server.didReceiveMediaAnswer }
        #expect(MediaFixture.hasWildcardReceiver)
        for port in Self.ports {
            try fixture.forwarder.send(fixture.protectedReport(port), to: port)
        }
        try await wait { clocks.withLock { $0.count == 2 } }
        let beforeRTP = await session.statisticsSnapshot()
        #expect(beforeRTP.receivedMediaDatagram && beforeRTP.mediaUDP.srtcpAccepted == 2)
        for port in Self.ports {
            let expected = AppleMediaSenderClockMapping(remoteSSRC: UInt32(port), ntpTimestamp: 1234, rtpTimestamp: 5678)
            #expect(clocks.withLock { $0.contains(expected) })
            let peer = try #require(fixture.peers[port])
            try fixture.forwarder.send(fixture.protectedRTP(port, sequence: 1), to: port)
            try peer.send(fixture.protectedRTP(port, sequence: 2), to: port)
        }
        try await wait { packets.withLock { $0.count == 4 } }
        for port in Self.ports {
            for sequence: UInt8 in 1...2 {
                #expect(packets.withLock { $0.contains(fixture.rtp(port, sequence: sequence)) })
            }
        }
        let counts = await session.statisticsSnapshot().mediaUDP
        #expect(counts.peerPackets == 2 && counts.loopbackPackets == 4)
        #expect(counts.srtpAccepted == 4 && counts.srtpRejected == 0)
        await session.disconnect()
        try await wait { !MediaFixture.hasWildcardReceiver && fixture.server.closedCount == 1 }
    }

    private func wait(_ condition: () -> Bool, at location: SourceLocation = #_sourceLocation) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition(), sourceLocation: location)
    }
}

private typealias Fault = LoopbackRFBServer.Fault

private final class TestSocket {
    private let fd: Int32

    init(host: String, port: UInt16 = 0) throws {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard socket >= 0 else { throw Fault.system(errno) }
        var reuse: Int32 = 1
        _ = setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &reuse, socklen_t(MemoryLayout<Int32>.size))
        guard setsockopt(socket, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0,
              Self.address(host, port, { Darwin.bind(socket, $0, $1) }) == 0 else {
            let error = errno
            Darwin.close(socket)
            throw Fault.system(error)
        }
        fd = socket
    }

    deinit { Darwin.close(fd) }

    private static func address<T>(_ host: String, _ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr(host)
        address.sin_port = port.bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    func send(_ data: Data, to port: UInt16) throws {
        let sent = data.withUnsafeBytes { bytes in
            Self.address(IPv4Address.loopback.debugDescription, port) {
                Darwin.sendto(fd, bytes.baseAddress, bytes.count, 0, $0, $1)
            }
        }
        guard sent == data.count else { throw Fault.system(errno) }
    }

    // Prime the server side of the same-host flow. The macOS application
    // firewall can otherwise discard unsolicited traffic to a simulator.
    func openReturnPath(host: String, port: UInt16) throws {
        guard Self.address(host, port, { Darwin.connect(fd, $0, $1) }) == 0 else { throw Fault.system(errno) }
        var byte: UInt8 = 0
        guard Darwin.send(fd, &byte, 1, 0) == 1 else { throw Fault.system(errno) }
        _ = drain()
    }

    func drain() -> [Data] {
        var packets: [Data] = []
        var buffer = [UInt8](repeating: 0, count: 2048)
        while true {
            let count = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            guard count > 0 else { return packets }
            if count > 1 { packets.append(Data(buffer.prefix(count))) }
        }
    }
}

private struct MediaFixture {
    let host: String
    let server: LoopbackRFBServer
    let peers: [UInt16: TestSocket]
    let forwarder: TestSocket

    init(_ scripts: [LoopbackRFBServer.Script]) throws {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { throw Fault.system(errno) }
        defer { freeifaddrs(interfaces) }
        var host: String?
        var next = interfaces
        while let interface = next?.pointee {
            next = interface.ifa_next
            guard let address = interface.ifa_addr, address.pointee.sa_family == AF_INET,
                  interface.ifa_flags & UInt32(IFF_UP | IFF_LOOPBACK) == UInt32(IFF_UP),
                  String(cString: interface.ifa_name).hasPrefix("en") else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            host = String(cString: inet_ntoa(ip))
            break
        }
        guard let host else { throw Fault.system(EADDRNOTAVAIL) }
        peers = [5900: try TestSocket(host: host, port: 5900), 5901: try TestSocket(host: host, port: 5901)]
        forwarder = try TestSocket(host: IPv4Address.loopback.debugDescription)
        self.host = host
        server = try LoopbackRFBServer(scripts: scripts)
    }

    var profile: MacProfile {
        var profile = MacProfile(name: "Media", username: "fixture")
        profile.tailscaleHost = IPv4Address.loopback.debugDescription
        profile.tailscalePort = server.port
        profile.routePreference = .tailscaleOnly
        profile.performanceMode = .autoHighPerformance
        return profile
    }

    // Other tests use connected sockets on the same ports. Only the
    // Tailscale receiver remains wildcard after startup.
    static var hasWildcardReceiver: Bool {
        var address = sockaddr_in()
        for fd in 0..<Int32(OPEN_MAX) {
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            if result == 0, address.sin_family == AF_INET, address.sin_addr.s_addr == INADDR_ANY,
               [5900, 5901].contains(UInt16(bigEndian: address.sin_port)) { return true }
        }
        return false
    }

    func protectedReport(_ port: UInt16) throws -> Data {
        let key = try #require(server.frameTraffic.mediaKeys[port]?.inbound)
        var report = Data([0x80, 200, 0, 6])
        withUnsafeBytes(of: UInt32(port).bigEndian) { report.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(1234).bigEndian) { report.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(5678).bigEndian) { report.append(contentsOf: $0) }
        report.append(Data(count: 8))
        return try AppleSRTCPContext(mediaKey: key).protect(report, senderSSRC: UInt32(port))
    }

    func rtp(_ port: UInt16, sequence: UInt8) -> Data {
        var packet = Data([0x80, port == 5900 ? 101 : 100, 0, sequence, 0, 0, 1, sequence])
        withUnsafeBytes(of: UInt32(port).bigEndian) { packet.append(contentsOf: $0) }
        packet.append(contentsOf: [0x26, 1, 0x80, sequence])
        return packet
    }

    /// Independent RFC 3711 sender for a single AES block, no extensions, ROC zero.
    /// The real receiver only exposes unprotect, so use the negotiated keys
    /// from the encrypted 0x1c record and CommonCrypto to generate the wire bytes.
    func protectedRTP(_ port: UInt16, sequence: UInt8) throws -> Data {
        let key = try #require(server.frameTraffic.mediaKeys[port]?.inbound)
        func derive(_ label: UInt8) throws -> Data {
            var blocks = Data(key.suffix(14)) + Data(count: 2)
            blocks[7] ^= label
            blocks += blocks
            blocks[31] = 1
            return try server.aesECB(blocks, key: key.prefix(32), operation: kCCEncrypt)
        }
        var wire = rtp(port, sequence: sequence)
        var iv = Data(try derive(2).prefix(14)) + Data(count: 2)
        for i in 0..<4 { iv[4 + i] ^= wire[8 + i] }
        iv[13] ^= sequence
        let mask = try server.aesECB(iv, key: derive(0), operation: kCCEncrypt)
        for i in 12..<wire.count { wire[i] ^= mask[i - 12] }
        let macKey = SymmetricKey(data: try derive(1).prefix(20))
        let tag = HMAC<Insecure.SHA1>.authenticationCode(for: wire + Data(count: 4), using: macKey)
        wire.append(contentsOf: tag.prefix(10))
        return wire
    }
}
