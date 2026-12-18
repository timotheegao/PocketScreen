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

    @Test func lateForwardedSRTPReturnsProtectedFeedbackToAuthenticatedSockets() async throws {
        let fixture = try MediaFixture([.apple(), .apple(.symmetricMedia)])
        for (port, peer) in fixture.peers { try peer.openReturnPath(host: fixture.host, port: port) }
        let client = RootshellSessionClient()
        defer { client.disconnect() }
        try await PosixUDPChannel.$mediaPeerForTesting.withValue(fixture.host) {
            try await client.connect(to: fixture.profile) { "fixture" }
        }
        try await wait { fixture.server.didReceiveMediaAnswer }
        let start = try #require(await client.diagnosticSnapshot()?.statistics?.transport.udpProbeStarted)
        let ipv6 = try TestSocket(host: "::1")
        let other = try TestSocket(host: IPv4Address.loopback.debugDescription)
        // Model a first packet that misses the old 2.6 s deadline.
        try await Task.sleep(until: start + .milliseconds(2850), clock: .continuous)
        for port in Self.ports {
            let peer = try #require(fixture.peers[port])
            #expect(peer.drain().first == Self.keepalive)
            let wire = try fixture.protectedRTP(port, sequence: 1)
            let source = port == 5900 ? ipv6 : fixture.forwarder
            try source.send(wire, to: port)
        }
        var audio: [Data] = []
        try await wait {
            audio += ipv6.drain()
            return !audio.isEmpty
        }
        #expect(start.duration(to: .now) < .milliseconds(3300))
        let key = try #require(fixture.server.frameTraffic.mediaKeys[5900]?.outbound)
        let feedback = try AppleSRTCPContext(mediaKey: key)
        let early = try feedback.unprotect(try #require(audio.first))
        #expect(early.count == 44 && early[1] == 201 && early[33] == 202)
        try ipv6.send(fixture.protectedRTP(5900, sequence: 3), to: 5900)
        try await Task.sleep(for: .milliseconds(50))
        for sequence: UInt8 in [2, 1, 3] {
            try other.send(fixture.protectedRTP(5900, sequence: sequence), to: 5900)
        }
        try other.send(Self.keepalive, to: 5900)
        try other.send(fixture.protectedRTP(5901, sequence: 4), to: 5900)
        try await Task.sleep(until: start + .milliseconds(4200), clock: .continuous)
        let stats = try #require(await client.diagnosticSnapshot()?.statistics?.transport)
        #expect(stats.receivedMediaDatagram && stats.isHighPerformanceMode)
        #expect(stats.videoSourceCount == 1 && stats.audioPacketsReceived == 3)
        #expect(stats.mediaUDP.loopbackPackets == 8 && stats.mediaUDP.srtpAccepted == 4)
        #expect(client.state == .connected && fixture.server.clientInits == [0xc1])
        let videoKey = try #require(fixture.server.frameTraffic.mediaKeys[5901]?.outbound)
        let video = try AppleSRTCPContext(mediaKey: videoKey)
        #expect(fixture.forwarder.drain().contains { (try? video.unprotect($0)) != nil })
        #expect(ipv6.drain().contains { (try? feedback.unprotect($0)) != nil })
        #expect(other.drain().isEmpty)
        #expect(ipv6.lastSource == 5900 && fixture.forwarder.lastSource == 5901)
        for peer in fixture.peers.values { #expect(peer.drain().allSatisfy { $0 == Self.keepalive }) }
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
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), sourceLocation: location)
    }
}

private typealias Fault = LoopbackRFBServer.Fault

private final class TestSocket {
    private let fd: Int32
    private let ipv6: Bool
    private(set) var lastSource: UInt16?

