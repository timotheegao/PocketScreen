import Foundation
import Darwin
import OSLog
import RFBProtocol

/// Amortized-O(1) FIFO used between the socket read source and the transport
/// actor. `Array.removeFirst()` shifts every remaining element and made the old
/// queue progressively more expensive precisely when an RTP burst built a
/// backlog. This queue advances a head index and compacts only occasionally.
public struct PosixUDPDatagram: Sendable, Equatable {
    public let data: Data
    var origin: UDPOrigin?

    init(data: Data, arrivalNanos: UInt64, origin: UDPOrigin) {
        self.init(data: data, arrivalNanos: arrivalNanos)
        self.origin = origin
    }
    /// Monotonic timestamp captured as the datagram is drained from the socket.
    /// Keeping this with the bytes lets congestion control see userspace/actor
    /// queueing instead of mistaking delayed processing for network arrival.
    public let arrivalNanos: UInt64

    public init(data: Data, arrivalNanos: UInt64) {
        self.data = data
        self.arrivalNanos = arrivalNanos
    }
}

struct BoundedDatagramFIFO {
    private var storage: [PosixUDPDatagram] = []
    private var head = 0
    let capacity: Int

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    var count: Int { storage.count - head }
    var isEmpty: Bool { count == 0 }
    var first: PosixUDPDatagram? {
        head < storage.count ? storage[head] : nil
    }

    /// Appends datagrams in order and, if the hard memory bound is exceeded,
    /// drops the oldest entries. Returns the number dropped.
    mutating func append(contentsOf datagrams: [PosixUDPDatagram]) -> Int {
        guard !datagrams.isEmpty else { return 0 }
        storage.append(contentsOf: datagrams)
        let overflow = max(0, count - capacity)
        head += overflow
        compactIfNeeded()
        return overflow
    }

    mutating func popFirst() -> PosixUDPDatagram? {
        guard head < storage.count else { return nil }
        let value = storage[head]
        head += 1
        compactIfNeeded()
        return value
    }

    /// Removes up to `limit` datagrams without an actor/continuation round trip
    /// for every packet in a burst.
    mutating func popFirst(upTo limit: Int) -> [PosixUDPDatagram] {
        guard limit > 0, head < storage.count else { return [] }
        let end = min(storage.count, head + limit)
        let values = Array(storage[head..<end])
        head = end
        compactIfNeeded()
        return values
    }

    private mutating func compactIfNeeded() {
        guard head > 0 else { return }
        if head == storage.count {
            storage.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 4096 && head >= storage.count / 2 {
            storage.removeFirst(head)
            head = 0
        }
    }
}

enum PosixUDPAddressFamily: Sendable, Equatable {
    case ipv4
    case ipv6

    init?(numericHost: String) {
        var name = numericHost
        if name.hasPrefix("["), name.hasSuffix("]") {
            name = String(name.dropFirst().dropLast())
        }
        if let scope = name.firstIndex(of: "%") {
            name = String(name[..<scope])
        }

        var ipv4 = in_addr()
        if inet_pton(AF_INET, name, &ipv4) == 1 {
            self = .ipv4
            return
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, name, &ipv6) == 1 {
            self = .ipv6
            return
        }
        return nil
    }

    var systemValue: Int32 {
        switch self {
        case .ipv4: AF_INET
        case .ipv6: AF_INET6
        }
    }
}

/// Numeric endpoints only. A forwarder's source port can be ephemeral, but
/// a direct sender must match the resolved peer including port and IPv6 scope.
struct UDPOrigin: Sendable, Equatable {
    let address: sockaddr_storage
    let fd: Int32
    let generation: UInt64
    let timestamp: UInt64
    let kind: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.generation == rhs.generation && lhs.fd == rhs.fd && lhs.timestamp == rhs.timestamp
            && DatagramPeer(lhs.address) == DatagramPeer(rhs.address)
    }
}

private enum DatagramPeer: Equatable, Sendable {
    case ipv4(UInt32, UInt16)
    case ipv6(UInt128, UInt16, UInt32)

    init?(_ address: sockaddr_storage) {
        switch Int32(address.ss_family) {
        case AF_INET where address.ss_len == MemoryLayout<sockaddr_in>.size:
            let v4 = withUnsafeBytes(of: address) { $0.loadUnaligned(as: sockaddr_in.self) }
            self = .ipv4(UInt32(bigEndian: v4.sin_addr.s_addr), v4.sin_port)
        case AF_INET6 where address.ss_len == MemoryLayout<sockaddr_in6>.size:
            let v6 = withUnsafeBytes(of: address) { $0.loadUnaligned(as: sockaddr_in6.self) }
            let ip = withUnsafeBytes(of: v6.sin6_addr) { $0.loadUnaligned(as: UInt128.self) }
            self = .ipv6(UInt128(bigEndian: ip), v6.sin6_port, v6.sin6_scope_id)
        default:
            return nil
        }
    }

