import CryptoKit
import ImageIO
import Observation
import rootshellVNC
import UIKit
import UniformTypeIdentifiers

enum ClipboardIntent { case pasteToMac, sendOnly }

enum ClipboardTransferError: Error {
    case invalid, tooLarge, unsupported, unreadable

    var title: String {
        switch self {
        case .invalid: String(localized: "Choose one text item or still image.")
        case .tooLarge: String(localized: "This item is too large to transfer.")
        case .unsupported: String(localized: "This Mac can’t receive that format.")
        case .unreadable: String(localized: "Couldn’t read the clipboard item.")
        }
    }
}

@MainActor
protocol LocalClipboardWriting {
    var changeCount: Int { get }
    func write(_ content: VNCClipboardContent) throws
}

@MainActor
struct SystemClipboardWriter: LocalClipboardWriting {
    var changeCount: Int { UIPasteboard.general.changeCount }

    func write(_ content: VNCClipboardContent) throws {
        guard let item = content.items.first else { throw ClipboardTransferError.invalid }
        UIPasteboard.general.setItems(
            [Dictionary(item.map { ($0.type, $0.data as Any) }, uniquingKeysWith: { first, _ in first })],
            options: [.localOnly: true]
        )
    }
}

enum ClipboardPayload {
    static let textTypes = [UTType.utf8PlainText.identifier, UTType.plainText.identifier]
    static let imageTypes = [UTType.png, .jpeg, .heic, .tiff, .bmp, .gif].map(\.identifier)
    static let supportedTypes = textTypes + imageTypes
    static let textLimit = 1_048_576
    static let imageLimit = 6 * textLimit

    static func normalize(_ content: VNCClipboardContent) throws -> VNCClipboardContent {
        guard content.items.count == 1, let representations = content.items.first else {
            throw ClipboardTransferError.invalid
        }
        if let representation = representations.first(where: { textTypes.contains($0.type) }) {
            guard representation.data.count <= textLimit else { throw ClipboardTransferError.tooLarge }
            guard let text = String(data: representation.data, encoding: .utf8), !text.isEmpty else {
                throw ClipboardTransferError.invalid
            }
            return .text(text)
        }
        guard let image = representations.first(where: { imageTypes.contains($0.type) }) else {
            throw ClipboardTransferError.unsupported
        }
        return try normalizeImage(image.data)
    }

    static func normalizeImage(_ data: Data) throws -> VNCClipboardContent {
        guard data.count <= imageLimit else { throw ClipboardTransferError.tooLarge }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetCount(imageSource) == 1,
              let type = CGImageSourceGetType(imageSource) as String?, imageTypes.contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw ClipboardTransferError.invalid }
        guard width <= 8192, height <= 8192, width * height <= 16_000_000 else {
            throw ClipboardTransferError.tooLarge
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        if orientation == 1 && (type == UTType.png.identifier || type == UTType.jpeg.identifier) {
            return .init(items: [[.init(type: type, data: data)]])
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height)
        ] as CFDictionary) else { throw ClipboardTransferError.unreadable }
        for format in [UTType.png, .jpeg] {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, format.identifier as CFString, 1, nil)
            else { continue }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            if CGImageDestinationFinalize(destination), output.length <= imageLimit {
                return .init(items: [[.init(type: format.identifier, data: output as Data)]])
            }
        }
        throw ClipboardTransferError.tooLarge
    }
}

@MainActor @Observable
final class RemoteClipboard {
    struct Port {
        var ready = false
        var nativeApple = false
        var canRequest = false
        var canSubscribe = false
        var wantsAutomatic = false
        var accepts: (String) -> Bool = { _ in false }
        var send: (VNCClipboardContent) -> Void = { _ in }
        var tagged: () -> UInt32? = { nil }
        var request: () -> Void = {}
        var subscribe: (Bool) -> Void = { _ in }
    }

    private enum Request {
        case paste(UInt32, VNCClipboardContent)
        case fetch(UInt32?)
    }

    private struct Operation {
        let id = UUID()
        let version: Int
        let request: Request
    }

    @ObservationIgnored var paste: () -> Bool = { false }
    private let writer: any LocalClipboardWriting
    @ObservationIgnored private var port = Port()
    @ObservationIgnored private var operation: Operation?
    @ObservationIgnored private var providerLoad: (id: UUID, cancel: () -> Void)?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var baselineID: UInt32?
    @ObservationIgnored private var baselineReady = false
    @ObservationIgnored private var baseline: SHA256.Digest?
    @ObservationIgnored private var notification: (id: UInt32, version: Int)?
    @ObservationIgnored private var cached: VNCClipboardContent?
    @ObservationIgnored private var subscribed = false
    @ObservationIgnored private var extendedTimedOut = false
    private(set) var revision: UInt64 = 0
    private(set) var canSend = false
    private(set) var canPaste = false
    private(set) var canGet = false
    private(set) var automaticAvailable = false
    struct Feedback: Equatable {
        let id = UUID()
        let message: String
    }

