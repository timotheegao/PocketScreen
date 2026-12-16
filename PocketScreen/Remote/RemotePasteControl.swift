import SwiftUI
import UIKit

struct RemotePasteControl: UIViewRepresentable {
    let clipboard: RemoteClipboard
    let intent: ClipboardIntent

    func makeCoordinator() -> Coordinator { Coordinator(clipboard: clipboard, intent: intent) }

    func makeUIView(context: Context) -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.baseForegroundColor = .white
        configuration.baseBackgroundColor = UIColor(red: 0.06, green: 0.35, blue: 0.76, alpha: 1)
        let control = UIPasteControl(configuration: configuration)
        control.accessibilityLabel = intent == .pasteToMac ? String(localized: "Paste to Mac") : String(localized: "Send Only")
        control.accessibilityIdentifier = intent == .pasteToMac ? "clipboard.paste" : "clipboard.send"
        return control
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIPasteControl, context: Context) -> CGSize? {
        CGSize(width: 48, height: 44)
    }

    func updateUIView(_ control: UIPasteControl, context: Context) {
        let allowed = intent == .pasteToMac ? clipboard.canPaste : clipboard.canSend
        context.coordinator.update(intent: intent, revision: clipboard.revision, allowed: allowed)
        // UIKit checks canPaste when a target is assigned. Publish eligibility
        // first and let the system track pasteboard changes and supported types.
        if allowed {
            if control.target == nil { control.target = context.coordinator }
        } else {
            control.target = nil
        }
    }

    static func dismantleUIView(_ control: UIPasteControl, coordinator: Coordinator) {
        control.target = nil
        coordinator.cancel()
    }

    final class Coordinator: NSObject, UIPasteConfigurationSupporting {
        var pasteConfiguration: UIPasteConfiguration? = UIPasteConfiguration(
            acceptableTypeIdentifiers: ClipboardPayload.supportedTypes
        )
        private let clipboard: RemoteClipboard
        private var intent: ClipboardIntent
        private var revision: UInt64 = 0
        private var allowed = false
        private var token = UUID()
        private var reservation: UUID?
        private var progress: Progress?
        private var timer: Task<Void, Never>?

        init(clipboard: RemoteClipboard, intent: ClipboardIntent) {
            self.clipboard = clipboard
            self.intent = intent
        }

        func update(intent: ClipboardIntent, revision: UInt64, allowed: Bool) {
            if revision != self.revision || self.intent != intent || !allowed { cancel() }
            self.intent = intent
            self.revision = revision
            self.allowed = allowed
        }

        func canPaste(_ providers: [NSItemProvider]) -> Bool {
            allowed && providers.count == 1 && ClipboardPayload.supportedTypes.contains {
                providers[0].hasItemConformingToTypeIdentifier($0)
            }
        }

        func paste(itemProviders: [NSItemProvider]) {
            guard allowed, clipboard.revision == revision else { return }
            cancel()
            guard itemProviders.count == 1, let provider = itemProviders.first else {
                clipboard.report(.invalid)
                return
            }
            guard let type = ClipboardPayload.supportedTypes.first(where: provider.hasItemConformingToTypeIdentifier)
            else { clipboard.report(.unsupported); return }
            guard let id = clipboard.reserveProviderLoad(cancel: { [weak self] in self?.cancel() }) else { return }
            reservation = id
            let token = self.token
            let text = ClipboardPayload.textTypes.contains(type)
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(8)) } catch { return }
                guard let self, self.token == token else { return }
                self.cancel()
                if self.clipboard.revision == self.revision { self.clipboard.report(.unreadable) }
            }
            progress = provider.loadDataRepresentation(forTypeIdentifier: type) { [weak self] data, _ in
                let result = Result {
                    guard let data else { throw ClipboardTransferError.unreadable }
                    if text {
                        guard data.count <= ClipboardPayload.textLimit else { throw ClipboardTransferError.tooLarge }
                        guard let value = String(data: data, encoding: .utf8), !value.isEmpty else {
                            throw ClipboardTransferError.invalid
                        }
                        return try ClipboardPayload.normalize(.text(value))
                    }
                    return try ClipboardPayload.normalizeImage(data)
                }
                Task { @MainActor in
                    guard let self, self.token == token, self.allowed, self.clipboard.revision == self.revision,
                          self.clipboard.finishProviderLoad(id) else { return }
                    self.reservation = nil
                    self.cancel()
                    switch result {
                    case .success(let value): self.clipboard.send(value, intent: self.intent)
                    case .failure(let error): self.clipboard.report(error as? ClipboardTransferError ?? .unreadable)
                    }
                }
            }
        }

        func cancel() {
            token = UUID()
            if let reservation {
                _ = clipboard.finishProviderLoad(reservation)
                self.reservation = nil
            }
            progress?.cancel()
            progress = nil
            timer?.cancel()
            timer = nil
        }
    }
}