    var isLoopback: Bool {
        switch self {
        case .ipv4(let ip, _): ip == INADDR_LOOPBACK
        case .ipv6(let ip, _, _): ip == 1
        }
    }
}

/// A UDP channel backed directly by a POSIX socket.
///
/// The media transport requires a symmetric-port UDP socket configured as
/// follows:
///
/// ```
/// fd = socket(family, SOCK_DGRAM, 0)   // family follows the resolved peer
/// setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, 1)
/// setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, 1)
/// bind(fd, wildcard : port)
/// connect(fd, serverIP : port)     // except when accepting forwarded media
///                                 // via recvfrom + authenticated feedback
/// ```
///
/// The socket's address family is chosen from the resolved remote.
/// `TransportSession` normally supplies the exact numeric peer selected by
/// TCP, so a dual-stack Bonjour hostname cannot split TCP and UDP across
/// different families. Tailscale keeps its DNS endpoint identity but constrains
/// resolution to TCP's selected family. Other callers that supply a hostname
/// retain the historical IPv4-first resolution, with IPv6 used when it is the
/// only available family.
///
/// `Network.framework` (`NWListener`/`NWConnection`) does not reliably expose
/// `SO_REUSEPORT`, which this transport requires so the viewer can bind the
/// *same* UDP port the server already holds (this is what makes loopback and
/// symmetric-port RTP work). This actor uses the BSD socket API to satisfy
/// those transport requirements.
public actor PosixUDPChannel {

    #if DEBUG
    // Keep the fixture's TCP server private to loopback while exercising
    // real UDP routing to a different local interface on the simulator.
    @TaskLocal static var mediaPeerForTesting: String?
    #endif

    // MARK: - Properties

    private let requestedLocalPort: UInt16?
    private let remoteHost: String?
    private let remotePort: UInt16?
    private let remoteAddressFamily: PosixUDPAddressFamily?
    private let enableReusePort: Bool
    private let allowLoopbackForwarding: Bool
    private var sendDestination: sockaddr_storage?
    /// Set for a host-supplied connected socket; `start()` skips resolve,
    /// bind and connect.
    private let adoptedLabel: String?

    private var fd: Int32 = -1
    private var boundPort: UInt16?
    private var readSource: DispatchSourceRead?
    private var companion: DispatchSourceRead?
    private nonisolated(unsafe) var slot = MediaUDPSlot()
    private nonisolated(unsafe) var generation: UInt64 = 0
    private nonisolated(unsafe) var feedback: [Int: UDPOrigin] = [:]
    private nonisolated(unsafe) var lastRouteNanos: [Int: UInt64] = [:]
    private nonisolated(unsafe) var windows: [UInt64: MediaReplayWindow] = [:]
    private nonisolated(unsafe) var startNanos = DispatchTime.now().uptimeNanoseconds
    nonisolated var mediaSlot: MediaUDPSlot { stateLock.withLock { slot } }
    nonisolated var negotiatedPort: UInt16? { remotePort }

    nonisolated func beginMedia(_ value: UInt64, start: UInt64) {
        stateLock.withLock {
            startNanos = start
            guard value != generation else { return }
            if generation != 0 { slot.sources = MediaUDPSlot().sources }
            generation = value
            feedback.removeAll()
            lastRouteNanos.removeAll()
            windows.removeAll()
            slot.firstValidMs = nil
            slot.firstProtectedFeedbackMs = nil
        }
    }

    nonisolated func reject(_ origin: UDPOrigin?) {
        guard let origin else { return }
        stateLock.withLock { slot.sources[origin.kind]?.rejected += 1 }
    }

    /// Called only after stream-key and payload checks on TransportSession.
    nonisolated func authenticated(_ origin: UDPOrigin?, ssrc: UInt32, index: UInt32,
                                   stream: Int, rtp: Bool) -> Bool {
        guard let origin else { return false }
        return stateLock.withLock {
            guard !lockedClosed, generation == origin.generation else { return false }
            let key = UInt64(ssrc) | UInt64(stream) << 32 | (rtp ? 1 << 40 : 0)
            let result = windows[key, default: .init()].check(index, rtp: rtp)
            guard result != .replay else {
                slot.sources[origin.kind]?.replay += 1
                return false
            }
            slot.sources[origin.kind]?.valid += 1
            let now = DispatchTime.now().uptimeNanoseconds
            if slot.firstValidMs == nil { slot.firstValidMs = (now - startNanos) / 1_000_000 }
            if result == .advance, origin.timestamp > lastRouteNanos[stream, default: 0],
               now &- origin.timestamp < 1_000_000_000 {
                lastRouteNanos[stream] = origin.timestamp
                feedback[stream] = DatagramPeer(origin.address)?.isLoopback == true ? origin : nil
            }
            return true
        }
    }
    private let readQueue = DispatchQueue(label: "com.rootshell.vnc.udp.read", qos: .userInitiated)
    private nonisolated let log = VNCLogger(category: "PosixUDPChannel")

    // Datagram handoff state, guarded by `stateLock` (NOT actor-isolated: the
    // read source appends from `readQueue`, `receive()` consumes from the
    // actor). Ordering is required: the previous design spawned one
    // unstructured Task per drained batch to hop onto the actor, and Swift
    // gives NO FIFO guarantee between separately-created Tasks — under load,
    // batch N+1 regularly landed before batch N, reordering RTP packets inside
    // the client. Reordered video packets shred HEVC fragmentation units and
    // read as sequence gaps, i.e. macroblocks that worsen with system load.
    private enum ReceiveWaiter {
        case single(CheckedContinuation<PosixUDPDatagram, Error>)
        case batch(maxCount: Int, CheckedContinuation<[PosixUDPDatagram], Error>)
    }

    private let stateLock = NSLock()
    /// A stalled consumer degrades like a kernel buffer overflow, oldest dropped.
    private nonisolated(unsafe) var pendingDatagrams = BoundedDatagramFIFO(
        capacity: 8192)
    private nonisolated(unsafe) var receiveWaiters: [ReceiveWaiter] = []
    private nonisolated(unsafe) var lastBacklogLogNanos: UInt64 = 0
    private nonisolated(unsafe) var backlogHighWater = 0
    private nonisolated(unsafe) var publishedSinceBacklogLog = 0
    private nonisolated(unsafe) var droppedSinceBacklogLog = 0
    private nonisolated(unsafe) var lockedClosed = false
    private nonisolated(unsafe) var ingress = (peer: UInt64(0), loopback: UInt64(0))
    private var lastSendNanos: UInt64?
    private var closed = false

    // MARK: - Init

    /// Create a POSIX UDP channel.
    ///
    /// - Parameters:
    ///   - localPort: Local port to bind (INADDR_ANY). `nil`/`0` lets the OS choose.
    ///   - remoteHost: If provided, `connect()` the socket to this host so it only
    ///     receives datagrams from (and `send`s to) that peer.
    ///   - remotePort: Remote port to connect to. Native uses the same value as
    ///     `localPort` (symmetric RTP).
    ///   - enableReusePort: Set `SO_REUSEADDR`/`SO_REUSEPORT` before bind. Required
    ///     to bind a port the server already holds (loopback / symmetric port).
    public init(
        localPort: UInt16?,
        remoteHost: String? = nil,
        remotePort: UInt16? = nil,
        enableReusePort: Bool = true
    ) {
        self.requestedLocalPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.remoteAddressFamily = nil
        self.allowLoopbackForwarding = false
        self.enableReusePort = enableReusePort
        self.adoptedLabel = nil
    }

    init(
        localPort: UInt16?,
        remoteHost: String?,
        remotePort: UInt16?,
        remoteAddressFamily: PosixUDPAddressFamily?,
        allowLoopbackForwarding: Bool = false,
        enableReusePort: Bool
    ) {
        self.requestedLocalPort = localPort
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.remoteAddressFamily = remoteAddressFamily
        self.allowLoopbackForwarding = allowLoopbackForwarding
        self.enableReusePort = enableReusePort
        self.adoptedLabel = nil
    }

    /// Wrap a connected datagram socket of any family, such as one end of an
    /// AF_UNIX socketpair. The channel owns `fd` and closes it.
    public init(adoptingConnectedDescriptor fd: Int32, label: String) {
        self.requestedLocalPort = nil
        self.remoteHost = nil
        self.remotePort = nil
        self.remoteAddressFamily = nil
        self.allowLoopbackForwarding = false
        self.enableReusePort = false
        self.adoptedLabel = label
        self.fd = fd
    }

    // MARK: - Lifecycle

    public func start() async throws {
        guard !closed, readSource == nil else {
            throw VNCProtocolError.protocolViolation("UDP channel has already started or closed")
        }
        if let adoptedLabel {
            guard fd >= 0, !closed else {
                throw VNCProtocolError.ioError("UDP adopted descriptor for \(adoptedLabel) is closed")
            }
            configureReceiveBuffer()
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
            readSource = startReadSource(fd)
            log.info("POSIX UDP started on adopted descriptor for \(adoptedLabel)")
            return
        }
        // Resolve the remote first (when connecting) so socket, bind, and
        // connect all use the peer's address family.
        var remoteStorage: sockaddr_storage?
        if let remoteHost, let remotePort {
            #if DEBUG
            let remoteHost = Self.mediaPeerForTesting ?? remoteHost
            #endif
            guard var storage = Self.resolveHost(
                remoteHost,
                requiredFamily: remoteAddressFamily) else {
                throw VNCProtocolError.ioError("UDP connect: cannot resolve remote host \(remoteHost)")
            }
            Self.setPort(remotePort, in: &storage)
            remoteStorage = storage
        }
        let family = remoteStorage.map { Int32($0.ss_family) } ?? AF_INET

        stateLock.withLock { slot.family = family == AF_INET ? 4 : 6 }
        let sock = socket(family, SOCK_DGRAM, 0)
        guard sock >= 0 else {
            throw VNCProtocolError.ioError("UDP socket() failed: \(errnoString())")
        }
        fd = sock
        if family == AF_INET6, allowLoopbackForwarding, !Self.ipv6Only(sock) {
            closeFD()
            throw VNCProtocolError.ioError("UDP IPv6 only failed")
        }
        configureSocketOptions(sock)

        // Apple's HEVC media bursts hard; the default receive buffer holds only
        // tens of milliseconds, so processing bursts drop packets and shred
        // large keyframes. Request a much larger buffer (macOS may cap it).
        configureReceiveBuffer()

        // bind(wildcard : localPort) in the peer's family
        let bindResult: Int32
        if family == AF_INET6 {
            var localAddr = sockaddr_in6()
            localAddr.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            localAddr.sin6_family = sa_family_t(AF_INET6)
            localAddr.sin6_port = (requestedLocalPort ?? 0).bigEndian
            localAddr.sin6_addr = in6addr_any
            bindResult = withUnsafePointer(to: &localAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        } else {
            var localAddr = sockaddr_in()
            localAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            localAddr.sin_family = sa_family_t(AF_INET)
            localAddr.sin_port = (requestedLocalPort ?? 0).bigEndian
            localAddr.sin_addr = in_addr(s_addr: INADDR_ANY)
            bindResult = withUnsafePointer(to: &localAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard bindResult == 0 else {
            let code = errno
            let err = errnoString()
            let requested = requestedLocalPort ?? 0
            log.logger.error("Media UDP bind requested=\(requested) failed errno=\(code)")
            closeFD()
            throw VNCProtocolError.ioError("UDP bind(:\(requestedLocalPort ?? 0)) failed: \(err)")
        }

        // Darwin connect() pins the interface and filters loopback before
        // recv(). Keep this socket wildcard for Tailscale forwarders. Never
        // learn a send destination until authentication and replay checks pass.
        if allowLoopbackForwarding, let remoteStorage,
           let peer = DatagramPeer(remoteStorage), !peer.isLoopback {
            sendDestination = remoteStorage
        } else if var remoteAddr = remoteStorage, let remoteHost, let remotePort {
            let addrLen = socklen_t(remoteAddr.ss_len)
            let connectResult = withUnsafePointer(to: &remoteAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    connect(fd, sa, addrLen)
                }
            }
            guard connectResult == 0 else {
                let err = errnoString()
                closeFD()
                throw VNCProtocolError.ioError("UDP connect(\(remoteHost):\(remotePort)) failed: \(err)")
            }
        }

        // Resolve the actually-bound local port.
        var boundAddr = sockaddr_storage()
        var boundLen = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &boundLen)
            }
        }
        if nameResult == 0, let port = Self.port(of: boundAddr) {
            boundPort = port
        } else {
            boundPort = requestedLocalPort
        }

        // Non-blocking + dispatch read source.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
        stateLock.withLock { slot.bound = true }
        readSource = startReadSource(fd)
        if sendDestination != nil, let boundPort {
            startCompanion(port: boundPort, ipv6: family == AF_INET)
        }

        let requested = requestedLocalPort ?? 0
        let actual = boundPort ?? 0
        let forwarding = sendDestination != nil
        log.logger.notice("Media UDP bind requested=\(requested) actual=\(actual) forwarding=\(forwarding)")
    }

    /// Receive the next datagram (payload only, after peer filtering).
    /// Datagrams are delivered in exact socket-drain order.
    public func receive() async throws -> Data {
        try await receiveDatagram().data
    }

    /// Receive bytes together with their socket-drain time. The timestamp is
    /// required by the media congestion controller; `receive()` remains as the
    /// compatibility convenience for callers that need only bytes.
    public func receiveDatagram() async throws -> PosixUDPDatagram {
        try await withCheckedThrowingContinuation { continuation in
            stateLock.lock()
            if let datagram = pendingDatagrams.popFirst() {
                stateLock.unlock()
                continuation.resume(returning: datagram)
            } else if lockedClosed {
                stateLock.unlock()
                continuation.resume(throwing: VNCProtocolError.connectionClosed)
            } else {
                receiveWaiters.append(.single(continuation))
                stateLock.unlock()
            }
        }
    }

    /// Receive one ordered socket burst in a single lock acquisition. Large
    /// compound HEVC pictures contain hundreds of RTP packets, and crossing
    /// Swift actor boundaries per datagram allowed the userspace FIFO to
    /// overflow under GUI load.
    public func receiveDatagramBatch(maxCount: Int = 512) async throws -> [PosixUDPDatagram] {
        let limit = max(1, maxCount)
        return try await withCheckedThrowingContinuation { continuation in
            stateLock.lock()
            if !pendingDatagrams.isEmpty {
                let batch = pendingDatagrams.popFirst(upTo: limit)
                stateLock.unlock()
                continuation.resume(returning: batch)
            } else if lockedClosed {
                stateLock.unlock()
                continuation.resume(throwing: VNCProtocolError.connectionClosed)
            } else {
                receiveWaiters.append(.batch(maxCount: limit, continuation))
                stateLock.unlock()
            }
        }
    }

    /// Initial NAT opening and idle keepalives always target the negotiated peer.
    public func send(_ data: Data) async throws {
        try transmit(data, stream: nil, epoch: nil)
    }

    func sendFeedback(_ data: Data, stream: Int, generation: UInt64) throws {
        try transmit(data, stream: stream, epoch: generation)
    }

    private func transmit(_ data: Data, stream: Int?, epoch: UInt64?) throws {
        guard fd >= 0 else {
            throw VNCProtocolError.protocolViolation("UDP channel is not open")
        }
        // Generation retirement and the nonblocking send form one critical
        // section. An old task cannot target a replacement forwarder.
        stateLock.lock()
        defer { stateLock.unlock() }
        guard epoch == nil || epoch == generation else { throw CancellationError() }
        // Freshness is checked when learning a route. A static desktop may
        // stop sending RTP for much longer than a feedback interval.
        func sendPacket(to target: UDPOrigin?) -> Int {
            let sent = data.withUnsafeBytes { raw in
                if let destination = target?.address ?? sendDestination {
                    return withUnsafePointer(to: destination) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.sendto(target?.fd ?? fd, raw.baseAddress, raw.count, 0, $0, socklen_t(destination.ss_len))
                        }
                    }
                }
                return Darwin.send(fd, raw.baseAddress, raw.count, 0)
            }
            if slot.firstSendErrno == nil { slot.firstSendErrno = sent < 0 ? errno : 0 }
            if sent < 0 { slot.sendErrors += 1 }
            return sent
        }
        let sent: Int
        if let stream, let route = feedback[stream],
           route.fd == fd || UInt(route.fd) == companion?.handle {
            let result = sendPacket(to: route)
            if result < 0 {
                feedback[stream] = nil
                sent = sendPacket(to: nil)
            } else {
                sent = result
            }
        } else {
            sent = sendPacket(to: nil)
        }
        if sent >= 0, stream != nil, slot.firstProtectedFeedbackMs == nil {
            slot.firstProtectedFeedbackMs = (DispatchTime.now().uptimeNanoseconds - startNanos) / 1_000_000
        }
        if sent < 0 {
            throw VNCProtocolError.ioError("UDP send failed: \(errnoString())")
        }
        lastSendNanos = DispatchTime.now().uptimeNanoseconds
    }

    /// Raw socket activity, including packets that may fail authentication.
    public var hasReceivedDatagram: Bool {
        let counts = ingressCounts
        return counts.peer != 0 || counts.loopback != 0
    }

    nonisolated var ingressCounts: (peer: UInt64, loopback: UInt64) {
        stateLock.withLock { ingress }
    }

    /// Test hook: receivers currently parked waiting for a datagram, so a test
    /// can order its waiters by observing registration instead of sleeping.
    nonisolated var receiveWaiterCountForTesting: Int {
        stateLock.withLock { receiveWaiters.count }
    }

    /// Nanoseconds since the last successful send, or nil before the first.
    public var nanosecondsSinceLastSend: UInt64? {
        lastSendNanos.map { DispatchTime.now().uptimeNanoseconds &- $0 }
    }

    public func close() {
        guard !closed else { return }
        closed = true
        companion?.cancel()
        companion = nil
        log.info("Closing POSIX UDP channel")
        if let readSource {
            // The cancel handler owns the fd until any active drain returns.
            fd = -1
            readSource.cancel()
            self.readSource = nil
        } else {
            closeFD()
        }

        stateLock.lock()
        lockedClosed = true
        let waiters = receiveWaiters
        let counts = ingress
        receiveWaiters.removeAll()
        stateLock.unlock()
        if let boundPort {
            log.logger.notice("Media UDP closed local=\(boundPort) peer=\(counts.peer) loopback=\(counts.loopback)")
        }
        for waiter in waiters {
            switch waiter {
            case .single(let cont):
                cont.resume(throwing: VNCProtocolError.connectionClosed)
            case .batch(_, let cont):
                cont.resume(throwing: VNCProtocolError.connectionClosed)
            }
        }
    }

    /// The local port this channel is bound to (after `start`).
    public var localPort: UInt16? { boundPort }

    // MARK: - Private

    /// Persistent 64 KB receive scratch buffer owned exclusively by `readQueue`
    /// so every readable event does not zero-initialize a fresh `[UInt8]`.
    private final class ReadScratchBuffer: @unchecked Sendable {
        let pointer: UnsafeMutableRawPointer
        let capacity: Int

        init(capacity: Int = 65_536) {
            self.capacity = capacity
            self.pointer = UnsafeMutableRawPointer.allocate(
                byteCount: capacity,
                alignment: 16)
        }

        deinit {
            pointer.deallocate()
        }
    }

    private func configureSocketOptions(_ socket: Int32) {
        func enable(_ option: Int32) {
            var value: Int32 = 1
            _ = setsockopt(socket, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<Int32>.size))
        }
        enable(SO_NOSIGPIPE)
        if enableReusePort {
            enable(SO_REUSEADDR)
            enable(SO_REUSEPORT)
        }
    }

    /// Darwin can reject an oversized request outright. Keep the largest
    /// accepted size and never shrink a host-supplied socket's existing buffer.
    private func configureReceiveBuffer() {
        func currentSize() -> Int32 {
            var bytes: Int32 = 0
            var length = socklen_t(MemoryLayout.size(ofValue: bytes))
            return getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bytes, &length) == 0 ? bytes : 0
        }
        let original = currentSize()
        var requested: Int32 = 8 * 1024 * 1024
        while requested > original && requested >= 128 * 1024 {
            if setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &requested, socklen_t(MemoryLayout<Int32>.size)) == 0 {
                break
            }
            requested /= 2
        }
        let actual = currentSize()
        log.info("POSIX UDP SO_RCVBUF=\(actual) original=\(original)")
    }

    private static func ipv6Only(_ socket: Int32) -> Bool {
        var yes: Int32 = 1
        return setsockopt(socket, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size)) == 0
    }

    private func startCompanion(port: UInt16, ipv6: Bool) {
        stateLock.withLock { slot.companionFamily = ipv6 ? 6 : 4 }
        guard var address = Self.resolveHost(ipv6 ? "::1" : "127.0.0.1") else { return }
        Self.setPort(port, in: &address)
        let sock = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return }
        configureSocketOptions(sock)
        let length = socklen_t(address.ss_len)
        guard (!ipv6 || Self.ipv6Only(sock)), withUnsafePointer(to: address, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, length) == 0 }
        }) else {
            Darwin.close(sock)
            return
        }
        var size: Int32 = 8 * 1024 * 1024
        while size >= 256 * 1024 {
            if setsockopt(sock, SOL_SOCKET, SO_RCVBUF, &size, 4) == 0 { break }
            size /= 2
        }
        _ = fcntl(sock, F_SETFL, fcntl(sock, F_GETFL, 0) | O_NONBLOCK)
        stateLock.withLock { slot.companionBound = true }
        companion = startReadSource(sock)
    }

    private func startReadSource(_ capturedFD: Int32) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: capturedFD, queue: readQueue)
        let directPeer = sendDestination.flatMap(DatagramPeer.init)
        let scratch = ReadScratchBuffer()
        source.setCancelHandler { Darwin.close(capturedFD) }
        source.setEventHandler { [weak self] in
            // Drain the socket as fast as possible into a batch (a Task per
            // datagram was slow enough that the kernel buffer overflowed even
            // on loopback), then publish the batch under the state lock, still
            // on this serial read queue — NEVER via a spawned Task, which has
            // no FIFO guarantee and reordered batches under load.
            var batch: [PosixUDPDatagram] = []
            batch.reserveCapacity(64)
            var lastArrivalNanos: UInt64 = 0
            // Publish while draining a long keyframe, even when the socket
            // never becomes empty. Return periodically to service cancellation.
            var loopbackCount = 0
            var sender = sockaddr_storage()
            for _ in 0..<512 {
                var kind = "direct"
                let n: Int
                if let directPeer {
                    var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
                    n = withUnsafeMutablePointer(to: &sender) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.recvfrom(capturedFD, scratch.pointer, scratch.capacity, MSG_DONTWAIT, $0, &length)
                        }
                    }
                    if n > 0 {
                        guard let source = DatagramPeer(sender) else { continue }
                        if source != directPeer {
                            guard source.isLoopback, Self.port(of: sender) != 0 else {
                                self?.countFiltered()
                                continue
                            }
                            kind = Int32(sender.ss_family) == AF_INET ? "v4-loop" : "v6-loop"
                            loopbackCount += 1
                        }
                    }
                } else {
                    n = recv(capturedFD, scratch.pointer, scratch.capacity, MSG_DONTWAIT)
                }
                if n > 0 {
                    // Preserve per-datagram arrival timestamps so probe-train
                    // bandwidth estimation never sees zero elapsed duration.
                    let arrivalNanos = DispatchTime.now().uptimeNanoseconds
                    lastArrivalNanos = arrivalNanos
                    batch.append(PosixUDPDatagram(
                        data: Data(bytes: scratch.pointer, count: n),
                        arrivalNanos: arrivalNanos,
                        origin: UDPOrigin(address: sender, fd: capturedFD,
                                          generation: self?.currentGeneration ?? 0,
                                          timestamp: arrivalNanos, kind: kind)))
                    if batch.count == 64 {
                        self?.publishBatchInOrder(batch, loopbackCount: loopbackCount, nowNanos: lastArrivalNanos)
                        batch.removeAll(keepingCapacity: true)
                        loopbackCount = 0
                    }
                } else if n < 0 && errno != EINTR {
                    break
                }
            }
            if !batch.isEmpty {
                self?.publishBatchInOrder(batch, loopbackCount: loopbackCount, nowNanos: lastArrivalNanos)
            }
        }
        source.resume()
        return source
    }

    private nonisolated var currentGeneration: UInt64 { stateLock.withLock { generation } }

    nonisolated func countReflection() {
        stateLock.withLock { slot.sources["direct"]?.filtered += 1 }
    }

    private nonisolated func countFiltered() {
        stateLock.withLock {
            slot.sources["direct"]?.raw += 1
            slot.sources["direct"]?.filtered += 1
        }
    }

    /// Append a drained batch and satisfy waiting `receive()` /
    /// `receiveDatagramBatch()` calls in strict FIFO order, all under the state
    /// lock so socket-drain order is exactly delivery order.
    /// `nonisolated` — runs on the serial read queue, not the actor.
    private nonisolated func publishBatchInOrder(
        _ batch: [PosixUDPDatagram],
        loopbackCount: Int,
        nowNanos: UInt64
    ) {
        enum PendingResume {
            case single(CheckedContinuation<PosixUDPDatagram, Error>, PosixUDPDatagram)
            case batch(CheckedContinuation<[PosixUDPDatagram], Error>, [PosixUDPDatagram])
        }

        stateLock.lock()
        guard !lockedClosed else { stateLock.unlock(); return }
        for packet in batch {
            if let origin = packet.origin { slot.sources[origin.kind]?.raw += 1 }
        }
        ingress.peer &+= UInt64(batch.count - loopbackCount)
        ingress.loopback &+= UInt64(loopbackCount)

        // Zero-copy fast path: when no datagrams are queued and the oldest
        // waiter is a batch waiter large enough for the entire burst, hand off
        // the array directly without touching the ring buffer.
        if pendingDatagrams.isEmpty,
           let firstWaiter = receiveWaiters.first,
           case .batch(let maxCount, let cont) = firstWaiter,
           batch.count <= maxCount {
            receiveWaiters.removeFirst()
            publishedSinceBacklogLog += batch.count
            stateLock.unlock()
            cont.resume(returning: batch)
            return
        }

        let dropped = pendingDatagrams.append(contentsOf: batch)
        let queuedBeforeDelivery = pendingDatagrams.count
        backlogHighWater = max(backlogHighWater, queuedBeforeDelivery)
        publishedSinceBacklogLog += batch.count
        droppedSinceBacklogLog += dropped
        let now = nowNanos
        var resumes: [PendingResume] = []
        while !receiveWaiters.isEmpty, !pendingDatagrams.isEmpty {
            switch receiveWaiters.removeFirst() {
            case .single(let cont):
                if let datagram = pendingDatagrams.popFirst() {
                    resumes.append(.single(cont, datagram))
                }
            case .batch(let maxCount, let cont):
                let drained = pendingDatagrams.popFirst(upTo: maxCount)
                resumes.append(.batch(cont, drained))
            }
        }
        let queued = pendingDatagrams.count
        let oldestDelayMilliseconds = pendingDatagrams.first.map {
            now >= $0.arrivalNanos ? (now - $0.arrivalNanos) / 1_000_000 : 0
        } ?? 0
        let shouldLogBacklog = (queued >= 512 || droppedSinceBacklogLog > 0)
            && (lastBacklogLogNanos == 0 || now &- lastBacklogLogNanos >= 1_000_000_000)
        let diagnosticHighWater = backlogHighWater
        let diagnosticPublished = publishedSinceBacklogLog
        let diagnosticDropped = droppedSinceBacklogLog
        if shouldLogBacklog {
            lastBacklogLogNanos = now
            backlogHighWater = queued
            publishedSinceBacklogLog = 0
            droppedSinceBacklogLog = 0
        }
        stateLock.unlock()
        if dropped > 0 {
            log.error("UDP userspace receive queue overflow; dropped \(dropped) oldest datagrams "
                + "queued=\(queued) highWater=\(diagnosticHighWater) oldest=\(oldestDelayMilliseconds)ms")
        }
        if shouldLogBacklog {
            log.warning("UDP userspace receive backlog queued=\(queued) "
                + "highWater=\(diagnosticHighWater) oldest=\(oldestDelayMilliseconds)ms "
                + "published=\(diagnosticPublished) dropped=\(diagnosticDropped)")
        }
        for resume in resumes {
            switch resume {
            case .single(let cont, let datagram):
                cont.resume(returning: datagram)
            case .batch(let cont, let drained):
                cont.resume(returning: drained)
            }
        }
    }

    private func closeFD() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private nonisolated func errnoString() -> String {
        String(cString: strerror(errno))
    }

    /// Resolve a host (numeric IPv4/IPv6 literal — brackets and scope IDs
    /// accepted — or a hostname) to a socket address. A required family keeps
    /// DNS resolution aligned with TCP. Otherwise IPv4 is preferred when a host
    /// resolves to both families, with IPv6 used when it is the only family.
    private static func resolveHost(
        _ host: String,
        requiredFamily: PosixUDPAddressFamily? = nil
    ) -> sockaddr_storage? {
        var name = host
        if name.hasPrefix("["), name.hasSuffix("]") {
            name = String(name.dropFirst().dropLast())
        }
        var hints = addrinfo()
        hints.ai_family = requiredFamily?.systemValue ?? AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &result) == 0 else { return nil }
        defer { freeaddrinfo(result) }

        var v6Fallback: sockaddr_storage?
        var node = result
        while let info = node?.pointee {
            if let sa = info.ai_addr {
                var storage = sockaddr_storage()
                let length = min(Int(info.ai_addrlen), MemoryLayout<sockaddr_storage>.size)
                withUnsafeMutableBytes(of: &storage) { dest in
                    dest.copyMemory(
                        from: UnsafeRawBufferPointer(start: sa, count: length))
                }
                if info.ai_family == AF_INET { return storage }
                if info.ai_family == AF_INET6, v6Fallback == nil { v6Fallback = storage }
            }
            node = info.ai_next
        }
        return v6Fallback
    }

    private static func setPort(_ port: UInt16, in storage: inout sockaddr_storage) {
        withUnsafeMutablePointer(to: &storage) { ptr in
            switch Int32(ptr.pointee.ss_family) {
            case AF_INET:
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_port = port.bigEndian
                }
            case AF_INET6:
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    $0.pointee.sin6_port = port.bigEndian
                }
            default:
                break
            }
        }
    }

    private static func port(of storage: sockaddr_storage) -> UInt16? {
        var copy = storage
        return withUnsafeMutablePointer(to: &copy) { ptr -> UInt16? in
            switch Int32(ptr.pointee.ss_family) {
            case AF_INET:
                return ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin_port)
                }
            case AF_INET6:
                return ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    UInt16(bigEndian: $0.pointee.sin6_port)
                }
            default:
                return nil
            }
        }
    }
}
