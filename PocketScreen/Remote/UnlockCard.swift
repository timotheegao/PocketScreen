import SwiftUI

enum UnlockPhase: Equatable {
    case hidden, offered, authenticating, waking, checkingField, entering, checkingDesktop, needsManual, failed

    var status: String? {
        switch self {
        case .authenticating: String(localized: "Verifying…")
        case .waking: String(localized: "Waking Your Mac…")
        case .checkingField: String(localized: "Checking the Password Field…")
        case .entering: String(localized: "Filling…")
        case .checkingDesktop: String(localized: "Checking for the Desktop…")
        default: nil
        }
    }
}

struct UnlockCard: View {
    let method: AuthenticationMethod
    let phase: UnlockPhase
    let message: String?
    let unlock: () -> Void
    let manual: () -> Void
    let dismiss: () -> Void

    private var buttonLabel: LocalizedStringKey {
        switch method {
        case .faceID: "Unlock with Face ID"
        case .touchID: "Unlock with Touch ID"
        case .devicePasscode: "Unlock with Device Passcode"
        case .unavailable: "Mac Locked"
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Button(action: unlock) {
                    Label(buttonLabel, systemImage: method == .faceID ? "faceid" : "lock.open")
                }
                .buttonStyle(.borderedProminent)
                .disabled(method == .unavailable || phase.status != nil)
                .accessibilityIdentifier("unlock.primary")
                Button(action: manual) {
                    Image(systemName: "keyboard").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(Text("Manual Unlock"))
                .accessibilityIdentifier("unlock.manual")
                Button(action: dismiss) {
                    Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(Text("Dismiss Unlock Card"))
                .accessibilityIdentifier("unlock.dismiss")
            }
            if let status = message ?? phase.status {
                Text(status).font(.footnote)
                    .multilineTextAlignment(.center)
                    .accessibilityIdentifier("unlock.status")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding(8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("unlock.card")
    }
}
