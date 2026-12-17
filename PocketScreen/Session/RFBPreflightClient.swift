import Foundation
import Network
import RFBProtocol
import Synchronization

struct RFBSecurityOffer: Equatable, Sendable {
    let version: ProtocolVersion
    let types: [SecurityType]
    var retriedGreeting = false

    func policy(for preference: SecurityMethodPreference) throws -> VNCSecurityPolicy {
        let choices: [(SecurityType, VNCSecurityPolicy)] = switch preference {
        case .auto: [(.macAuthentication, .macAuthentication), (.apple30, .apple30), (.appleSRP, .appleSRP)]
        case .macAuth33: [(.macAuthentication, .macAuthentication)]
        case .ard30: [(.apple30, .apple30)]
        case .appleSRP36: [(.appleSRP, .appleSRP)]
        }
        guard let policy = choices.first(where: { types.contains($0.0) })?.1 else {
            throw SessionError.unsupportedSecurity
        }
        return policy
    }

    static func validate(username: String, password: String, policy: VNCSecurityPolicy) throws {
        if policy == .apple30 || policy == .macAuthentication,
           [username, password].contains(where: { $0.utf8.count > 63 || $0.utf8.contains(0) }) {
            throw SessionError.fixedCredentialField
        }
    }
}

struct RFBPreflightClient: Sendable {
    private final class Greeting: Sendable { let received = Mutex(false) }

    static let retryBackoff: Duration = .milliseconds(1250)

    func probe(_ endpoint: RouteEndpoint, deadline: ContinuousClock.Instant) async throws -> RFBSecurityOffer {
        let budget = ContinuousClock.now.duration(to: deadline)
        let greeting = Greeting()
        do {
            return try await probeOnce(endpoint, deadline: deadline, greeting: greeting)
        } catch let error as SessionError where endpoint.kind == .tailscale && !greeting.received.withLock({ $0 })
            && (error == .timeout || error == .unreachable) && budget > .zero {
            try await Task.sleep(for: Self.retryBackoff)
            var offer = try await probeOnce(endpoint, deadline: .now + budget, greeting: greeting)
            offer.retriedGreeting = true
            return offer
        }
    }

    private func probeOnce(
        _ endpoint: RouteEndpoint, deadline: ContinuousClock.Instant, greeting: Greeting
    ) async throws -> RFBSecurityOffer {
        try await ProbeSocket.run(endpoint.networkEndpoint, deadline: deadline) { connection, finish in
            let banners = [ProtocolVersion.apple, .v3_8, .v3_7].map { $0.wireBytes() }
            ProbeSocket.receive(ProtocolVersion.wireSize, on: connection, validPrefix: { prefix in
                banners.contains { $0.starts(with: prefix) }
            }) { result in
                do {
                    let bytes = try result.get()
                    guard let version = try? ProtocolVersion(data: bytes),
                          version == .apple || version == .v3_8 || version == .v3_7,
                          bytes == version.wireBytes() else {
                        throw SessionError.invalidBanner
                    }
                    greeting.received.withLock { $0 = true }
                    connection.send(content: version.wireBytes(), completion: .contentProcessed { error in
                        if let error {
                            finish(.failure(ProbeSocket.translate(error, on: connection)))
                            return
                        }
                        ProbeSocket.receive(1, on: connection) { result in
                            do {
                                guard let count = try result.get().first, count > 0 else {
                                    throw SessionError.unsupportedSecurity
                                }
                                ProbeSocket.receive(Int(count), on: connection) { types in
                                    finish(types.map {
                                        RFBSecurityOffer(version: version, types: $0.map(SecurityType.init(rawValue:)))
                                    })
                                }
                            } catch { finish(.failure(error)) }
                        }
                    })
                } catch { finish(.failure(error)) }
            }
        }
    }
}

