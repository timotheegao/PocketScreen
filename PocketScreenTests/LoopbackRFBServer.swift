import CommonCrypto
import Darwin
import Foundation
import RFBProtocol
@testable import RFBTransport
import Security
import zlib

/// A bounded TCP fixture. All client I/O runs on a serial background queue.
final class LoopbackRFBServer: @unchecked Sendable {
    enum Fault: Error { case system(Int32), unexpectedInput, clientClosed }

    struct Script: Sendable {
        var fragments: [Data]
        var version: ProtocolVersion = .v3_8
        var securityTypes: [UInt8] = [1]
        var servesDesktop = false
        var closeOnReturn = false
        var sendsFrames = true
        var extendedDesktop = false
        var loginWindow = false
        var holdOffer = false
        var firstFrameGate: DispatchSemaphore?
        var cursorPosition: (UInt16, UInt16)?
        var silentGreeting = false
        var silentTLS = false
        var roundTripDelay: TimeInterval = 0
        var appleDesktop: AppleDesktop?
        var relayed = false
        var ignoreRelease = false
        var lockOverlay: Data?
        var reportsLockOverlay = true
        var rejectHalf = false
        var echoesDCT = false
        var lidGate: DispatchSemaphore?
        var secondBandGate: DispatchSemaphore?
        var closeAfterGreeting = false
        var closeBeforeGreeting = false

        static func apple(_ desktop: AppleDesktop? = nil, delay: TimeInterval = 0) -> Script {
            Script(fragments: [ProtocolVersion.apple.wireBytes()], version: .apple, securityTypes: [33],
                   servesDesktop: desktop != nil, roundTripDelay: delay, appleDesktop: desktop)
        }
        static func relay(_ desktop: AppleDesktop? = nil, ignoreRelease: Bool = false) -> Script {
            var script = apple(desktop)
            script.relayed = true
            script.ignoreRelease = ignoreRelease
            return script
        }
        var cursorBeforeResize: (x: UInt16, y: UInt16, gate: DispatchSemaphore)?
    }

    enum AppleDesktop: Sendable {
        case blackholeMedia, senderReport, symmetricMedia, silentMedia, lockedBeforeKey
        case slow5K, silentStandard, tiled, dct, streaming, pressure
        case physicalResize, scaled, scaledEncrypted, clamshell, lockedPhysical, fullscreen
    }

    enum Input: Equatable {
        case pointer(UInt8, UInt16, UInt16)
        case key(Bool, UInt32)
        case resize(UInt16, UInt16)
    }

    let port: UInt16
    private let listener: Int32
    private let queue = DispatchQueue(label: "PocketScreenTests.RFB")
    private let recording = NSLock()
    private var inputs: [Input] = []
    private var pointerArrivals: [UInt64] = []
    private var versions: [Data] = []
    private var clientClosed = false
    private var acceptedConnections = 0
    private var authenticatedSessions = 0
    private var encodingLists: [[Int32]] = []
    private var mediaAnswerReceived = false
    private var initializations: [UInt8] = []
    private var closedConnections = 0
    private var encryptedRequests: [Bool] = []
    private var autoUpdates = 0
    private var videoPort: UInt16?
    private var releasedDisplay = false

    struct FrameTraffic {
        var answers: [ContinuousClock.Instant] = []
        var mediaKeys: [UInt16: (outbound: Data, inbound: Data)] = [:]
        var standardInit: ContinuousClock.Instant?
        var intervals: [UInt16] = []
        var scales: [Double] = []
        var regions: [Input] = []
        var scroll: [Int32] = []
        var encryptedPointers = 0
        var selected: [UInt16] = []
        var modes: [[UInt16]] = []
        var resizeSeeds: [Input] = []
        var competingRequests = 0
        var pushed = 0
        var releases = 0
    }
    private var traffic = FrameTraffic()
    var frameTraffic: FrameTraffic { recording.withLock { traffic } }

