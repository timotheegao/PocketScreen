import Foundation
import Network
import RFBProtocol

struct RFBSecurityOffer: Equatable, Sendable {
    let version: ProtocolVersion
    let types: [SecurityType]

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
    func probe(_ endpoint: RouteEndpoint, deadline: ContinuousClock.Instant) async throws -> RFBSecurityOffer {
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
        try Task.checkCancellation()
        let budget = ContinuousClock.now.duration(to: deadline)
        guard budget > .zero else { throw SessionError.timeout }
        let connection = NWConnection(to: endpoint, using: .tcp)
        let queue = DispatchQueue(label: "PocketScreen.Probe")
        let stream = AsyncThrowingStream<Value, Error> { continuation in
            let finish: @Sendable (Result<Value, Error>) -> Void = { result in
                if case .success(let value) = result { continuation.yield(value) }
                continuation.finish(throwing: result.failure)
            }
            continuation.onTermination = { [weak connection] _ in connection?.cancel() }
            connection.stateUpdateHandler = { [weak connection] state in
                guard let connection else { return }
                switch state {
                case .ready: onReady(connection, finish)
                case .failed(let error), .waiting(let error):
                    finish(.failure(translate(error, on: connection)))
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            let parts = budget.components
            let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
            let timer = DispatchWorkItem { [weak connection] in
                let denied = connection?.currentPath?.unsatisfiedReason == .localNetworkDenied
                finish(.failure(denied ? SessionError.permissionDenied : SessionError.timeout))
            }
            queue.asyncAfter(deadline: .now() + seconds, execute: timer)
            connection.start(queue: queue)
        }
        defer {
            connection.cancel()
            connection.stateUpdateHandler = nil
        }
        var iterator = stream.makeAsyncIterator()
        let result = try await iterator.next()
        try Task.checkCancellation()
        guard let result else { throw SessionError.unreachable }
        return result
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

private extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
