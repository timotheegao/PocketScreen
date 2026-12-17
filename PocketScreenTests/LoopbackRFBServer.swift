import Darwin
import Foundation
import RFBProtocol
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
        var roundTripDelay: TimeInterval = 0
        var slow5KFrame = false
        var blackholeMedia = false
        var cursorBeforeResize: (x: UInt16, y: UInt16, gate: DispatchSemaphore)?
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
    var didClose: Bool { recording.withLock { clientClosed } }

    private func recordClosed() { recording.withLock { clientClosed = true } }

    private func serveNext(_ script: Script) throws {
        var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&pending, 1, 10_000) == 1 else { throw Fault.system(ETIMEDOUT) }
        let client = accept(listener, nil, nil)
        guard client >= 0 else { throw Fault.system(errno) }
        defer { Darwin.close(client) }
        recording.withLock { acceptedConnections += 1 }
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one)))
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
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

        guard try receive(1, from: client) == Data([script.blackholeMedia ? 2 : 1]) else {
            throw Fault.unexpectedInput
        }
        if script.blackholeMedia {
            try send(Data(0..<16), to: client)
            _ = try receive(16, from: client)
        }
        Thread.sleep(forTimeInterval: script.roundTripDelay)
        try send(Data(repeating: 0, count: 4), to: client)
        recording.withLock { authenticatedSessions += 1 }
        let clientInit = try receive(1, from: client)
        Thread.sleep(forTimeInterval: script.roundTripDelay)
        try serverInit(to: client, large: script.slow5KFrame)
        if script.blackholeMedia {
            guard clientInit == Data([0xc1]) else { throw Fault.unexpectedInput }
            try send(Data([0, 10, 0, 1, 0, 0, 0, 2, 0, 0, 0, 0]), to: client)
            _ = try receive(74, from: client)
            try send(Data([0, 3, 0, 1, 0]), to: client)
        }
        try readClientMessages(client, script: script)
    }

    private func serverInit(to client: Int32, large: Bool) throws {
        let name = Data("Loopback Desktop".utf8)
        var packet = Data(large ? [20, 0, 11, 64] : [0, 160, 0, 96])
        packet.append(contentsOf: [
            32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0
        ])
        packet.append(contentsOf: [0, 0, 0, UInt8(name.count)])
        packet.append(name)
        try send(packet, to: client)
    }

    private func sendSlow5KFrame(to client: Int32) throws {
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
        try send(header, to: client)
        let sizeInBytes = Int(size)
        for offset in stride(from: 0, to: sizeInBytes, by: 8192) {
            Thread.sleep(forTimeInterval: 0.25)
            try send(compressed.subdata(in: offset..<min(sizeInBytes, offset + 8192)), to: client)
        }
    }

    private func sendVideoOffer(to client: Int32) throws {
        var offer = Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 242])
        offer.append(contentsOf: [0, 10, 0, 1, 0, 1, 0, 0, 0, 0])
        // A separate UDP port per fixture. The client opens a real datagram
        // socket, while the fixture deliberately supplies no video packets.
        withUnsafeBytes(of: port.bigEndian) { offer.append(contentsOf: $0) }
        try send(offer, to: client)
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
        var standardEncodings = false
        var offeredVideo = false
        while true {
            let kind = try receive(1, from: client).first
            switch kind {
            case 0: _ = try receive(19, from: client)
            case 2:
                let header = try receive(3, from: client)
                let bytes = try receive(Int(word(header, at: 1)) * 4, from: client)
                if script.blackholeMedia {
                    let encodings = stride(from: 0, to: bytes.count, by: 4).map { index in
                        Int32(bitPattern: UInt32(word(bytes, at: index)) << 16 | UInt32(word(bytes, at: index + 2)))
                    }
                    recording.withLock { encodingLists.append(encodings) }
                    standardEncodings = encodings.first == 1011 && !encodings.contains(1010)
                }
            case 0x1c where script.blackholeMedia:
                let header = try receive(3, from: client)
                _ = try receive(Int(word(header, at: 1)), from: client)
                recording.withLock { mediaAnswerReceived = true }
            case 3:
                let request = try receive(9, from: client)
                requestedFrames += 1
                if script.blackholeMedia {
                    if !offeredVideo {
                        offeredVideo = true
                        try sendVideoOffer(to: client)
                    } else if standardEncodings && request[0] == 0 {
                        try sendFrame(to: client, resize: false, extendedDesktop: false)
                    }
                    continue
                }
                if script.slow5KFrame {
                    if requestedFrames == 1 { try sendSlow5KFrame(to: client) }
                    continue
                }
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
