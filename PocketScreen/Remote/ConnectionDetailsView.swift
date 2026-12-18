import SwiftUI

struct ConnectionDetailsView: View {
    let client: any RemoteSessionClient
    let profile: MacProfile
    let savePreferences: (SessionPreferences) throws -> Void
    let fit: () -> Void
    let disconnect: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var metrics = PictureStatistics()
    @State private var performance: ConnectionPerformanceMode
    @State private var sizing: DisplaySizingMode
    @State private var bandwidth: BandwidthPreference
    @State private var message: String?
    @State private var needsSave = false
    @State private var showTechnicalDetails = false

    init(client: any RemoteSessionClient, profile: MacProfile,
         savePreferences: @escaping (SessionPreferences) throws -> Void,
         fit: @escaping () -> Void, disconnect: @escaping () -> Void) {
        self.client = client
        self.profile = profile
        self.savePreferences = savePreferences
        self.fit = fit
        self.disconnect = disconnect
        _performance = State(initialValue: client.performanceMode)
        _sizing = State(initialValue: client.displaySizingMode)
        _bandwidth = State(initialValue: client.preferences.bandwidthPreference)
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
                    Picker(String(localized: "Video Bitrate"), selection: $bandwidth) {
                        ForEach(BandwidthPreference.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .accessibilityIdentifier("details.bitrate")
                    LabeledContent(String(localized: "Requested Bitrate"), value: client.mediaStatus.resolved.title)
                    LabeledContent(String(localized: "Current Video Profile"), value: client.mediaStatus.active?.title ?? "—")
                        .accessibilityIdentifier("details.bitrateActive")
                    if performance != client.performanceMode || sizing != client.displaySizingMode
                        || bandwidth != client.preferences.bandwidthPreference {
                        Button(String(localized: "Apply Settings"), action: apply)
                            .disabled(client.state != .connected)
                            .accessibilityIdentifier("details.apply")
                    }
                    if needsSave { Button(String(localized: "Try Saving Again"), action: persist) }
                    if client.performanceMode == .autoHighPerformance && client.presentation.path == .standard
                        && !client.lockSignal.isLocked {
                        if client.mediaStatus.udpUnreachable {
                            Text("Media is unreachable. Using Standard temporarily without Mac audio.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Button(String(localized: "Retry High Performance")) { client.retryHighPerformance() }
                            .disabled(!client.isInputReady)
                    }
                    if let message {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button(String(localized: "Fit to Screen"), action: fit).accessibilityIdentifier("details.fit")
                } header: {
                    Text(String(localized: "Display Settings"))
                } footer: {
                    if client.displaySizingMode == .physical,
                       client.framebufferSize.width * client.framebufferSize.height > CGFloat(MediaPolicy.fullProfilePixelBudget) {
                        Text("macOS may limit physical 5K displays to 30 fps. Match Window offers 2× Retina at up to 60 fps in High Performance with Full bitrate. In Standard, Data Saver (Constrained) uses 1× for Match Window and can halve each dimension on a single physical display.")
                            .accessibilityIdentifier("details.largeDisplay")
                    }
                }
                Section {
                    Toggle(String(localized: "Play Mac Audio"), isOn: immediate(\.playRemoteAudio))
                        .accessibilityIdentifier("details.audio")
                    LabeledContent(String(localized: "Mac Audio"), value: client.audioState.title)
                    if client.audioState == .needsResume {
                        Button(String(localized: "Resume Mac Audio")) { client.resumeRemoteAudio() }
                    }
                } footer: {
                    Text("Mac audio plays even in Silent Mode and can mix with other apps.")
                }
                Section {
                    Toggle(String(localized: "Automatically Receive Mac Clipboard"), isOn: immediate(\.autoReceiveClipboard))
                        .accessibilityIdentifier("details.clipboard")
                    if !client.clipboard.automaticAvailable { Text("Manual Clipboard Only").foregroundStyle(.secondary) }
                } footer: {
                    Text("New items copied on your Mac replace this device’s clipboard while you’re viewing the desktop. Items on this device are sent only when you tap Paste.")
                }
                Section {
                    Button(String(localized: "Optimize Unlocked Desktop")) {
                        client.confirmVisibleDesktop()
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

    private func immediate(_ field: WritableKeyPath<SessionPreferences, Bool>) -> Binding<Bool> {
        Binding(get: { client.preferences[keyPath: field] }, set: { newValue in
            var preferences = client.preferences
            preferences[keyPath: field] = newValue
            if client.apply(preferences) { persist() }
        })
    }

    private func apply() {
        var value = client.preferences
        value.performanceMode = performance
        value.displaySizingMode = sizing
        value.bandwidthPreference = bandwidth
        guard client.apply(value) else {
            message = String(localized: "Wait for your Mac to reconnect before applying these settings.")
            return
        }
        persist()
    }

    private func persist() {
        do {
            try savePreferences(client.preferences)
            needsSave = false
            message = nil
        } catch {
            needsSave = true
            message = String(localized: "Saved for this session only. Try saving again.")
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
