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
        var closeAfterGreeting = false
        var closeBeforeGreeting = false

        static func apple(_ desktop: AppleDesktop? = nil, delay: TimeInterval = 0) -> Script {
            Script(fragments: [ProtocolVersion.apple.wireBytes()], version: .apple, securityTypes: [33],
                   servesDesktop: desktop != nil, roundTripDelay: delay, appleDesktop: desktop)
        }
        var cursorBeforeResize: (x: UInt16, y: UInt16, gate: DispatchSemaphore)?
    }

    enum AppleDesktop: Sendable {
        case blackholeMedia, silentMedia, lockedBeforeKey, slow5K, silentStandard, tiled, dct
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
            try serveApple(desktop, client: client, delay: script.roundTripDelay)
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
            name[6 + 2] = 0x20 // command 0x12, SetEncryption
            if apple == .tiled { name[6 + 3] = 0x04 } // command 29, virtual display
        }
        name.append(Data("Loopback Desktop".utf8))
        var packet = Data(apple == .slow5K ? [20, 0, 11, 64] : [0, 160, 0, apple == .dct ? 128 : 96])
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
    private func sendLoginWindow(_ locked: Bool, to client: Int32) throws {
        var update = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 81, 0, 18, 0, 5])
        update.append(Data(repeating: 0, count: 12))
        update.append(contentsOf: [0, 0, 0, locked ? 0x1c : 0x04])
        try send(update, to: client)
    }

    private func sendCursor(_ x: UInt16, _ y: UInt16, to client: Int32) throws {
        var update = Data([0, 0, 0, 1])
        withUnsafeBytes(of: x.bigEndian) { update.append(contentsOf: $0) }
        withUnsafeBytes(of: y.bigEndian) { update.append(contentsOf: $0) }
        update.append(contentsOf: [0, 0, 0, 0, 0, 0, 4, 76]) // Apple 1100
        try send(update, to: client)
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

    func serveApple(_ desktop: AppleDesktop, client: Int32, delay: TimeInterval) throws {
        let sessionKey = try authenticateMac(client, delay: delay)
        let flags = try receive(1, from: client)[0]
        recording.withLock { initializations.append(flags) }
        let media = [.blackholeMedia, .lockedBeforeKey, .silentMedia].contains(desktop)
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
        let udp = media ? try offerBlackhole(client, stream: stream) : nil
        defer { if let udp { Darwin.close(udp) } }
        var updates = 0
        while true {
            let size = try word(receive(2, from: client), at: 0)
            let message = try stream.decode(receive(Int(size), from: client))
            switch message.first {
            case 0x1c where media:
                recording.withLock { mediaAnswerReceived = true }
            case 29:
                let mode = AppleDisplayConfiguration.headerWireSize + AppleVirtualDisplay.fixedWireSize
                guard message.count >= mode + AppleVirtualDisplayMode.wireSize else { throw Fault.unexpectedInput }
                recording.withLock {
                    inputs.append(.resize(word(message, at: mode + 2), word(message, at: mode + 6)))
                }
            case 2 where !media:
                // Standard virtual-display release is itself encrypted. The
                // key update confirming it also travels under the current key.
                guard message.count >= 8, word(message, at: 6) == 1010,
                      message.suffix(16) == ClientMessage.appleMediaStreamRequest.serialize() else {
                    throw Fault.unexpectedInput
                }
                recording.withLock { releasedDisplay = true }
                try send(stream.frame(offer), to: client)
            case 2, 0x21, 0x0d: break
            case 9:
                guard message.count == 16 else { throw Fault.unexpectedInput }
                if !media { recording.withLock { autoUpdates += 1 } }
            case 3 where !media:
                guard message.count == 10 else { throw Fault.unexpectedInput }
                recording.withLock { encryptedRequests.append(message[1] == 1) }
                updates += 1
                switch (desktop, updates) {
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
                case (.dct, 1):
                    let tables = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 243, 0, 0, 0, 129, 2])
                    try send(stream.frame(tables + Data(repeating: 1, count: 128)), to: client)
                default: break
                }
            case 3 where media: break
            case 4:
                guard message.count.isMultiple(of: 8) else { throw Fault.unexpectedInput }
                for i in stride(from: 0, to: message.count, by: 8) {
                    guard message[i] == 4 else { throw Fault.unexpectedInput }
                    let key = (UInt32(word(message, at: i + 4)) << 16) | UInt32(word(message, at: i + 6))
                    recording.withLock { inputs.append(.key(message[i + 1] != 0, key)) }
                }
            default: throw Fault.unexpectedInput
            }
        }
    }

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

    func offerBlackhole(_ client: Int32, stream: Stream) throws -> Int32 {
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
            try send(stream.frame(offer), to: client)
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }
}