    init(host: String, port: UInt16 = 0) throws {
        ipv6 = host == "::1"
        let socket = Darwin.socket(ipv6 ? AF_INET6 : AF_INET, SOCK_DGRAM, 0)
        guard socket >= 0 else { throw Fault.system(errno) }
        var reuse: Int32 = 1
        if ipv6 {
            guard setsockopt(socket, IPPROTO_IPV6, IPV6_V6ONLY, &reuse, 4) == 0 else {
                Darwin.close(socket)
                throw Fault.system(errno)
            }
        }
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
        if host == "::1" {
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_addr = in6addr_loopback
            address.sin6_port = port.bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            }
        }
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
            Self.address(ipv6 ? "::1" : IPv4Address.loopback.debugDescription, port) {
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
            var address = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, MSG_DONTWAIT, $0, &length)
                }
            }
            if count > 0 {
                lastSource = withUnsafeBytes(of: address) { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self)) }
            }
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

extension TailscaleMediaTests {
    @Test func verifiedSenderReportChangesOnlyItsOwnFeedbackAndArchivesCounts() async throws {
        let fixture = try MediaFixture([.apple(.symmetricMedia), .apple(.symmetricMedia)])
        let directory = URL.cachesDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = MediaUDPArchive(directory: directory)
        func connect(_ attempt: Int) async throws -> TransportSession {
            let session = MediaUDPArchive.$shared.withValue(archive) {
                TransportSession(
                    host: IPv4Address.loopback.debugDescription, port: fixture.server.port,
                    password: "fixture", username: "fixture",
                    preferredEncodings: [.appleH264, .mediaStreamOffer, .raw],
                    appleMediaBandwidthProfile: .constrained, usesTailscaleRoute: true,
                    securityPolicy: .macAuthentication)
            }
            try await PosixUDPChannel.$mediaPeerForTesting.withValue(fixture.host) {
                try await session.connect()
            }
            try await wait { fixture.server.frameTraffic.answers.count == attempt }
            return session
        }
        let ipv6 = try TestSocket(host: "::1")
        let old = try await connect(1)
        let oldReport = try fixture.protectedReport(5900)
        let oldRTP = try fixture.protectedRTP(5900, sequence: 1)
        try ipv6.send(oldRTP, to: 5900)
        try await wait { !ipv6.drain().isEmpty }
        await old.disconnect()
        try await wait { !MediaFixture.hasWildcardReceiver }
        let session = try await connect(2)
        defer { Task { await session.disconnect() } }
        try ipv6.send(oldReport, to: 5900)
        try ipv6.send(oldRTP, to: 5900)
        try ipv6.send(Self.keepalive, to: 5900)
        try await Task.sleep(for: .milliseconds(100))
        let before = await session.statisticsSnapshot()
        #expect(!before.receivedMediaDatagram && ipv6.drain().isEmpty)
        try fixture.forwarder.send(fixture.protectedRTP(5900, sequence: 1), to: 5900)
        try await wait { !fixture.forwarder.drain().isEmpty }
        let report = try fixture.protectedReport(5900)
        try ipv6.send(report, to: 5900)
        try await Task.sleep(for: .milliseconds(100))
        try fixture.forwarder.send(report, to: 5900)
        let key = try #require(fixture.server.frameTraffic.mediaKeys[5900]?.outbound)
        let feedback = try AppleSRTCPContext(mediaKey: key)
        try await wait { ipv6.drain().contains { (try? feedback.unprotect($0))?.count == 44 } }
        #expect(ipv6.lastSource == 5900 && fixture.forwarder.drain().isEmpty)
        let stats = await session.statisticsSnapshot()
        #expect(stats.mediaUDP.srtcpAccepted == 1 && stats.mediaUDP.srtpAccepted == 1)
        // A delayed callback from a retired renderer may not overwrite a
        // replacement transport's current surface dimensions.
        await session.noteMediaPicture(width: 1920, height: 1088, generation: 1)
        await session.noteMediaPicture(width: 5120, height: 2880, generation: 0)
        await session.disconnect()
        archive.flush()
        let saved = try Data(contentsOf: archive.url)
        let json = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(json["generation"] as? Int == 2 && json["reason"] as? String == "ended")
        #expect(json["path"] as? String == "tailscale" && json["elapsedMs"] != nil)
        #expect(json["negotiatedPixels"] != nil && json["firstPictureMs"] != nil)
        #expect(json["receivedPixels"] as? [Int] == [1920, 1088])
        let slots = try #require(json["slots"] as? [[String: Any]])
        let audio = try #require(slots.first { $0["streamIndex"] as? Int == 0 })
        #expect(audio["bound"] as? Bool == true && audio["companionBound"] as? Bool == true)
        #expect(audio["family"] as? Int == 4 && audio["companionFamily"] as? Int == 6)
        #expect(audio["firstSendErrno"] as? Int == 0)
        #expect(audio["firstValidMs"] != nil && audio["firstProtectedFeedbackMs"] != nil)
        let sources = try #require(audio["sources"] as? [String: [String: Int]])
        #expect(Set(sources.keys) == ["direct", "v4-loop", "v6-loop"])
        #expect(sources["v4-loop"]?["replay"] == 1 && sources["v6-loop"]?["valid"] == 1)
        #expect(sources["v6-loop"]?["rejected"] == 3)
        let text = String(decoding: saved, as: UTF8.self)
        for forbidden in [fixture.host, IPv4Address.loopback.debugDescription, "::1", "fixture", "Loopback Desktop",
                          key.base64EncodedString(), report.base64EncodedString(), "address", "password", "SSRC"] {
            #expect(!text.contains(forbidden))
        }
        archive.write(MediaUDPRecord(generation: 1, path: .direct, elapsedMs: 0,
                                     negotiatedPixels: [], receivedPixels: [], firstPictureMs: nil,
                                     slots: [], reason: .locked))
        archive.flush()
        #expect(try Data(contentsOf: archive.url) == saved)
    }

