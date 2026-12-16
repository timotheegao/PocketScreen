import SwiftUI

struct MacEditorView: View {
    let model: PocketScreenModel
    let isNew: Bool
    let onConnect: ((MacProfile, String) -> Void)?
    private let openedFromDiscovery: Bool
    private var quick: Bool { onConnect != nil }
    private var title: String {
        if !quick { return isNew ? String(localized: "Add Mac") : String(localized: "Edit Mac") }
        if saveQuickMac { return String(localized: "Save Mac") }
        return openedFromDiscovery ? String(localized: "Connect to Mac") : String(localized: "Quick Connect")
    }

    private enum AccountField: Hashable { case username, password }

    @FocusState private var accountFocus: AccountField?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var profile: MacProfile
    @State private var lan: String
    @State private var lanPort: String
    @State private var tailscale: String
    @State private var tailscalePort: String
    @State private var password = ""
    @State private var error: String?
    @State private var quickKind = RouteKind.lan
    @State private var saveQuickMac = false
    @State private var showAdvanced = false

    init(model: PocketScreenModel, profile: MacProfile, isNew: Bool,
         onConnect: ((MacProfile, String) -> Void)? = nil) {
        self.model = model
        self.isNew = isNew
        self.onConnect = onConnect
        openedFromDiscovery = onConnect != nil && profile.bonjourService != nil
        _profile = State(initialValue: profile)
        _lan = State(initialValue: profile.lanHost ?? "")
        _lanPort = State(initialValue: String(profile.lanPort))
        _tailscale = State(initialValue: profile.tailscaleHost ?? "")
        _tailscalePort = State(initialValue: String(profile.tailscalePort))
    }

    var body: some View {
        NavigationStack {
            Form {
                if quick {
                    quickRoute
                    account
                    quickSave
                } else {
                    account
                    routeSection(.lan)
                    routeSection(.tailscale)
                    pictureOptions
                }
                advancedOptions
            }
            .onChange(of: scenePhase) { _, phase in if phase == .background { password = "" } }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(String(localized: "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(quick ? (saveQuickMac ? String(localized: "Save & Connect") : String(localized: "Connect")) : String(localized: "Save"), action: submit)
                        .accessibilityIdentifier("editor.submit")
                }
            }
            .alert(String(localized: "Check Mac Details"), isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button(String(localized: "OK"), role: .cancel) { error = nil }
            } message: { Text(error ?? "") }
        }
        .iPadFormSheet()
    }

