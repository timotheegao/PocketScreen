import Network
import Observation

struct PathSnapshot: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case unknown, satisfied, requiresConnection, unsatisfied
    }

    var status: Status = .unknown
    var wifi = false
    var wired = false
    var cellular = false
    var isExpensive = false

    static let unknown = Self()
    var isCellularOnly: Bool { status == .satisfied && cellular && !wifi && !wired }
}

@MainActor
protocol NetworkPathProviding: AnyObject {
    var current: PathSnapshot { get }
}

@MainActor @Observable
final class NetworkPathSource: NetworkPathProviding {
    private(set) var current = PathSnapshot.unknown
    private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let status: PathSnapshot.Status = switch path.status {
            case .satisfied: .satisfied
            case .requiresConnection: .requiresConnection
            case .unsatisfied: .unsatisfied
            @unknown default: .unknown
            }
            let snapshot = PathSnapshot(status: status, wifi: path.usesInterfaceType(.wifi),
                                        wired: path.usesInterfaceType(.wiredEthernet),
                                        cellular: path.usesInterfaceType(.cellular), isExpensive: path.isExpensive)
            Task { @MainActor in self?.current = snapshot }
        }
        monitor.start(queue: DispatchQueue(label: "PocketScreen.NetworkPath"))
    }

    deinit { monitor.cancel() }
}