    @Test func ipv6PrimaryAcceptsIPv4CompanionAndRejectsRetiredMetadata() async throws {
        let host = try #require(IPv6Address(Data([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) + Data(repeating: 1, count: 10)))
        let channel = PosixUDPChannel(localPort: 0, remoteHost: host.debugDescription, remotePort: 5901,
                                      remoteAddressFamily: .ipv6, allowLoopbackForwarding: true, enableReusePort: true)
        channel.beginMedia(1, start: DispatchTime.now().uptimeNanoseconds)
        try await channel.start()
        defer { Task { await channel.close() } }
        let source = try TestSocket(host: IPv4Address.loopback.debugDescription)
        let port = try #require(await channel.localPort)
        try source.send(Self.keepalive, to: port)
        try await wait { channel.ingressCounts.loopback == 1 }
        let packet = try await channel.receiveDatagram()
        #expect(packet.origin?.kind == "v4-loop" && channel.mediaSlot.companionFamily == 4)
        channel.beginMedia(2, start: DispatchTime.now().uptimeNanoseconds)
        #expect(!channel.authenticated(packet.origin, ssrc: 7, index: 1, stream: 1, rtp: true))
        await #expect(throws: CancellationError.self) {
            try await channel.sendFeedback(Data([1]), stream: 1, generation: 1)
        }
        #expect(source.drain().isEmpty)
        await channel.close()
    }
}

