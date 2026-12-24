import LocalAuthentication
import Observation
import UIKit

/// User-initiated operations. Neither clipboard contents nor authentication
/// results can be replayed after a session replacement or backgrounding.
@MainActor @Observable
final class DesktopActions {
    enum Direction { case toMac, fromMac }

    private(set) var transferring = false
    private(set) var authenticating = false
    private(set) var message: String?
    @ObservationIgnored private var prompt: LAContext?
    @ObservationIgnored private var transfer: Task<Void, Never>?
    @ObservationIgnored private var notice: Task<Void, Never>?
    @ObservationIgnored private var transferID = UUID()

    func cancel() {
        cancelAuthentication()
        transferID = UUID()
        transfer?.cancel()
        transfer = nil
        transferring = false
        notice?.cancel()
        message = nil
    }

    func cancelAuthentication() {
        prompt?.invalidate()
        prompt = nil
        authenticating = false
    }

    func notify(_ text: String) {
        notice?.cancel()
        message = text
        notice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.message = nil
        }
    }

    func transferText(_ direction: Direction, with client: any RemoteSessionClient) {
        guard !transferring, !authenticating, !client.showsLoginPrompt, client.isInputReady,
              UIApplication.shared.applicationState == .active else { return }
        let generation = client.attemptGeneration
        let id = UUID()
        transferID = id
        transferring = true
        notice?.cancel()
        message = nil
        transfer = Task { [weak self] in
            guard let self else { return }
            defer {
                if transferID == id {
                    transferring = false
                    transfer = nil
                }
            }
            let current = { @MainActor in
                !Task.isCancelled && self.transferID == id && client.attemptGeneration == generation
                    && client.isInputReady && !client.showsLoginPrompt && UIApplication.shared.applicationState == .active
            }
            guard current() else { return }
            let pasteboard = UIPasteboard.general
            switch direction {
            case .toMac:
                guard let text = pasteboard.string, !text.isEmpty, text.utf8.count <= 1_048_576 else {
                    notify(String(localized: "Copy up to 1 MB of text first."))
                    return
                }
                guard current() else { return }
                let sent = await client.sendClipboardText(text)
                guard current() else { return }
                notify(sent ? String(localized: "Text sent. Paste on your Mac with ⌘V.")
                            : String(localized: "Couldn’t confirm clipboard delivery."))
            case .fromMac:
                let change = pasteboard.changeCount
                let result = await client.receiveClipboardText()
                guard current() else { return }
                guard let text = result, !text.isEmpty, text.utf8.count <= 1_048_576 else {
                    notify(String(localized: "No clipboard text received from the Mac."))
                    return
                }
                guard pasteboard.changeCount == change else {
                    notify(String(localized: "Clipboard changed. Try again."))
                    return
                }
                pasteboard.setItems([["public.utf8-plain-text": text]], options: [.localOnly: true])
                notify(String(localized: "Copied Mac text to this device."))
            }
        }
    }

    /// This path is available only after an explicit tap on the login panel.
    /// iOS can go inactive briefly for the system authentication sheet.
    func verifyForSubmission(on client: any RemoteSessionClient, completion: @escaping @MainActor () -> Void) {
        guard !transferring, !authenticating, client.reportsLoginWindow == true, client.isInputReady,
              UIApplication.shared.applicationState == .active else { return }
        let generation = client.attemptGeneration
        let context = LAContext()
        prompt = context
        authenticating = true
        Task { [weak self] in
            guard let self, prompt === context else { return }
            defer {
                if prompt === context { cancelAuthentication() }
            }
            do {
                let reason = String(localized: "Verify to enter your saved Mac password and press Return.")
                let verified: Bool = await withCheckedContinuation { continuation in
                    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                        continuation.resume(returning: success)
                    }
                }
                guard verified else {
                    if prompt === context { notify(String(localized: "Verification stopped. No password entered.")) }
                    return
                }
                for _ in 0..<25 {
                    guard prompt === context, client.attemptGeneration == generation,
                          client.state == .connected, client.reportsLoginWindow == true else { return }
                    if UIApplication.shared.applicationState == .active && client.isInputReady {
                        completion()
                        return
                    }
                    try await Task.sleep(for: .milliseconds(40))
                }
            } catch {
                if prompt === context {
                    notify(String(localized: "Verification stopped. No password entered."))
                }
            }
        }
    }
}