    private var quickRoute: some View {
        Section {
            if openedFromDiscovery, let service = profile.bonjourService {
                Label(service.name, systemImage: "wifi")
            } else {
                Picker(String(localized: "Connection Method"), selection: $quickKind) {
                    Text(RouteKind.lan.title).tag(RouteKind.lan)
                    Text(RouteKind.tailscale.title).tag(RouteKind.tailscale)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("editor.quick.route")
                routeFields(quickKind)
            }
        } header: {
            Text(openedFromDiscovery ? String(localized: "Found on Wi-Fi") : String(localized: "Connection Method"))
        } footer: {
            Text(quickKind.explanation)
        }
    }

    private var account: some View {
        Section {
            if !quick { nameField }
            TextField(String(localized: "Mac Username"), text: $profile.username)
                .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("editor.username")
                .focused($accountFocus, equals: .username)
                .submitLabel(quick ? .next : .done)
                // Done already resigns the field. A second focus change while
                // the form sheet is following the keyboard can restart layout.
                .onSubmit { if quick { accountFocus = .password } }
            SecureField(model.hasSavedPassword(profile) ? String(localized: "Replace Saved Password") : String(localized: "Mac Login Password"), text: $password)
                .textContentType(.password)
                .accessibilityIdentifier("editor.password")
                .focused($accountFocus, equals: .password)
                .submitLabel(.done)
            if !quick { rememberPassword }
        } header: {
            Text(quick ? String(localized: "Mac Sign-In") : String(localized: "Name & Sign-In"))
        } footer: {
            if !quick { Text(String(localized: "Use the account you normally sign in to this Mac with. You can save its password in Keychain.")) }
        }
    }

    private var quickSave: some View {
        Group {
            Section {
                Toggle(String(localized: "Save This Mac"), isOn: $saveQuickMac)
                    .accessibilityIdentifier("editor.quick.save")
                if saveQuickMac {
                    nameField
                    rememberPassword
                }
            } footer: {
                Text(String(localized: "Save both addresses to use Wi-Fi at home and try Tailscale automatically when you’re away."))
            }
            if saveQuickMac {
                routeSection(otherQuickKind)
                pictureOptions
            }
        }
    }

    private var nameField: some View {
        TextField(quick ? String(localized: "Name (Optional)") : String(localized: "Name"), text: $profile.name)
            .accessibilityIdentifier("editor.name")
    }

    private var rememberPassword: some View {
        Toggle(String(localized: "Remember Password in Keychain"), isOn: $profile.rememberPassword)
            .accessibilityIdentifier("editor.remember")
    }

    private var otherQuickKind: RouteKind { quickKind == .lan ? .tailscale : .lan }

    private func routeSection(_ kind: RouteKind) -> some View {
        Section {
            routeFields(kind)
        } header: {
            Text(quick ? String(localized: "\(kind.title) (Optional)") : kind.title)
        } footer: {
            Text(kind == .tailscale && !quick
                 ? String(localized: "\(kind.explanation) Add both addresses to switch automatically.")
                 : kind.explanation)
        }
    }

    @ViewBuilder private func routeFields(_ kind: RouteKind) -> some View {
        if kind == .lan, !services.isEmpty {
            Picker(String(localized: "Nearby Mac"), selection: $profile.bonjourService) {
                Text(String(localized: "Enter Address Manually")).tag(nil as BonjourServiceIdentity?)
                ForEach(services) { service in Text(service.name).tag(Optional(service)) }
            }
            .accessibilityHint(String(localized: "Shows Macs found on the same Wi-Fi"))
            .accessibilityIdentifier("editor.discovery")
        }
        if kind == .tailscale || profile.bonjourService == nil || !quick {
            TextField(kind.addressPrompt, text: kind == .lan ? $lan : $tailscale)
                .textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .keyboardType(.URL).accessibilityIdentifier("editor.\(kind.rawValue).host")
        }
    }

    private var pictureOptions: some View {
        Section {
            Picker(String(localized: "Quality"), selection: $profile.performanceMode) {
                ForEach(ConnectionPerformanceMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .accessibilityValue(profile.performanceMode.title)
            .accessibilityIdentifier("editor.performance")
            Picker(String(localized: "Display Size"), selection: $profile.displaySizingMode) {
                ForEach(DisplaySizingMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .accessibilityValue(profile.displaySizingMode.title)
            .accessibilityIdentifier("editor.sizing")
            Picker(String(localized: "Video Bitrate"), selection: $profile.bandwidthPreference) {
                ForEach(BandwidthPreference.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("editor.bitrate")
            Toggle(String(localized: "Play Mac Audio"), isOn: $profile.playRemoteAudio)
                .accessibilityIdentifier("editor.audio")
            Toggle(String(localized: "Automatically Receive Mac Clipboard"), isOn: $profile.autoReceiveClipboard)
                .accessibilityIdentifier("editor.clipboard")
        } header: {
            Text(String(localized: "Display & Connection"))
        } footer: {
            Text(String(localized: "Automatic mode uses smoother video when your Mac is unlocked."))
        }
    }

    private var advancedOptions: some View {
        Section {
            DisclosureGroup(String(localized: "Advanced Options"), isExpanded: $showAdvanced) {
                if !quick {
                    Picker(String(localized: "Route Preference"), selection: $profile.routePreference) {
                        ForEach(RoutePreference.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker(String(localized: "Default Controls"), selection: $profile.preferredInputMode) {
                        ForEach(InputMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Picker(String(localized: "Sign-In Method"), selection: $profile.securityPreference) {
                    ForEach(SecurityMethodPreference.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                if !quick || saveQuickMac || (quickKind == .lan && profile.bonjourService == nil) {
                    portField(.lan, text: $lanPort)
                }
                if !quick || saveQuickMac || quickKind == .tailscale {
                    portField(.tailscale, text: $tailscalePort)
                }
            }
        }
    }

    private var services: [BonjourServiceIdentity] {
        var services = model.discovery.services
        if let selected = profile.bonjourService, !services.contains(selected) { services.append(selected) }
        return services
    }

    private func portField(_ kind: RouteKind, text: Binding<String>) -> some View {
        LabeledContent(String(localized: "\(kind.title) Port")) {
            TextField("5900", text: text)
                .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                .accessibilityLabel(String(localized: "\(kind.title) Port")).accessibilityIdentifier("editor.\(kind.rawValue).port")
        }
    }

    private func submit() {
        var updated = profile
        updated.name = updated.name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.username = updated.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !updated.username.isEmpty else { error = String(localized: "Enter the username you normally use to sign in to this Mac."); return }

        let includesLAN = !quick || saveQuickMac || quickKind == .lan
        let includesTailscale = !quick || saveQuickMac || quickKind == .tailscale
        if !includesLAN { updated.bonjourService = nil }
        updated.lanHost = includesLAN ? RouteEndpoint.normalizedHost(lan) : nil
        updated.tailscaleHost = includesTailscale ? RouteEndpoint.normalizedHost(tailscale) : nil
        guard [updated.lanHost, updated.tailscaleHost].compactMap({ $0 }).allSatisfy(RouteEndpoint.validHost) else {
            error = String(localized: "Enter a valid IP address or hostname. You can set the port in Advanced Options."); return
        }
        guard let lanValue = port(lanPort, for: updated.lanHost),
              let tailscaleValue = port(tailscalePort, for: updated.tailscaleHost) else {
            error = String(localized: "Enter a port number from 1 to 65535."); return
        }
        updated.lanPort = lanValue
        updated.tailscalePort = tailscaleValue
        if quick { updated.routePreference = saveQuickMac ? .auto : (quickKind == .lan ? .lanOnly : .tailscaleOnly) }
        guard updated.hasPermittedRoute else {
            error = String(localized: "Choose a nearby Mac or enter an address for the selected connection method."); return
        }

        if quick {
            guard !password.isEmpty else { error = String(localized: "Enter the password for this Mac account."); return }
            if updated.name.isEmpty {
                updated.name = updated.bonjourService?.name ?? updated.lanHost ?? updated.tailscaleHost ?? "Mac"
            }
            if saveQuickMac {
                guard archive(updated) else { return }
            } else {
                updated.rememberPassword = false
            }
            let secret = password
            password = ""
            onConnect?(updated, secret)
        } else {
            guard !updated.name.isEmpty else { error = String(localized: "Enter a name for this Mac."); return }
            if updated.rememberPassword, password.isEmpty, !model.hasSavedPassword(updated) {
                error = String(localized: "Enter the password to save in Keychain."); return
            }
            if archive(updated) { dismiss() }
        }
    }

    private func archive(_ profile: MacProfile) -> Bool {
        do {
            try model.archive(profile, newPassword: password)
            return true
        } catch {
            self.error = (error as? KeychainError)?.errorDescription ?? String(localized: "Couldn’t save this Mac. Try again.")
            return false
        }
    }

    private func port(_ value: String, for host: String?) -> UInt16? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if host == nil || text.isEmpty { return 5900 }
        guard let port = UInt16(text), port > 0 else { return nil }
        return port
    }
}

extension View {
    @ViewBuilder func iPadFormSheet() -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            presentationSizing(.form)
        } else {
            self
        }
    }
}