extension TailscaleMediaTests {
    @Test(arguments: [false, true])
    func staticVideoKeepsAuthenticatedFeedback(ipv6: Bool) async throws {
        let fixture = try MediaFixture([.apple(.symmetricMedia)])
        let session = TransportSession(
            host: IPv4Address.loopback.debugDescription, port: fixture.server.port, password: "fixture", username: "fixture",
            preferredEncodings: [.appleH264, .mediaStreamOffer, .raw], appleMediaBandwidthProfile: .constrained,
            usesTailscaleRoute: true, securityPolicy: .macAuthentication)
        defer { Task { await session.disconnect() } }
        try await PosixUDPChannel.$mediaPeerForTesting.withValue(fixture.host) {
            try await session.connect()
        }
        try await wait { fixture.server.didReceiveMediaAnswer }
        let source = ipv6 ? try TestSocket(host: "::1") : fixture.forwarder
        let videoKey = try #require(fixture.server.frameTraffic.mediaKeys[5901]?.outbound)
        let video = try AppleSRTCPContext(mediaKey: videoKey)
        try source.send(fixture.protectedRTP(5901, sequence: 1), to: 5901)
        try await wait { source.drain().contains { (try? video.unprotect($0))?[1] == 204 } }
        try await Task.sleep(for: .milliseconds(3600))
        _ = source.drain()
        await session.requestVideoKeyframe()
        var replies: [Data] = []
        try await wait {
            replies += source.drain().compactMap { try? video.unprotect($0) }
            return replies.contains { $0.count == 32 && $0[1] == 204 && $0[8..<12] == Data("RCTL".utf8) }
                && replies.contains { $0.count == 20 && $0[0] == 0x84 && $0[1] == 206 }
        }
        #expect(source.lastSource == 5901)
        #expect(await session.statisticsSnapshot().mediaUDP.srtpAccepted == 1)
        await session.disconnect()
    }

    @Test func failedFeedbackRouteRetriesOnceAndForgetsCandidate() async throws {
        let fixture = try MediaFixture([])
        let peer = try #require(fixture.peers[5901])
        let channel = PosixUDPChannel(localPort: 0, remoteHost: fixture.host, remotePort: 5901,
                                      remoteAddressFamily: .ipv4, allowLoopbackForwarding: true, enableReusePort: true)
        channel.beginMedia(1, start: DispatchTime.now().uptimeNanoseconds)
        try await channel.start()
        defer { Task { await channel.close() } }
        let port = try #require(await channel.localPort)
        try fixture.forwarder.send(Self.keepalive, to: port)
        try await wait { channel.ingressCounts.loopback == 1 }
        let packet = try await channel.receiveDatagram()
        let origin = try #require(packet.origin)
        // Use the IPv6 companion's loopback source with the IPv4 descriptor
        // at the authentication boundary. This forces a real sendto failure
        // without closing either descriptor or disturbing the peer route.
        let ipv6 = try TestSocket(host: "::1")
        try ipv6.send(Self.keepalive, to: port)
        try await wait { channel.ingressCounts.loopback == 2 }
        let companion = try await channel.receiveDatagram()
        let invalid = try #require(companion.origin?.address)
        try peer.openReturnPath(host: fixture.host, port: port)
        let bad = UDPOrigin(address: invalid, fd: origin.fd, generation: origin.generation,
                            timestamp: origin.timestamp, kind: origin.kind)
        try #require(channel.authenticated(bad, ssrc: 7, index: 1, stream: 1, rtp: true))
        for i: UInt8 in [1, 2] {
            try await channel.sendFeedback(Data([i, i]), stream: 1, generation: 1)
            #expect(channel.mediaSlot.sendErrors == 1)
            try await wait { peer.drain() == [Data([i, i])] }
        }
        await channel.close()
    }

    @Test func overlappingCompanionsRebindWithoutWaiting() async throws {
        let fixture = try MediaFixture([])
        let v6 = try #require(IPv6Address(Data([0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0]) + Data(repeating: 1, count: 10)))
        for ipv6 in [false, true] {
            var previous: PosixUDPChannel?
            var port: UInt16 = 0
            for _ in 0..<32 {
                let next = PosixUDPChannel(localPort: port, remoteHost: ipv6 ? v6.debugDescription : fixture.host,
                                           remotePort: 5901, remoteAddressFamily: ipv6 ? .ipv6 : .ipv4,
                                           allowLoopbackForwarding: true, enableReusePort: true)
                try await next.start()
                port = try #require(await next.localPort)
                #expect(next.mediaSlot.companionBound)
                // Even a still-live predecessor must not prevent replacement.
                await previous?.close()
                previous = next
            }
            await previous?.close()
        }
    }
}
