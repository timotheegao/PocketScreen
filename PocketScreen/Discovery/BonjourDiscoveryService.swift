import Network
import Observation

@MainActor @Observable
final class BonjourDiscoveryService {
    enum Status { case searching, ready, permissionDenied, unavailable }
    private(set) var services: [BonjourServiceIdentity]
    private(set) var status: Status
    private var browser: NWBrowser?
    private let isFixture: Bool

    init(fixture: [BonjourServiceIdentity]? = nil) {
        services = fixture ?? []
        status = fixture == nil ? .searching : .ready
        isFixture = fixture != nil
    }

    func start() {
        guard browser == nil, !isFixture else { return }
        status = .searching
        let browser = NWBrowser(for: .bonjour(type: "_rfb._tcp", domain: nil), using: .tcp)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .ready: self.status = .ready
                case .failed(let error), .waiting(let error):
                    self.status = isLocalNetworkDenied(error) ? .permissionDenied : .unavailable
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            let services = Set(results.compactMap { result -> BonjourServiceIdentity? in
                guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                return BonjourServiceIdentity(name: name, type: type, domain: domain)
            }).sorted {
                if $0.name == $1.name { return $0.domain < $1.domain }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            Task { @MainActor in
                guard let self, let browser, self.browser === browser else { return }
                self.services = services
            }
        }
        browser.start(queue: .main)
    }

    func stop() {
        browser?.cancel()
        browser = nil
        if !isFixture { services = [] }
    }
}

func isLocalNetworkDenied(_ error: NWError) -> Bool {
    error == .dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied)) || error == .posix(.EPERM)
        || error == .posix(.EACCES)
}