    private(set) var feedback: Feedback?

    private func notify(_ message: String) {
        feedback = Feedback(message: message)
    }

    init(writer: any LocalClipboardWriting = SystemClipboardWriter()) { self.writer = writer }

    func setAvailability(nativeApple: Bool, canSubscribe: Bool) {
        let available = nativeApple && canSubscribe
        if automaticAvailable != available { automaticAvailable = available }
    }

    func update(_ port: Port) {
        self.port = port
        reconcile()
    }

    func reconcile() {
        canSend = port.ready
        canPaste = port.ready && port.nativeApple
        canGet = port.ready && (port.nativeApple || port.canRequest && !extendedTimedOut || cached != nil)
        automaticAvailable = port.nativeApple && port.canSubscribe
        let next = port.ready && port.wantsAutomatic && automaticAvailable
        if !port.ready { cancelPending() }
        guard next != subscribed else { return }
        subscribed = next
        baseline = nil
        baselineReady = false
        notification = nil
        baselineID = next ? port.tagged() : nil
        port.subscribe(next)
    }

    func reserveProviderLoad(cancel: @escaping () -> Void) -> UUID? {
        guard port.ready else { return nil }
        cancelProviderLoad()
        cancelPending()
        notification = nil
        let id = UUID()
        providerLoad = (id, cancel)
        return id
    }

    func finishProviderLoad(_ id: UUID) -> Bool {
        guard providerLoad?.id == id else { return false }
        providerLoad = nil
        return port.ready
    }

    private func cancelProviderLoad() {
        let prior = providerLoad
        providerLoad = nil
        prior?.cancel()
    }

    func send(_ content: VNCClipboardContent, intent: ClipboardIntent) {
        guard port.ready else { return }
        cancelProviderLoad()
        cancelPending()
        do {
            guard content.items.count == 1, let representations = content.items.first,
                  !representations.isEmpty, representations.allSatisfy({ port.accepts($0.type) }) else {
                throw ClipboardTransferError.unsupported
            }
            for representation in representations {
                let limit = ClipboardPayload.textTypes.contains(representation.type)
                    ? ClipboardPayload.textLimit : ClipboardPayload.imageLimit
                guard representation.data.count <= limit else { throw ClipboardTransferError.tooLarge }
                guard !representation.data.isEmpty else { throw ClipboardTransferError.invalid }
            }
            notification = nil
            port.send(content)
            if intent == .pasteToMac {
                guard port.nativeApple, let id = port.tagged() else {
                    notify(String(localized: "Couldn’t confirm the transfer. Check the Mac clipboard before pasting."))
                    return
                }
                begin(.paste(id, content))
            } else {
                notify(String(localized: "Sent to Mac"))
                if subscribed { baselineID = port.tagged() }
            }
        } catch {
            notify((error as? ClipboardTransferError)?.title ?? ClipboardTransferError.unreadable.title)
        }
    }

    func getFromMac() {
        guard canGet else { return }
        cancelProviderLoad()
        cancelPending()
        notification = nil
        if port.nativeApple {
            guard let id = port.tagged() else { failRequest(); return }
            begin(.fetch(id))
        } else if port.canRequest, !extendedTimedOut {
            begin(.fetch(nil))
            port.request()
        } else if let cached {
            write(cached, version: writer.changeCount)
        }
    }

    func receiveUntagged(_ content: VNCClipboardContent) {
        guard port.ready, !port.nativeApple else { return }
        let expected = operation?.id
        normalize(content) { controller, value in
            if let value {
                controller.cached = value
                controller.reconcile()
            }
            if case .fetch(nil)? = controller.operation?.request, controller.operation?.id == expected,
               let start = controller.operation?.version {
                controller.cancelPending()
                if let value { controller.write(value, version: start) }
                else { controller.report(.invalid) }
            }
        }
    }