    init(scripts: [Script]) throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Fault.system(errno) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let binding = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, length) }
        }
        let name = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard binding == 0, name == 0, listen(descriptor, 4) == 0 else {
            let error = errno
            Darwin.close(descriptor)
            throw Fault.system(error)
        }

        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
        queue.async { [self] in
            defer { Darwin.close(listener) }
            for script in scripts {
                do { try serveNext(script) }
                catch Fault.clientClosed { recordClosed() }
                // A retired transport may reset a socket with unread framebuffer data.
                catch Fault.system(let code) where code == ECONNRESET || code == EPIPE || code == ENOTCONN {
                    recordClosed()
                }
                catch { break }
            }
        }
    }

    var observedInputs: [Input] { recording.withLock { inputs } }
    var receivedPointerTimes: [UInt64] { recording.withLock { pointerArrivals } }
    var receivedVersions: [Data] { recording.withLock { versions } }
    var connectionCount: Int { recording.withLock { acceptedConnections } }
    var authenticationCount: Int { recording.withLock { authenticatedSessions } }
    var advertisedEncodings: [[Int32]] { recording.withLock { encodingLists } }
    var didReceiveMediaAnswer: Bool { recording.withLock { mediaAnswerReceived } }
    var clientInits: [UInt8] { recording.withLock { initializations } }
    var closedCount: Int { recording.withLock { closedConnections } }
    var requestedUpdates: [Bool] { recording.withLock { encryptedRequests } }
    var autoUpdateCount: Int { recording.withLock { autoUpdates } }
    var didReleaseDisplay: Bool { recording.withLock { releasedDisplay } }
    var offeredUDPPort: UInt16? { recording.withLock { videoPort } }
    var didClose: Bool { recording.withLock { clientClosed } }

    private func recordClosed() { recording.withLock { clientClosed = true } }

    private func serveNext(_ script: Script) throws {
        var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&pending, 1, 10_000) == 1 else { throw Fault.system(ETIMEDOUT) }
        let client = accept(listener, nil, nil)
        guard client >= 0 else { throw Fault.system(errno) }
        defer {
            Darwin.close(client)
            recording.withLock { closedConnections += 1 }
        }
        recording.withLock { acceptedConnections += 1 }
        if script.relayed {
            try throughRelay(client) { try serve($0, script: script) }
        } else {
            try serve(client, script: script)
        }
    }

    private func serve(_ client: Int32, script: Script) throws {
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        if script.silentTLS {
            // Consume the TLS ClientHello but never finish the handshake.
            guard try receive(1, from: client)[0] == 22 else { throw Fault.unexpectedInput }
            while true { _ = try receive(4096, from: client) }
        }
        if script.closeBeforeGreeting { return }
        if script.silentGreeting {
            _ = try receive(1, from: client)
            throw Fault.unexpectedInput
        }
        Thread.sleep(forTimeInterval: script.roundTripDelay / 2)
        for fragment in script.fragments {
            try send(fragment, to: client)
            if script.fragments.count > 1 { Thread.sleep(forTimeInterval: 0.025) }
        }
        let version = try receive(12, from: client)
        recording.withLock { versions.append(version) }
        guard version == script.version.wireBytes() else { throw Fault.unexpectedInput }
        if script.closeAfterGreeting { return }
        if script.holdOffer {
            _ = try receive(1, from: client)
            throw Fault.unexpectedInput
        }
        Thread.sleep(forTimeInterval: script.roundTripDelay)
        try send(Data([UInt8(script.securityTypes.count)] + script.securityTypes), to: client)
        if !script.servesDesktop {
            _ = try receive(1, from: client)
            throw Fault.unexpectedInput
        }

        if let desktop = script.appleDesktop {
            try serveApple(desktop, client: client, script: script)
            return
        }
        guard try receive(1, from: client) == Data([1]) else { throw Fault.unexpectedInput }
        Thread.sleep(forTimeInterval: script.roundTripDelay)
        try send(Data(repeating: 0, count: 4), to: client)
        recording.withLock { authenticatedSessions += 1 }
        _ = try receive(1, from: client)
        Thread.sleep(forTimeInterval: script.roundTripDelay)
        try serverInit(to: client)
        try readClientMessages(client, script: script)
    }

    private func serverInit(to client: Int32, apple: AppleDesktop? = nil) throws {
        var name = Data()
        if apple != nil {
            name = Data(count: AppleServerCapabilities.serverInitPrefixByteCount)
            name[6 + 2] = apple == .scaledEncrypted ? 0xa0 : 0x20 // command 0x12, SetEncryption
            if apple == .tiled || apple == .streaming || apple == .lockedPhysical { name[6 + 3] = 0x04 } // command 29, virtual display
        }
        name.append(Data("Loopback Desktop".utf8))
        var packet = Data([.slow5K, .streaming, .pressure, .scaled, .scaledEncrypted].contains(apple) ? [20, 0, 11, 64] : [0, 160, 0, apple == .dct ? 128 : 96])
        if apple == .clamshell || apple == .lockedPhysical { packet = Data([0x1a, 0xd0, 8, 0x70]) }
        packet.append(contentsOf: [
            32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0
        ])
        packet.append(contentsOf: [0, 0, 0, UInt8(name.count)])
        packet.append(name)
        try send(packet, to: client)
    }

    private func sendSlow5KFrame(to client: Int32, stream: Stream) throws {
        var pixels = Data(count: 5120 * 2880 * 4)
        // Give the mostly solid frame roughly 14 seconds of wire payload.
        pixels.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var state: UInt32 = 1
            for index in 0..<(416 * 1024) {
                state = 1664525 &* state &+ 1013904223
                bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
            }
        }
        var size = compressBound(uLong(pixels.count))
        var compressed = Data(count: Int(size))
        let result = compressed.withUnsafeMutableBytes { output in
            pixels.withUnsafeBytes { input in
                compress2(output.bindMemory(to: Bytef.self).baseAddress, &size,
                          input.bindMemory(to: Bytef.self).baseAddress, uLong(input.count), Z_BEST_COMPRESSION)
            }
        }
        guard result == Z_OK else { throw Fault.unexpectedInput }
        var header = Data([0, 0, 0, 1, 0, 0, 0, 0, 20, 0, 11, 64, 0, 0, 0, 6])
        withUnsafeBytes(of: UInt32(size).bigEndian) { header.append(contentsOf: $0) }
        Thread.sleep(forTimeInterval: 4.4)
        try send(stream.frame(header), to: client)
        let sizeInBytes = Int(size)
        for offset in stride(from: 0, to: sizeInBytes, by: 8192) {
            Thread.sleep(forTimeInterval: 0.25)
            try send(stream.frame(compressed.subdata(in: offset..<min(sizeInBytes, offset + 8192))), to: client)
        }
    }

    private func sendFrame(to client: Int32, resize: Bool, extendedDesktop: Bool) throws {
        let width = resize ? 192 : 160
        let height = 96
        var frame = Data([0, 0, 0, resize ? 2 : 1])
        if resize {
            let encoding: UInt8 = extendedDesktop ? 204 : 33  // -308 or -223
            if extendedDesktop {
                frame.append(contentsOf: [0, 0, 0, 0, 0, UInt8(width), 0, UInt8(height), 255, 255, 254, encoding])
                frame.append(contentsOf: [1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, UInt8(width), 0, UInt8(height), 0, 0, 0, 0])
            } else {
                frame.append(contentsOf: [0, 0, 0, 0, 0, UInt8(width), 0, UInt8(height), 255, 255, 255, encoding])
            }
        }
        frame.append(contentsOf: [0, 0, 0, 0, 0, UInt8(width), 0, UInt8(height), 0, 0, 0, 0])
        for _ in 0..<height {
            for x in 0..<width {
                frame.append(contentsOf: x < width / 2 ? [0, 0, 255, 255] : [0, 255, 0, 255])
            }
        }
        try send(frame, to: client)
    }

    /// Valid DisplayInfo2 v5 with session flags and no display records.
    private func sendLoginWindow(_ locked: Bool, to client: Int32, stream: Stream? = nil) throws {
        var update = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 81, 0, 18, 0, 5])
        update.append(Data(repeating: 0, count: 12))
        update.append(contentsOf: [0, 0, 0, locked ? 0x1c : 0x04])
        try send(stream?.frame(update) ?? update, to: client)
    }

    private func sendCursor(_ x: UInt16, _ y: UInt16, to client: Int32, stream: Stream? = nil) throws {
        var update = Data([0, 0, 0, 1])
        withUnsafeBytes(of: x.bigEndian) { update.append(contentsOf: $0) }
        withUnsafeBytes(of: y.bigEndian) { update.append(contentsOf: $0) }
        update.append(contentsOf: [0, 0, 0, 0, 0, 0, 4, 76]) // Apple 1100
        try send(stream?.frame(update) ?? update, to: client)
    }

    private func readClientMessages(_ client: Int32, script: Script) throws {
        var requestedFrames = 0
        while true {
            let kind = try receive(1, from: client).first
            switch kind {
            case 0: _ = try receive(19, from: client)
            case 2:
                let header = try receive(3, from: client)
                _ = try receive(Int(word(header, at: 1)) * 4, from: client)
            case 3:
                _ = try receive(9, from: client)
                requestedFrames += 1
                if requestedFrames == 1, let gate = script.firstFrameGate,
                   gate.wait(timeout: .now() + 5) == .timedOut { throw Fault.system(ETIMEDOUT) }
                if requestedFrames == 2, let cursor = script.cursorBeforeResize {
                    try sendCursor(cursor.x, cursor.y, to: client)
                    if cursor.gate.wait(timeout: .now() + 5) == .timedOut { throw Fault.system(ETIMEDOUT) }
                }
                if script.loginWindow && requestedFrames == 2 { try sendLoginWindow(true, to: client) }
                if script.sendsFrames, requestedFrames <= 2 { try sendFrame(to: client, resize: requestedFrames == 2, extendedDesktop: script.extendedDesktop) }
                if requestedFrames == 2, let (x, y) = script.cursorPosition {
                    try sendCursor(x, y, to: client)
                }
            case 4:
                let body = try receive(7, from: client)
                let keysym = (UInt32(word(body, at: 3)) << 16) | UInt32(word(body, at: 5))
                recording.withLock { inputs.append(.key(body[0] != 0, keysym)) }
                if body[0] == 0, keysym == 0xff0d {
                    if script.closeOnReturn { return }
                    if script.loginWindow { try sendLoginWindow(false, to: client) }
                }
            case 5:
                let body = try receive(5, from: client)
                let now = DispatchTime.now().uptimeNanoseconds
                recording.withLock {
                    pointerArrivals.append(now)
                    inputs.append(.pointer(body[0], word(body, at: 1), word(body, at: 3)))
                }
            case 251:
                let header = try receive(7, from: client)
                _ = try receive(Int(header[5]) * 16, from: client)
                recording.withLock { inputs.append(.resize(word(header, at: 1), word(header, at: 3))) }
            default: throw Fault.unexpectedInput
            }
        }
    }

    private func word(_ data: Data, at index: Int) -> UInt16 {
        UInt16(data[index]) << 8 | UInt16(data[index + 1])
    }

    private func receive(_ count: Int, from client: Int32) throws -> Data {
        var buffer = Data(count: count)
        var offset = 0
        while offset < count {
            let amount = buffer.withUnsafeMutableBytes {
                recv(client, $0.baseAddress!.advanced(by: offset), count - offset, 0)
            }
            if amount == 0 { throw Fault.clientClosed }
            guard amount > 0 else { throw Fault.system(errno) }
            offset += amount
        }
        return buffer
    }

    private func send(_ buffer: Data, to client: Int32) throws {
        var offset = 0
        while offset < buffer.count {
            let amount = buffer.withUnsafeBytes {
                Darwin.send(client, $0.baseAddress!.advanced(by: offset), buffer.count - offset, 0)
            }
            guard amount > 0 else { throw Fault.system(errno) }
            offset += amount
        }
    }
}

