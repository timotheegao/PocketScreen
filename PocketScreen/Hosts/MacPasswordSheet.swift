import SwiftUI

struct MacPasswordSheet: View {
    let profile: MacProfile
    var allowsRemember = true
    let onConnect: (String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var password = ""
    @State private var rememberPassword = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField(String(localized: "Mac Login Password"), text: $password)
                        .textContentType(.password)
                        .accessibilityIdentifier("password.field")
                    if allowsRemember {
                        Toggle(String(localized: "Remember Password"), isOn: $rememberPassword)
                            .accessibilityIdentifier("password.remember")
                    }
                } header: {
                    Text("\(profile.name) · \(profile.username)")
                } footer: {
                    Text(String(localized: "Screen Sharing uses the password you normally enter to sign in to your Mac."))
                        .accessibilityIdentifier("password.explanation")
                }
            }
            .navigationTitle(String(localized: "Connect to Mac"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "Connect")) {
                        onConnect(password, rememberPassword)
                        password = ""
                    }
                    .disabled(password.isEmpty)
                    .accessibilityIdentifier("password.connect")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                password = ""
                rememberPassword = false
            }
        }
    }
}