    func receiveApple(_ event: VNCSession.AppleClipboardEvent) {
        guard port.ready, port.nativeApple else { return }
        switch event {
        case .requestStarted(let id, let changeNotice, let pending):
            guard subscribed, baselineID == nil, baselineReady, operation == nil, providerLoad == nil,
                  changeNotice, !pending else { return }
            notification = (id, writer.changeCount)
        case .requestFailed(let id):
            if baselineID == id { baselineID = nil }
            if notification?.id == id { notification = nil }
            if requestMatches(id) { failRequest() }
        case .reply(let id, let content):
            if baselineID == id {
                guard let content else {
                    baselineID = nil
                    baseline = nil
                    baselineReady = true
                    return
                }
                normalize(content) { controller, value in
                    guard controller.baselineID == id else { return }
                    controller.baselineID = nil
                    controller.baseline = value.map(Self.digest)
                    controller.baselineReady = true
                }
            }
            if let operation, requestMatches(id) {
                switch operation.request {
                case .paste(_, let original):
                    cancelPending()
                    if subscribed {
                        baseline = content.map(Self.digest)
                        baselineID = port.tagged()
                    }
                    if Self.matches(content, original), writer.changeCount == operation.version {
                        notify(paste() ? String(localized: "Paste sent to Mac") : String(localized: "Release the other keys first."))
                    } else {
                        notify(String(localized: "Couldn’t confirm the transfer. Check the Mac clipboard before pasting."))
                    }
                case .fetch:
                    guard let content else { failRequest(); return }
                    normalize(content) { controller, value in
                        guard controller.operation?.id == operation.id else { return }
                        controller.cancelPending()
                        if let value { controller.write(value, version: operation.version) }
                        else { controller.report(.invalid) }
                    }
                }
            } else if let notice = notification, notice.id == id, let content {
                normalize(content) { controller, value in
                    guard controller.notification?.id == id, controller.subscribed, controller.operation == nil,
                          let value else { return }
                    controller.notification = nil
                    let digest = Self.digest(value)
                    guard digest != controller.baseline else { return }
                    controller.baseline = digest
                    controller.write(value, version: notice.version, automatic: true)
                }
            }
        }
    }

    func invalidate() {
        revision &+= 1
        cancelProviderLoad()
        cancelPending()
        if subscribed { port.subscribe(false) }
        subscribed = false
        baselineID = nil
        baseline = nil
        baselineReady = false
        notification = nil
        cached = nil
        feedback = nil
        extendedTimedOut = false
        port = Port()
        reconcile()
    }

    func markRemoteInteraction() {
        cancelProviderLoad()
        if case .paste? = operation?.request {
            failRequest()
            if subscribed { baselineID = port.tagged() }
        }
    }

    func report(_ error: ClipboardTransferError) { notify(error.title) }

    private func begin(_ request: Request) {
        let operation = Operation(version: writer.changeCount, request: request)
        self.operation = operation
        notify(String(localized: "Waiting for the Mac clipboard…"))
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            guard let self, self.operation?.id == operation.id else { return }
            if case .fetch(nil) = operation.request { self.extendedTimedOut = true }
            self.failRequest()
            self.reconcile()
        }
    }

    private func requestMatches(_ id: UInt32) -> Bool {
        switch operation?.request {
        case .paste(let expected, _), .fetch(.some(let expected)): expected == id
        default: false
        }
    }

    private func cancelPending() {
        timer?.cancel()
        timer = nil
        operation = nil
    }

    private func failRequest() {
        if case .paste? = operation?.request {
            notify(String(localized: "Couldn’t confirm the transfer. Check the Mac clipboard before pasting."))
        } else {
            notify(String(localized: "The Mac clipboard didn’t respond. Try again."))
        }
        cancelPending()
    }

    private func normalize(_ content: VNCClipboardContent,
                           completion: @escaping @MainActor (RemoteClipboard, VNCClipboardContent?) -> Void) {
        let revision = self.revision
        Task { [weak self] in
            let value = await Task.detached(priority: .utility) { try? ClipboardPayload.normalize(content) }.value
            guard let self, self.revision == revision, self.port.ready else { return }
            completion(self, value)
        }
    }

    private func write(_ content: VNCClipboardContent, version: Int, automatic: Bool = false) {
        guard writer.changeCount == version else {
            if !automatic { notify(String(localized: "This device’s clipboard changed. Get the Mac clipboard again.")) }
            return
        }
        do {
            try writer.write(content)
            if !automatic { notify(String(localized: "Mac clipboard copied")) }
        } catch {
            if !automatic { report(.unreadable) }
        }
    }

    nonisolated private static func matches(_ received: VNCClipboardContent?, _ sent: VNCClipboardContent) -> Bool {
        guard let received, received.items.count == 1, let representations = received.items.first,
              let expected = sent.items.first?.first else { return false }
        let matching = representations.filter { $0.type == expected.type }
        return matching.count == 1 && matching.first?.data == expected.data
    }

    nonisolated private static func digest(_ content: VNCClipboardContent) -> SHA256.Digest {
        var hash = SHA256()
        for value in content.items.flatMap({ $0 }) {
            hash.update(data: Data(value.type.utf8))
            hash.update(data: value.data)
        }
        return hash.finalize()
    }
}