// MARK: - Apple RFB 3.889, Type 33 and whole-stream encryption

private extension LoopbackRFBServer {
    /// One pair of chained cryptors per socket. The serial fixture queue owns both packet counters.
    final class Stream {
        let channel: AppleComCryptionChannel
        private var outbound: UInt32 = 0
        private var inbound: UInt32 = 0

        init(key: Data, iv: Data) throws {
            channel = try AppleComCryptionChannel(key: key, iv: iv)
        }

        func frame(_ data: Data) throws -> Data {
            var wire = Data()
            outbound = try channel.appendFramedRecords(of: data, firstPacketID: outbound, to: &wire)
            return wire
        }

        func decode(_ data: Data) throws -> Data {
            let record = try channel.decryptRecord(data, expectedPacketID: inbound)
            guard record.packetID == inbound else { throw Fault.unexpectedInput }
            inbound &+= 1
            return record.payload
        }
    }

    func authenticateMac(_ client: Int32, delay: TimeInterval) throws -> Data {
        let request = try receive(15, from: client)
        guard request == Data([33, 0, 0, 0, 10, 1, 0, 82, 83, 65, 49, 0, 0, 0, 0]) else {
            throw Fault.unexpectedInput
        }
        let options = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary
        guard let rsa = SecKeyCreateRandomKey(options, nil), let publicKey = SecKeyCopyPublicKey(rsa),
              let der = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw Fault.unexpectedInput }
        var response = Data()
        withUnsafeBytes(of: UInt32(der.count + 7).bigEndian) { response.append(contentsOf: $0) }
        response.append(contentsOf: [1, 0])
        withUnsafeBytes(of: UInt32(der.count).bigEndian) { response.append(contentsOf: $0) }
        response.append(der)
        response.append(0)
        Thread.sleep(forTimeInterval: delay)
        try send(response, to: client)

