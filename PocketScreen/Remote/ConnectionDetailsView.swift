import SwiftUI

struct ConnectionDetailsView: View {
    let client: any RemoteSessionClient
    let profile: MacProfile
    let saveModes: (ConnectionPerformanceMode, DisplaySizingMode) throws -> Void
    let fit: () -> Void
    let disconnect: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var metrics = PictureStatistics()
    @State private var performance: ConnectionPerformanceMode
    @State private var sizing: DisplaySizingMode
    @State private var message: String?
    @State private var needsSave = false
    @State private var showTechnicalDetails = false

    init(client: any RemoteSessionClient, profile: MacProfile,
         saveModes: @escaping (ConnectionPerformanceMode, DisplaySizingMode) throws -> Void,
         fit: @escaping () -> Void, disconnect: @escaping () -> Void) {
        self.client = client
        self.profile = profile
        self.saveModes = saveModes
        self.fit = fit
        self.disconnect = disconnect
        _performance = State(initialValue: client.performanceMode)
        _sizing = State(initialValue: client.displaySizingMode)
    }

    var body: some View {
        NavigationStack {
            Form {
                PictureStatisticsSection(client: client, metrics: metrics)
                Section {
                    Picker(String(localized: "Quality"), selection: $performance) {
                        ForEach(ConnectionPerformanceMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .accessibilityValue(performance.title)
                    .accessibilityIdentifier("details.performance")
                    Picker(String(localized: "Display Size"), selection: $sizing) {
                        ForEach(DisplaySizingMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .accessibilityValue(sizing.title)
                    .accessibilityIdentifier("details.sizing")
                    if performance != client.performanceMode || sizing != client.displaySizingMode || needsSave {
                        Button(String(localized: "Apply Settings"), action: apply)
                            .accessibilityIdentifier("details.apply")
                    }
                    if performance == .lowBandwidth {
                        Text(String(localized: "Uses less bandwidth for video. Text may soften during motion."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if client.canRetryHighPerformance, performance == client.performanceMode,
                       sizing == client.displaySizingMode, !needsSave {
                        Button(String(localized: "Retry Video")) {
                            if client.retryHighPerformance() { dismiss() }
                            else { message = String(localized: "Wait for your Mac to reconnect before applying these settings.") }
                        }
                        .accessibilityIdentifier("details.retryVideo")
                    }
                    if let message {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(String(localized: "Fit to Screen"), action: fit).accessibilityIdentifier("details.fit")
                } header: {
                    Text(String(localized: "Display Settings"))
                }
                Section {
                    Button(String(localized: "Optimize Unlocked Desktop")) {
                        client.confirmVisibleDesktop()
                        dismiss()
                    }
                    .disabled(!client.isInputReady || client.reportsLoginWindow == true)
                    .accessibilityIdentifier("details.confirmDesktop")
                } footer: {
                    Text(client.reportsLoginWindow == true
                         ? String(localized: "Unlock your Mac to adjust the display.")
                         : String(localized: "If the display hasn’t adjusted after unlocking, update it here."))
                }
                Section {
                    DisclosureGroup(String(localized: "Technical Details"), isExpanded: $showTechnicalDetails) {
                        PictureMetricsRows(metrics: metrics)
                        if let diagnostics = client.diagnostics {
                            LabeledContent(String(localized: "Address")) {
                                Text(diagnostics.endpoint.address)
                                    .font(.footnote.monospaced())
                                    .textSelection(.enabled)
                            }
                            LabeledContent(String(localized: "Screen Data Encryption"), value: diagnostics.encryption)
                        }
                    }
                    .accessibilityIdentifier("details.technical")
                } header: {
                    Text(profile.name)
                }
                Section { Button(String(localized: "Disconnect"), role: .destructive, action: disconnect) }
            }
            .pickerStyle(.navigationLink)
            .navigationTitle(String(localized: "Display & Connection"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "Done")) { dismiss() } } }
        }
        .iPadFormSheet()
        .task(id: scenePhase == .active ? client.attemptGeneration : nil) {
            if scenePhase == .active { await metrics.poll(client) }
        }
    }

    private func apply() {
        guard client.setModes(performance: performance, sizing: sizing) else {
            message = String(localized: "Wait for your Mac to reconnect before applying these settings.")
            return
        }
        do {
            try saveModes(performance, sizing)
            needsSave = false
            message = nil
        } catch {
            needsSave = true
            message = String(localized: "Display settings were applied. Try again to save them for this Mac.")
        }
    }
}

private struct PictureStatisticsSection: View {
    let client: any RemoteSessionClient
    let metrics: PictureStatistics

    var body: some View {
        Section {
            summaryRow(String(localized: "Quality Mode"), value: path?.pictureTitle ?? String(localized: "Waiting for Screen"), id: "picture")
            if let diagnostics = client.diagnostics {
                summaryRow(String(localized: "Connection Route"), value: diagnostics.endpoint.kind.connectionTitle, id: "route")
                if let type = diagnostics.securityType {
                    summaryRow(String(localized: "Sign-In Encryption"), value: loginEncryption(type), id: "login")
                }
            }
            summaryRow(String(localized: "Resolution"), value: resolution, id: "resolution")
        } header: {
            Text(String(localized: "Current Connection"))
        } footer: {
            if client.diagnostics?.endpoint.kind == .lan {
                Text(String(localized: "The screen comes directly from your Mac without using internet or relay traffic."))
            }
        }
    }

    private var path: RenderPath? { metrics.snapshot?.path ?? client.presentation.path }

    private func summaryRow(_ label: String, value: String, id: String) -> some View {
        LabeledContent(label) {
            Text(value)
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
        .accessibilityIdentifier("details.\(id)")
    }

    private var resolution: String {
        let size = metrics.snapshot?.region.size ?? client.presentation.region.size
        guard size.width > 0, size.height > 0 else { return "—" }
        return "\(Int(size.width)) × \(Int(size.height))"
    }

    private func loginEncryption(_ type: UInt8) -> String {
        switch type {
        case 33: SecurityMethodPreference.macAuth33.title
        case 30: SecurityMethodPreference.ard30.title
        case 36: SecurityMethodPreference.appleSRP36.title
        default: String(localized: "Other Method (Type \(String(type)))")
        }
    }
}

private struct PictureMetricsRows: View {
    let metrics: PictureStatistics

    var body: some View {
        LabeledContent(String(localized: "Frame Rate"), value: metric(metrics.framesPerSecond, unit: "fps"))
        LabeledContent(String(localized: "Bitrate"), value: metric(metrics.snapshot?.statistics?.transport.recentBitrateKbps, unit: "kb/s"))
        LabeledContent(String(localized: "Packet Loss"), value: metric(metrics.snapshot?.statistics?.transport.recentPacketLossPercent, unit: "%"))
        if let stats = metrics.snapshot?.statistics, metrics.snapshot?.path == .video {
            LabeledContent(String(localized: "Packet Gaps"), value: String(stats.lossGapsDetected))
            LabeledContent(String(localized: "Frames Dropped During Recovery"), value: String(stats.framesDroppedWhileGated))
        }
    }

    private func metric(_ value: Double?, unit: String) -> String {
        guard let value else { return "—" }
        let text = value.formatted(.number.precision(.fractionLength(0...1)))
        return unit == "%" ? text + unit : text + " " + unit
    }
}

extension RenderPath {
    var pictureTitle: String { self == .video ? String(localized: "High-Performance Video (HEVC)") : String(localized: "Standard Compatibility") }
    var capsuleTitle: String { self == .video ? String(localized: "High Performance") : String(localized: "Standard") }
}

@MainActor @Observable
private final class PictureStatistics {
    private(set) var snapshot: SessionSnapshot?
    private(set) var framesPerSecond: Double?

    func poll(_ client: any RemoteSessionClient) async {
        let generation = client.attemptGeneration
        snapshot = nil
        framesPerSecond = nil
        while !Task.isCancelled && generation == client.attemptGeneration {
            let next = await client.diagnosticSnapshot()
            guard !Task.isCancelled, generation == client.attemptGeneration else { return }
            framesPerSecond = updateRate(previous: snapshot, next: next)
            snapshot = next
            do { try await Task.sleep(for: .seconds(1)) }
            catch { return }
        }
    }

    private func updateRate(previous: SessionSnapshot?, next: SessionSnapshot?) -> Double? {
        guard let previous, let next, next.path == previous.path, let old = previous.statistics,
              let new = next.statistics else { return nil }
        let interval = new.capturedAt.timeIntervalSince(old.capturedAt)
        guard interval > 0, new.framesPresented >= old.framesPresented else { return nil }
        return Double(new.framesPresented - old.framesPresented) / interval
    }
}