enum ProbeSocket {
    static func run<Value: Sendable>(
        _ endpoint: NWEndpoint, deadline: ContinuousClock.Instant,
        onReady: @escaping @Sendable (NWConnection, @escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        let operation = Operation<Value>(endpoint)
        let value = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.start(deadline: deadline, onReady: onReady, continuation: continuation)
            }
        } onCancel: {
            operation.cancel()
        }
        withExtendedLifetime(operation) {}
        try Task.checkCancellation()
        return value
    }

    // Every mutable field and every completion is confined to the connection queue.
    private final class Operation<Value: Sendable>: @unchecked Sendable {
        private let connection: NWConnection
        private let queue = DispatchQueue(label: "PocketScreen.Probe")
        private var continuation: CheckedContinuation<Value, Error>?
        private var timer: DispatchSourceTimer?
        private var terminal: Result<Value, Error>?

        init(_ endpoint: NWEndpoint) {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
        }

        func start(
            deadline: ContinuousClock.Instant,
            onReady: @escaping @Sendable (NWConnection, @escaping @Sendable (Result<Value, Error>) -> Void) -> Void,
            continuation: CheckedContinuation<Value, Error>
        ) {
            queue.async { [weak self] in
                guard let self else { continuation.resume(throwing: CancellationError()); return }
                if let terminal = self.terminal {
                    continuation.resume(with: terminal)
                    return
                }
                self.continuation = continuation
                let budget = ContinuousClock.now.duration(to: deadline)
                guard budget > .zero else {
                    self.finish(.failure(SessionError.timeout))
                    return
                }
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                let parts = budget.components
                timer.schedule(deadline: .now() + Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
                timer.setEventHandler(handler: self.timeoutHandler())
                self.timer = timer
                timer.resume()
                self.connection.stateUpdateHandler = self.stateHandler(onReady: onReady)
                self.connection.start(queue: self.queue)
            }
        }

        private func timeoutHandler() -> @Sendable () -> Void {
            { [weak self] in
                guard let self else { return }
                let denied = self.connection.currentPath?.unsatisfiedReason == .localNetworkDenied
                self.finish(.failure(denied ? SessionError.permissionDenied : SessionError.timeout))
            }
        }

        private func stateHandler(
            onReady: @escaping @Sendable (NWConnection, @escaping @Sendable (Result<Value, Error>) -> Void) -> Void
        ) -> @Sendable (NWConnection.State) -> Void {
            { [weak self] state in
                guard let self, self.terminal == nil else { return }
                switch state {
                case .ready:
                    self.connection.stateUpdateHandler = nil
                    onReady(self.connection, self.resultHandler())
                case .failed(let error), .waiting(let error):
                    self.finish(.failure(translate(error, on: self.connection)))
                case .cancelled: self.finish(.failure(CancellationError()))
                default: break
                }
            }
        }

        private func resultHandler() -> @Sendable (Result<Value, Error>) -> Void {
            { [weak self] result in self?.finish(result) }
        }

        func cancel() { queue.async { self.finish(.failure(CancellationError())) } }

        private func finish(_ result: Result<Value, Error>) {
            dispatchPrecondition(condition: .onQueue(queue))
            guard terminal == nil else { return }
            terminal = result
            connection.stateUpdateHandler = nil
            timer?.cancel()
            timer = nil
            connection.cancel()
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    static func receive(
        _ length: Int, on connection: NWConnection, accumulated: Data = Data(),
        validPrefix: (@Sendable (Data) -> Bool)? = nil,
        completion: @escaping @Sendable (Result<Data, Error>) -> Void
    ) {
        let remaining = length - accumulated.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, complete, error in
            var bytes = accumulated
            if let data { bytes.append(data) }
            if validPrefix?(bytes) == false {
                completion(.failure(SessionError.invalidBanner))
            } else if bytes.count == length {
                completion(.success(bytes))
            } else if let error {
                completion(.failure(translate(error, on: connection)))
            } else if complete {
                completion(.failure(SessionError.unreachable))
            } else {
                receive(length, on: connection, accumulated: bytes, validPrefix: validPrefix, completion: completion)
            }
        }
    }

    static func translate(_ error: NWError, on connection: NWConnection) -> SessionError {
        if isLocalNetworkDenied(error) || connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            return .permissionDenied
        }
        switch error {
        case .posix(.ETIMEDOUT): return .timeout
        case .posix(.ECONNREFUSED): return .connectionRefused
        default: return .unreachable
        }
    }
}