        let size = SecKeyGetBlockSize(rsa)
        let header = try receive(4, from: client)
        guard word(header, at: 0) == 0, word(header, at: 2) == 138 + size else { throw Fault.unexpectedInput }
        let body = try receive(138 + size, from: client)
        guard body.prefix(8) == Data([1, 0, 82, 83, 65, 49, 0, 1]),
              word(body, at: 136).byteSwapped == size,
              let key = SecKeyCreateDecryptedData(rsa, .rsaEncryptionPKCS1, body.suffix(size) as CFData, nil) as Data?,
              key.count == 16 else { throw Fault.unexpectedInput }
        let fields = try aesECB(body.subdata(in: 8..<136), key: key, operation: kCCDecrypt)
        for offset in [0, 64] {
            guard fields.dropFirst(offset).starts(with: Data("fixture\0".utf8)) else { throw Fault.unexpectedInput }
        }
        Thread.sleep(forTimeInterval: delay)
        try send(Data(count: 8), to: client) // Type 33 result, then RFB SecurityResult
        recording.withLock { authenticatedSessions += 1 }
        return key
    }

    func serveApple(_ desktop: AppleDesktop, client: Int32, script: Script) throws {
        let delay = script.roundTripDelay
        let sessionKey = try authenticateMac(client, delay: delay)
        let flags = try receive(1, from: client)[0]
        recording.withLock {
            initializations.append(flags)
            if flags == 0x81, traffic.standardInit == nil { traffic.standardInit = .now }
        }
        let media = [.blackholeMedia, .senderReport, .symmetricMedia, .lockedBeforeKey, .silentMedia].contains(desktop)
        guard flags == (media ? 0xc1 : 0x81) else { throw Fault.unexpectedInput }
        Thread.sleep(forTimeInterval: delay)
        try serverInit(to: client, apple: desktop)
        guard try receive(20, from: client)[0] == 0 else { throw Fault.unexpectedInput }
        let header = try receive(4, from: client)
        guard header[0] == 2 else { throw Fault.unexpectedInput }
        let bytes = try receive(Int(word(header, at: 2)) * 4, from: client)
        let encodings = stride(from: 0, to: bytes.count, by: 4).map { index in
            Int32(bitPattern: UInt32(word(bytes, at: index)) << 16 | UInt32(word(bytes, at: index + 2)))
        }
        recording.withLock { encodingLists.append(encodings) }
        if media {
            guard try receive(66, from: client)[0] == 0x21 else { throw Fault.unexpectedInput }
        }
        let encryption = media ? ClientMessage.appleMediaStreamRequest : .appleSetEncryption(level: 1)
        guard try receive(encryption.serialize().count, from: client) == encryption.serialize(),
              try receive(10, from: client).prefix(2) == Data([3, 0]) else { throw Fault.unexpectedInput }
        if desktop == .lockedBeforeKey || desktop == .silentMedia {
            if desktop == .lockedBeforeKey { try sendLoginWindow(true, to: client) }
            // The metadata update may earn one more type-3 request before the
            // app processes the lock. Reject any in-place SetEncodings.
            if desktop == .lockedBeforeKey {
                guard try receive(10, from: client)[0] == 3 else { throw Fault.unexpectedInput }
            }
            _ = try receive(1, from: client)
            throw Fault.unexpectedInput
        }

        var material = Data(count: 32)
        let status = material.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
        guard status == errSecSuccess else { throw Fault.unexpectedInput }
        let stream = try Stream(key: material.prefix(16), iv: Data(material.suffix(16)))
        var offer = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 79, 0, 0, 0, 1])
        offer.append(try aesECB(material, key: sessionKey, operation: kCCEncrypt))
        Thread.sleep(forTimeInterval: delay)
        try send(offer, to: client)
        guard try receive(8, from: client) == Data([0x12, 0, 0, 2, 0, 1, 0, 0]) else {
            throw Fault.unexpectedInput
        }
        let udp: Int32?
        if desktop == .symmetricMedia {
            // AVC message one, audio and video ports at offsets 8 and 14.
            let ports = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 242,
                              0, 16, 0, 1, 0, 1, 0, 0, 0, 0, 0x17, 0x0c, 0, 0, 0, 0, 0x17, 0x0d])
            try send(stream.frame(ports), to: client)
            udp = nil
        } else {
            udp = media ? try offerBlackhole(client, stream: stream, dual: desktop == .blackholeMedia) : nil
        }
        defer { if let udp { Darwin.close(udp) } }
        let scaling = desktop == .scaled || desktop == .scaledEncrypted
        var scale = 1.0
        var physical: (id: UInt16, width: UInt16, height: UInt16) = (42, 5120, 2880)
        var lidChanged = false
        var needsReference = false
        var updates = 0
        var subscription: Data?
        var pendingSeed: (width: UInt16, height: UInt16)?
        var nextFrame: ContinuousClock.Instant?
        let band = Self.dctFrame(width: 512, height: 288, patterned: true)
        while true {
            if let gate = script.lidGate, !lidChanged, subscription != nil {
                if gate.wait(timeout: .now()) == .success {
                    lidChanged = true
                    if scaling {
                        physical = (77, 3024, 1964)
                        needsReference = true
                    } else {
                        physical = (77, 5120, 2880)
                        pendingSeed = (5120, 2880)
                    }
                    try send(stream.frame(Self.displays([physical], scale: scale)), to: client)
                } else {
                    var pending = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
                    if poll(&pending, 1, 10) == 0 { continue }
                }
            }
            if let due = nextFrame {
                if due <= .now {
                    try send(stream.frame(band), to: client)
                    let count = recording.withLock {
                        traffic.pushed += 1
                        return traffic.pushed
                    }
                    if count == 32, desktop == .pressure {
                        // Two large bands fit by count only. A still larger
                        // indivisible reference must own the window alone.
                        let large = Self.dctFrame(width: 1600, height: 1200, patterned: true)
                        let reference = Self.dctFrame(width: 2560, height: 1600, patterned: true)
                        try send(stream.frame(large + large + reference + band), to: client)
                    }
                    guard let interval = frameTraffic.intervals.last else { throw Fault.unexpectedInput }
                    nextFrame = count < 32 ? due + .milliseconds(Int64(interval)) : nil
                    continue
                }
                var pending = pollfd(fd: client, events: Int16(POLLIN), revents: 0)
                if poll(&pending, 1, 4) == 0 { continue }
            }
            let size = try word(receive(2, from: client), at: 0)
            let message = try stream.decode(receive(Int(size), from: client))
            switch message.first {
            case 8 where scaling:
                guard message.count == 10, message[1] == 0 else { throw Fault.unexpectedInput }
                scale = Double(bitPattern: message.dropFirst(2).reduce(0) { $0 << 8 | UInt64($1) })
                guard scale == 0.5 || scale == 1 else { throw Fault.unexpectedInput }
                recording.withLock { traffic.scales.append(scale) }
                needsReference = true
            case 3 where scaling, 9 where scaling:
                let offset = message[0] == 3 ? 2 : 8
                guard message.count == offset + 8, word(message, at: offset) == 0,
                      word(message, at: offset + 2) == 0 else { throw Fault.unexpectedInput }
                let w = word(message, at: offset + 4), h = word(message, at: offset + 6)
                guard Double(w) == Double(physical.width) * scale, Double(h) == Double(physical.height) * scale else {
                    throw Fault.unexpectedInput
                }
                if message[0] == 9 {
                    subscription = Data(message.suffix(8))
                    recording.withLock { traffic.intervals.append(word(message, at: 6)) }
                } else if updates == 0 {
                    updates = 1
                    var layout = Self.displays([physical])
                    // Quantization tables and the initial layout share a credit.
                    layout[3] = 2
                    layout.append(Self.dctTables.dropFirst(4))
                    if script.lockOverlay != nil && script.reportsLockOverlay { layout[35] = 0x1c }
                    try send(stream.frame(layout), to: client)
                } else if needsReference {
                    guard message[1] == 0 else { throw Fault.unexpectedInput }
                    needsReference = false
                    recording.withLock { traffic.regions.append(.resize(w, h)) }
                    var resize = Self.displays([physical], scale: scale)
                    if script.lockOverlay != nil && script.reportsLockOverlay { resize[35] = 0x1c }
                    if script.rejectHalf && scale == 0.5 {
                        try send(stream.frame(Self.displays([physical])), to: client)
                        continue
                    }
                    var pixels = Self.dctFrame(width: w, height: h, patterned: script.lidGate != nil)
                    if let overlay = script.lockOverlay {
                        pixels[3] = 2
                        pixels.append(overlay)
                    }
                    // An unsolicited half-scale hotplug has already sent 1105.
                    let announce = !lidChanged || scale == 1
                    try send((announce ? stream.frame(resize) : Data()) + stream.frame(pixels), to: client)
                } else {
                    recording.withLock { traffic.competingRequests += 1 }
                }
            case 5 where scaling, 16 where scaling:
                let encrypted = message[0] == 16
                let stride = encrypted ? 18 : 6
                guard message.count.isMultiple(of: stride) else { throw Fault.unexpectedInput }
                for start in Swift.stride(from: 0, to: message.count, by: stride) {
                    var event = message.subdata(in: start..<(start + stride))
                    if encrypted {
                        event = try aesECB(event.dropFirst(2), key: material.prefix(16), operation: kCCDecrypt)
                        if event[0] == 0xff {
                            let key = UInt32(word(event, at: 2)) << 16 | UInt32(word(event, at: 4))
                            recording.withLock { inputs.append(.key(event[1] != 0, key)) }
                            continue
                        }
                        guard event[10] == 0xff else { throw Fault.unexpectedInput }
                        event = Data(event.suffix(6))
                    }
                    let x = word(event, at: 2), y = word(event, at: 4)
                    guard x < 5120, y < 2880 else { throw Fault.unexpectedInput }
                    recording.withLock {
                        inputs.append(.pointer(event[1], x, y))
                        if encrypted { traffic.encryptedPointers += 1 }
                    }
                    if script.echoesDCT {
                        try send(stream.frame(Self.dctFrame(width: 128, height: 128)), to: client)
                    } else {
                        try sendCursor(UInt16(Double(x) * scale), UInt16(Double(y) * scale), to: client, stream: stream)
                    }
                }
            case 23 where scaling:
                if message.count >= 58, word(message, at: 6) == AppleScrollEvent.scrollWheelEventSubtype {
                    let delta = Int32(bitPattern: UInt32(word(message, at: 30)) << 16 | UInt32(word(message, at: 32)))
                    recording.withLock { traffic.scroll.append(delta) }
                }
            case 0x1c where media:
                guard message.count >= 0xdc else { throw Fault.unexpectedInput }
                let videoOffset = 0x80 + Int(word(message, at: 10))
                guard videoOffset + 92 <= message.count else { throw Fault.unexpectedInput }
                recording.withLock {
                    if desktop == .symmetricMedia {
                        for (port, offset) in [(UInt16(5900), 0x24), (5901, videoOffset)] {
                            traffic.mediaKeys[port] = (
                                message.subdata(in: offset..<(offset + 46)),
                                message.subdata(in: (offset + 46)..<(offset + 92)))
                        }
                    }
                    mediaAnswerReceived = true
                    traffic.answers.append(.now)
                }
                if desktop == .senderReport, let udp {
                    // Symmetric UDP: send from the advertised server port
                    // to the connected viewer socket on the same port.
                    var address = sockaddr_in()
                    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let key = message.subdata(in: (videoOffset + 46)..<(videoOffset + 92))
                    let report = Data([0x80, 200, 0, 6, 0, 0, 0, 2]) + Data(repeating: 1, count: 20)
                    let packet = try Array(AppleSRTCPContext(mediaKey: key).protect(report, senderSSRC: 2))
                    let sent = withUnsafeMutablePointer(to: &address) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { peer -> Int in
                            guard getsockname(udp, peer, &length) == 0 else { return -1 }
                            return Darwin.sendto(udp, packet, packet.count, 0, peer, length)
                        }
                    }
                    guard sent == packet.count else { throw Fault.system(errno) }
                }
            case 29:
                let mode = AppleDisplayConfiguration.headerWireSize + AppleVirtualDisplay.fixedWireSize
                guard message.count >= mode + AppleVirtualDisplayMode.wireSize else { throw Fault.unexpectedInput }
                let dimensions = [2, 6, 10, 14].map { word(message, at: mode + $0) }
                recording.withLock {
                    inputs.append(.resize(dimensions[0], dimensions[1]))
                    traffic.modes.append(dimensions)
                }
                if desktop == .lockedPhysical {
                    // vfb=0. The requested virtual screen never came online,
                    // and the selected internal screen has disappeared.
                    var locked = Self.displays([(77, 5120, 2880), (88, 1920, 1080)])
                    locked[35] = 0x1c
                    pendingSeed = (5120, 2880)
                    try send(stream.frame(locked), to: client)
                }
                if desktop == .streaming {
                    var layout = Self.displays([(7, dimensions[0], dimensions[1])])
                    if let subscription {
                        // A static desktop announces only DisplayInfo2. Renewing
                        // type 9 changes the bounds but won't replay old pixels.
                        if word(subscription, at: 4) != dimensions[0] || word(subscription, at: 6) != dimensions[1] {
                            pendingSeed = (dimensions[0], dimensions[1])
                        }
                    } else {
                        layout[3] = 2
                        layout.append(Self.dctTables.dropFirst(4))
                    }
                    // Split one RFB update across two chained CBC records.
                    try send(stream.frame(layout.dropLast()) + stream.frame(Data(layout.suffix(1))), to: client)
                }
            case 2 where !media:
                // Standard virtual-display release is itself encrypted. The
                // key update confirming it also travels under the current key.
                guard message.count >= 8, word(message, at: 6) == 1010,
                      message.suffix(16) == ClientMessage.appleMediaStreamRequest.serialize() else {
                    throw Fault.unexpectedInput
                }
                recording.withLock {
                    releasedDisplay = true
                    traffic.releases += 1
                }
                if !script.ignoreRelease { try send(stream.frame(offer), to: client) }
            case 0x0d:
                guard message.count == 8 else { throw Fault.unexpectedInput }
                recording.withLock { traffic.selected.append(word(message, at: 6)) }
            case 2, 0x21: break
            case 9:
                guard message.count == 16 else { throw Fault.unexpectedInput }
                if !media {
                    recording.withLock {
                        autoUpdates += 1
                        traffic.intervals.append(word(message, at: 6))
                    }
                    if subscription == nil, desktop == .pressure || (desktop == .streaming && frameTraffic.pushed == 0) {
                        nextFrame = .now
                    }
                    if subscription == nil, desktop == .physicalResize {
                        pendingSeed = (192, 128)
                        try send(stream.frame(Self.physicalResize), to: client)
                    }
                    subscription = Data(message.suffix(8))
                }
            case 3 where !media:
                guard message.count == 10 else { throw Fault.unexpectedInput }
                recording.withLock { encryptedRequests.append(message[1] == 1) }
                if let subscription {
                    guard let (width, height) = pendingSeed, message[1] == 0 else {
                        recording.withLock { traffic.competingRequests += 1 }
                        continue
                    }
                    // The renewed type 9 must precede the one full-size type 3.
                    guard message.suffix(8) == subscription, word(message, at: 2) == 0, word(message, at: 4) == 0,
                          word(message, at: 6) == width, word(message, at: 8) == height else { throw Fault.unexpectedInput }
                    pendingSeed = nil
                    recording.withLock { traffic.resizeSeeds.append(.resize(width, height)) }
                    if desktop == .clamshell || desktop == .lockedPhysical {
                        let top = Self.dctFrame(width: width, height: 1440, patterned: true)
                        try send(stream.frame(top), to: client)
                        try sendCursor(137, 42, to: client, stream: stream)
                        if script.secondBandGate?.wait(timeout: .now() + 15) == .timedOut { throw Fault.system(ETIMEDOUT) }
                        let bottom = Self.dctFrame(width: width, height: 1440, patterned: true, originY: 1440)
                        try send(stream.frame(bottom), to: client)
                        continue
                    }
                    let base = Self.dctFrame(width: width, height: height)
                    let refinement = Self.dctRefinement(x: width - 8, y: height - 8)
                    try send(stream.frame(base) + stream.frame(refinement), to: client)
                    if desktop == .physicalResize {
                        // A repeated layout with unchanged bounds needs no seed.
                        try send(stream.frame(Self.physicalResize), to: client)
                    }
                    continue
                }
                updates += 1
                switch (desktop, updates) {
                case (.clamshell, 1), (.lockedPhysical, 1), (.fullscreen, 1):
                    guard encodings.contains(1105), encodings.contains(1101) else { throw Fault.unexpectedInput }
                    var layout = desktop == .fullscreen ? Self.displays([(42, 160, 96)])
                        : Self.displays([(42, 3024, 1964), (77, 3840, 2160)])
                    layout[3] = 2
                    layout.append(Self.dctTables.dropFirst(4))
                    try send(stream.frame(layout), to: client)
                case (.clamshell, 2), (.lockedPhysical, 2), (.fullscreen, 2):
                    let w = word(message, at: 6), h = word(message, at: 8)
                    guard message[1] == 0 else { throw Fault.unexpectedInput }
                    recording.withLock { traffic.regions.append(.resize(w, h)) }
                    try send(stream.frame(Self.dctFrame(width: w, height: h, patterned: desktop != .fullscreen)), to: client)
                case (.slow5K, 1): try sendSlow5KFrame(to: client, stream: stream)
                case (.tiled, 1), (.dct, 2):
                    let frame = tiledFrame(dct: desktop == .dct)
                    // Split the 4-byte RFB header across chained records.
                    try send(stream.frame(frame.prefix(2)) + stream.frame(Data(frame.dropFirst(2))), to: client)
                case (.tiled, 2...3):
                    guard message[1] == 1 else { throw Fault.unexpectedInput }
                    let x: UInt8 = updates == 2 ? 0 : 1
                    var pixel = Data([0, 0, 0, 1, 0, x, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0])
                    pixel.append(contentsOf: x == 0 ? [0, 0, 255, 255] : [0, 255, 0, 255])
                    try send(stream.frame(pixel), to: client)
                case (.dct, 1), (.pressure, 1), (.physicalResize, 1):
                    try send(stream.frame(Self.dctTables), to: client)
                case (.physicalResize, 2):
                    try send(stream.frame(Self.dctFrame(width: 160, height: 96)), to: client)
                case (.pressure, 2):
                    try send(stream.frame(Self.dctFrame(width: 5120, height: 2880)), to: client)
                case (.streaming, 1):
                    try send(stream.frame(Self.displays([(42, 2560, 2880), (77, 2560, 2880)])), to: client)
                case (.streaming, 3):
                    guard let dimensions = frameTraffic.modes.last, message[1] == 0,
                          word(message, at: 6) == dimensions[0], word(message, at: 8) == dimensions[1] else {
                        throw Fault.unexpectedInput
                    }
                    try send(stream.frame(Self.dctFrame(width: dimensions[0], height: dimensions[1])), to: client)
                default: break
                }
            case 3 where media: break
            case 4:
                guard message.count.isMultiple(of: 8) else { throw Fault.unexpectedInput }
                for i in stride(from: 0, to: message.count, by: 8) {
                    guard message[i] == 4 else { throw Fault.unexpectedInput }
                    let key = (UInt32(word(message, at: i + 4)) << 16) | UInt32(word(message, at: i + 6))
                    recording.withLock { inputs.append(.key(message[i + 1] != 0, key)) }
                    if desktop == .streaming, message[i + 1] == 0, key == 0x20 || key == 0xff0d {
                        try sendLoginWindow(key == 0x20, to: client, stream: stream)
                    }
                }
            case 5 where desktop == .streaming || desktop == .physicalResize:
                guard message.count == 6 else { throw Fault.unexpectedInput }
                try sendCursor(word(message, at: 2), word(message, at: 4), to: client, stream: stream)
            default: throw Fault.unexpectedInput
            }
        }
    }

    static let dctTables = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 243, 0, 0, 0, 129, 2])
        + Data(repeating: 1, count: 128)

    func tiledFrame(dct: Bool) -> Data {
        let tile = dct ? 8 : 4
        let rows = dct ? 16 : 24
        let count = rows * (160 / tile)
        var frame = Data([0, 0, UInt8(count >> 8), UInt8(truncatingIfNeeded: count)])
        for y in 0..<rows {
            for x in 0..<(160 / tile) {
                frame.append(contentsOf: [0, UInt8(x * tile), 0, UInt8(y * tile), 0, UInt8(tile), 0, UInt8(tile)])
                if dct {
                    // Encoding 1011, type 0. Command zero fills a single white 8x8 tile.
                    frame.append(contentsOf: [0, 0, 3, 243, 0, 0, 0, 8, 0, 0, 0, 0, 0, 7, 0, 0])
                } else {
                    frame.append(Data(count: 4 + tile * tile * 4))
                }
            }
        }
        return frame
    }

    func offerBlackhole(_ client: Int32, stream: Stream, dual: Bool) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw Fault.system(errno) }
        do {
            var reuse: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw Fault.system(errno)
            }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
                }
            }
            guard bound else { throw Fault.system(errno) }
            let port = UInt16(bigEndian: address.sin_port)
            recording.withLock { videoPort = port }
            var offer = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 242])
            offer.append(contentsOf: [0, 10, 0, 1, 0, 1, 0, 0, 0, 0])
            withUnsafeBytes(of: port.bigEndian) { offer.append(contentsOf: $0) }
            if dual {
                offer[17] = 16
                offer.append(contentsOf: [0, 0, 0, 0])
                withUnsafeBytes(of: (port ^ 1).bigEndian) { offer.append(contentsOf: $0) }
            }
            try send(stream.frame(offer), to: client)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }
}

