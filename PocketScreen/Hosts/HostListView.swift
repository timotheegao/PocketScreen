import SwiftUI

struct HostListView: View {
    private enum Sheet: Identifiable {
        case editor(MacProfile, Bool)
        case quick(MacProfile)
        case password(MacProfile, RoutePreference?)
        case bind(BonjourServiceIdentity)
        case help

        var id: String {
            switch self {
            case .editor(let profile, _): "edit-\(profile.id)"
            case .quick(let profile): "quick-\(profile.id)"
            case .password(let profile, _): "password-\(profile.id)"
            case .bind(let service): "bind-\(service.name)-\(service.domain)"
            case .help: "help"
            }
        }
    }

    @Bindable var model: PocketScreenModel
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var sheet: Sheet?
    @State private var managedProfile: MacProfile?
    @State private var pendingRemoval: MacProfile?
    @State private var connectAfterDismiss: (() -> Void)?
    @State private var retryProfile: MacProfile?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        sheet = .quick(MacProfile(name: ""))
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(.blue)
                                .frame(width: 46, height: 46)
                                .background(.blue.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(String(localized: "Quick Connect")).font(.headline).foregroundStyle(.primary)
                                Text(String(localized: "Connect using a Mac address.")).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("hosts.quick")
                }
                if model.profiles.loadError == nil && model.profiles.profiles.isEmpty {
                    Section(String(localized: "First Connection")) {
                        MacSetupSteps()
                        Button {
                            sheet = .editor(MacProfile(name: ""), true)
                        } label: {
                            Label(String(localized: "Add Your First Mac"), systemImage: "plus.circle")
                        }
                    }
                } else {
                    Section(String(localized: "My Macs")) { savedRows }
                }
                Section(String(localized: "Found on Wi-Fi")) {
                    discoveryRows
                }
            }
            .navigationTitle("PocketScreen")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "Connection Help"), systemImage: "questionmark") { sheet = .help }
                        .accessibilityIdentifier("hosts.help")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Add Mac"), systemImage: "plus") {
                        sheet = .editor(MacProfile(name: ""), true)
                    }
                    .accessibilityIdentifier("hosts.add")
                }
            }
            .disabled(model.connectingName != nil)
            .overlay {
                if let name = model.connectingName {
                    VStack(spacing: 16) {
                        ProgressView()
                        Text(String(localized: "Connecting to \(name)…")).font(.headline)
                        Button(String(localized: "Cancel")) { model.cancelConnection() }
                    }
                    .padding(28)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
                    .shadow(radius: 12)
                }
            }
            .sheet(item: $sheet, onDismiss: {
                let connect = connectAfterDismiss
                connectAfterDismiss = nil
                if scenePhase == .active { connect?() }
            }) { sheet in
                sheetContent(sheet)
            }
            .fullScreenCover(item: $model.remote, onDismiss: {
                model.closeRemote()
                let retry = retryProfile
                retryProfile = nil
                if let retry, scenePhase == .active { start(retry) }
            }) { profile in
                RemoteDesktopScreen(client: model.session, profile: profile, credentials: model.credentials,
                                    fixture: model.session as? RecordingMockSessionClient,
                                    saveModes: { try model.saveModes(for: profile.id, performance: $0, sizing: $1) },
                                    reconnect: {
                                        var retry = profile
                                        retry.performanceMode = model.session.performanceMode
                                        retry.displaySizingMode = model.session.displaySizingMode
                                        retryProfile = retry
                                        model.closeRemote()
                                    }, close: model.closeRemote)
            }
            .alert(model.connectionIssue?.title ?? String(localized: "Couldn’t Complete the Action"), isPresented: Binding(
                get: { model.error != nil || model.connectionIssue != nil }, set: { if !$0 { model.dismissError() } }
            )) {
                if model.connectionIssue?.offersSettings == true {
                    Button(String(localized: "Open Settings"), action: openSettings)
                }
                Button(String(localized: "OK"), role: .cancel) { model.dismissError() }
            } message: {
                Text(model.connectionIssue?.suggestion ?? model.error ?? "")
            }
            .alert(String(localized: "Remove \(pendingRemoval?.name ?? "Mac")?"), isPresented: Binding(
                get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }
            )) {
                Button(String(localized: "Cancel"), role: .cancel) {}
                if let profile = pendingRemoval {
                    Button(String(localized: "Remove and Forget Password"), role: .destructive) { model.forget(profile) }
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active {
                    model.discovery.start()
                } else if phase == .background {
                    connectAfterDismiss = nil
                    model.discovery.stop()
                    if model.connectingName != nil { model.cancelConnection() }
                }
            }
        }
        .frame(maxWidth: horizontalSizeClass == .regular ? 760 : .infinity)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
    }

    @ViewBuilder private var savedRows: some View {
        if let error = model.profiles.loadError {
            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
        }
        ForEach(model.profiles.profiles) { profile in
            HStack(spacing: 8) {
                Button {
                    start(profile)
                } label: {
                    hostRow(profile.name, subtitle: savedSubtitle(profile), icon: "desktopcomputer")
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("hosts.saved.\(profile.name)")
                Button { managedProfile = profile } label: {
                    Image(systemName: "ellipsis.circle").font(.title3).frame(width: 36, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(String(localized: "Manage \(profile.name)"))
                .confirmationDialog(String(localized: "Manage Mac"), isPresented: Binding(
                    get: { managedProfile?.id == profile.id }, set: { if !$0 { managedProfile = nil } }
                )) {
                    Button(String(localized: "Edit Mac")) { sheet = .editor(profile, false) }
                    if profile.bonjourService != nil || profile.lanHost != nil {
                        Button(String(localized: "Connect via Local Wi-Fi")) { start(profile, route: .lanOnly) }
                    }
                    if profile.tailscaleHost != nil {
                        Button(String(localized: "Connect via Tailscale")) { start(profile, route: .tailscaleOnly) }
                    }
                    Button(String(localized: "Remove"), role: .destructive) { pendingRemoval = profile }
                }
            }
        }
    }

    @ViewBuilder private func sheetContent(_ sheet: Sheet) -> some View {
        switch sheet {
        case .help:
            MacHelpView()
        case .editor(let profile, let isNew):
            MacEditorView(model: model, profile: profile, isNew: isNew)
        case .quick(let profile):
            MacEditorView(model: model, profile: profile, isNew: true) { request, secret in
                connectAfterDismiss = { model.connect(request, password: secret) }
                self.sheet = nil
            }
        case .password(let profile, let route):
            MacPasswordSheet(profile: profile) { password, remember in
                connectAfterDismiss = {
                    model.connect(profile, password: password, route: route, rememberPassword: remember)
                }
                self.sheet = nil
            }
        case .bind(let service):
            NavigationStack {
                List(model.profiles.profiles) { profile in
                    Button(profile.name) {
                        var updated = profile
                        updated.bonjourService = service
                        do { try model.profiles.save(updated) } catch { model.error = String(localized: "Couldn’t save the Wi-Fi association.") }
                        self.sheet = nil
                    }
                }
                .navigationTitle(String(localized: "Link \(service.name) to"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(String(localized: "Cancel")) { self.sheet = nil } }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    @ViewBuilder private var discoveryRows: some View {
        switch model.discovery.status {
        case .permissionDenied:
            VStack(alignment: .leading, spacing: 8) {
                Label(String(localized: "Local Network Access Is Off"), systemImage: "wifi.exclamationmark").font(.headline)
                Text(String(localized: "Allow local network access in Settings to find nearby Macs. You can still connect with Tailscale."))
                    .font(.footnote).foregroundStyle(.secondary)
                Button(String(localized: "Open Settings"), action: openSettings)
            }.padding(.vertical, 5)
        case .unavailable:
            Label(String(localized: "Couldn’t search for Macs. Check Wi-Fi."), systemImage: "wifi.slash").foregroundStyle(.secondary)
        case .searching, .ready:
            if model.discovery.services.isEmpty {
                HStack(spacing: 12) {
                    if model.discovery.status == .searching { ProgressView() }
                    Text(model.discovery.status == .searching ? String(localized: "Looking for nearby Macs…") : String(localized: "No Macs with Screen Sharing found."))
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(model.discovery.services) { service in
                let bound = model.profiles.profiles.first { $0.bonjourService == service }
                HStack(spacing: 8) {
                    Button {
                        if let bound { start(bound, route: .lanOnly) }
                        else { sheet = .quick(discoveredProfile(service)) }
                    } label: {
                        hostRow(service.name, subtitle: bound == nil ? String(localized: "Tap to connect over Wi-Fi") : String(localized: "Saved · Direct Wi-Fi"),
                                icon: "wifi")
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("hosts.discovered.\(service.name)")
                    Menu {
                        Button(String(localized: "Save to My Macs"), systemImage: "plus") {
                            if let bound { sheet = .editor(bound, false) }
                            else { sheet = .editor(discoveredProfile(service), true) }
                        }
                        if !model.profiles.profiles.isEmpty {
                            Button(String(localized: "Link to a Saved Mac"), systemImage: "link") { sheet = .bind(service) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle").font(.title3).frame(width: 36, height: 44)
                    }
                    .accessibilityLabel(String(localized: "Manage nearby Mac \(service.name)"))
                }
            }
        }
    }

    private func hostRow(_ name: String, subtitle: String, icon: String) -> some View {
        HStack(spacing: 13) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.blue)
                .frame(width: 43, height: 43)
                .background(.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.headline)
                Text(subtitle).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
        .padding(.vertical, 3)
    }

    private func savedSubtitle(_ profile: MacProfile) -> String {
        if let date = profile.lastConnectedAt, let route = profile.lastRouteKind {
            return "\(route.title) · \(date.formatted(.relative(presentation: .named).locale(locale)))"
        }
        let hasLAN = profile.bonjourService != nil || profile.lanHost != nil
        if profile.routePreference == .auto && hasLAN && profile.tailscaleHost != nil { return String(localized: "Automatically connects at home or away") }
        if profile.routePreference == .tailscaleOnly || !hasLAN { return String(localized: "Remote via Tailscale") }
        return String(localized: "Direct Wi-Fi")
    }

    private func discoveredProfile(_ service: BonjourServiceIdentity) -> MacProfile {
        var profile = MacProfile(name: service.name)
        profile.bonjourService = service
        return profile
    }

    private func start(_ profile: MacProfile, route: RoutePreference? = nil) {
        if model.hasSavedPassword(profile) { model.connect(profile, route: route) }
        else { sheet = .password(profile, route) }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }
}