extension LoopbackRFBServer {
    func aesECB(_ bytes: Data, key: Data, operation: Int) throws -> Data {
        var result = Data(count: bytes.count)
        var written = 0
        let status = result.withUnsafeMutableBytes { output in
            key.withUnsafeBytes { secret in
                bytes.withUnsafeBytes { input in
                    CCCrypt(CCOperation(operation), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            secret.baseAddress, secret.count, nil, input.baseAddress, input.count,
                            output.baseAddress, output.count, &written)
                }
            }
        }
        guard status == kCCSuccess, written == bytes.count else { throw Fault.unexpectedInput }
        return result
    }

    /// Full duplex, 200 ms propagation per direction and 500,000 bytes/s
    /// serialization. Independent bounded queues overlap propagation with
    /// serialization and never hold up an upstream pointer behind a downlink.
    private func throughRelay(_ socket: Int32, serve: (Int32) throws -> Void) throws {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Fault.system(errno) }
        defer { pair.forEach { Darwin.close($0) } }
        let group = DispatchGroup()
        for (input, output) in [(socket, pair[0]), (pair[0], socket)] {
            var one: Int32 = 1
            setsockopt(output, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
            DispatchQueue.global().async(group: group) { [self] in
                let writer = DispatchQueue(label: "PocketScreenTests.PacedWriter")
                let space = DispatchSemaphore(value: 32)
                var due = DispatchTime.now().uptimeNanoseconds
                var bytes = [UInt8](repeating: 0, count: 8192)
                while true {
                    space.wait()
                    let read = recv(input, &bytes, 8192, 0)
                    guard read > 0 else { space.signal(); break }
                    let chunk = Data(bytes.prefix(read))
                    due = max(due, DispatchTime.now().uptimeNanoseconds + 200_000_000) + UInt64(read) * 2_000
                    let delivery = DispatchTime(uptimeNanoseconds: due)
                    writer.async {
                        defer { space.signal() }
                        _ = DispatchSemaphore(value: 0).wait(timeout: delivery)
                        try? self.send(chunk, to: output)
                    }
                }
                writer.sync { _ = shutdown(output, SHUT_WR) }
            }
        }
        defer {
            shutdown(pair[0], SHUT_RDWR)
            shutdown(pair[1], SHUT_RDWR)
            shutdown(socket, SHUT_RDWR)
            group.wait()
        }
        try serve(pair[1])
    }

    static func displays(_ screens: [(id: UInt16, width: UInt16, height: UInt16)], scale: Double = 1) -> Data {
        var message = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 81])
        var info = Data(count: 22 + 56 * screens.count)
        func put(_ value: UInt16, at index: Int) {
            info[index] = UInt8(value >> 8)
            info[index + 1] = UInt8(truncatingIfNeeded: value)
        }
        put(UInt16(info.count - 2), at: 0)
        put(5, at: 2)
        put(4, at: 18)
        put(UInt16(screens.count), at: 20)
        var x: UInt16 = 0
        for (index, display) in screens.enumerated() {
            let start = 22 + 56 * index
            withUnsafeBytes(of: scale.bitPattern.bigEndian) { info.replaceSubrange(start + 8..<start + 16, with: $0) }
            put(display.id, at: start + 18)
            put(x, at: start + 30)
            put(UInt16((Double(display.height) * scale).rounded()), at: start + 32)
            x += UInt16((Double(display.width) * scale).rounded())
            put(x, at: start + 34)
        }
        put(x, at: 8)
        put(UInt16((Double(screens.map(\.height).max() ?? 0) * scale).rounded()), at: 10)
        message.append(info)
        return message
    }

    private static let physicalResize = displays([(42, 192, 128)])

    private static func dctRefinement(x: UInt16, y: UInt16) -> Data {
        var frame = Data([0, 0, 0, 1])
        withUnsafeBytes(of: x.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: y.bigEndian) { frame.append(contentsOf: $0) }
        // Type 1, command 01, target Y index 1, Rice +64, unchanged chroma.
        // The first horizontal AC term adds a visible gradient to a gray tile.
        frame.append(contentsOf: [0, 8, 0, 8, 0, 0, 3, 243, 0, 0, 0, 7, 1, 0, 0, 0x41, 0xff, 0xc0, 0])
        return frame
    }

    /// A real 1011 type-0 run, either neutral gray or a two-color mask with
    /// eight explicit rows per tile. The decoder consumes the entire body.
    static func dctFrame(width: UInt16, height: UInt16, patterned: Bool = false, originY: UInt16 = 0) -> Data {
        var frame = Data([0, 0, 0, 1, 0, 0])
        withUnsafeBytes(of: originY.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: width.bigEndian) { frame.append(contentsOf: $0) }
        withUnsafeBytes(of: height.bigEndian) { frame.append(contentsOf: $0) }
        frame.append(contentsOf: [0, 0, 3, 243])
        let tiles = ((Int(width) + 7) / 8) * ((Int(height) + 7) / 8)
        precondition(tiles >= 17 && tiles <= 0x20_0000)
        var count = tiles - 17
        var commands: [UInt8] = [patterned ? 0x3f : 0x5f]
        var carry: UInt8 = 0x80
        repeat {
            var byte = UInt8(count & 127)
            count >>= 7
            if count != 0 { byte |= 0x80 }
            commands.append(carry | (byte >> 1))
            carry = byte << 7
        } while count > 0
        commands.append(carry)
        var body = Data([0, 0, 0, 0, 0, UInt8(6 + commands.count)] + commands)
        if patterned {
            // Each mask varies with both the absolute scanline and tile
            // column. A row wrap or a duplicated band changes the pattern.
            var masks = Data(count: tiles * 9)
            let columns = (Int(width) + 7) / 8
            masks.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                for tile in 0..<tiles {
                    let x = tile % columns, y = Int(originY) + tile / columns * 8
                    for row in 0..<8 {
                        bytes[tile * 9 + row + 1] = UInt8(truncatingIfNeeded: x * 37 + (y + row) * 13 + 0x55)
                    }
                }
            }
            body.append(masks)
        } else {
            // Command 5 stores coefficient state for later type-1 refinement.
            // First tile: reuse neutral chroma, zero Y delta, EOB (010000010).
            // Each following tile reuses that predictor with a single 1 bit.
            body.append(contentsOf: [0x41, 0x7f])
            body.append(Data(repeating: 0xff, count: (tiles - 1) / 8))
        }
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(body)
        return frame
    }
}
