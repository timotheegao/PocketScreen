import Foundation
import rootshellVNC
import Testing
@testable import PocketScreen

@MainActor
struct RemoteClipboardTests {
    @Test func validatesTaggedReplyAndInvalidatesOnFocusLoss() {
        let clipboard = RemoteClipboard(writer: ClipboardWriter())
        let content = VNCClipboardContent.text("中文 🖥\nAnother line")
        var sent: [VNCClipboardContent] = []
        var pasted = 0
        clipboard.paste = { pasted += 1; return true }
        clipboard.update(.init(ready: true, nativeApple: true, accepts: { _ in true },
                               send: { sent.append($0) }, tagged: { 42 }))
        clipboard.send(content, intent: .sendOnly)
        #expect(pasted == 0)
        clipboard.send(content, intent: .pasteToMac)
        clipboard.receiveApple(.reply(41, content))
        #expect(pasted == 0)
        clipboard.receiveApple(.reply(42, .text("old")))
        #expect(pasted == 0)
        clipboard.send(content, intent: .pasteToMac)
        clipboard.receiveApple(.reply(42, content))
        clipboard.receiveApple(.reply(42, content))
        #expect(pasted == 1)
        clipboard.send(content, intent: .pasteToMac)
        clipboard.invalidate()
        clipboard.receiveApple(.reply(42, content))
        #expect(pasted == 1)
        #expect(sent == Array(repeating: content, count: 4))
    }

    @Test func manualTransfersReportResultsAndNeverExposeContents() async throws {
        let writer = ClipboardWriter()
        let clipboard = RemoteClipboard(writer: writer)
        let secret = "Synthetic private text"
        let content = VNCClipboardContent.text(secret)
        clipboard.update(.init(ready: true, nativeApple: true, accepts: { _ in true }, tagged: { 77 }))
        clipboard.send(content, intent: .sendOnly)
        let first = try #require(clipboard.feedback)
        #expect(first.message == String(localized: "Sent to Mac"))
        clipboard.send(content, intent: .sendOnly)
        #expect(clipboard.feedback?.id != first.id)
        clipboard.send(content, intent: .pasteToMac)
        clipboard.receiveApple(.reply(77, content))
        #expect(clipboard.feedback?.message == String(localized: "Release the other keys first."))
        clipboard.getFromMac()
        clipboard.receiveApple(.requestFailed(77))
        #expect(clipboard.feedback?.message == String(localized: "The Mac clipboard didn’t respond. Try again."))
        clipboard.getFromMac()
        clipboard.receiveApple(.reply(77, content))
        let deadline = ContinuousClock.now + .seconds(2)
        while writer.writes.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(writer.writes == [content])
        #expect(clipboard.feedback?.message == String(localized: "Mac clipboard copied"))
        #expect(clipboard.feedback?.message.contains(secret) == false)
        clipboard.invalidate()
        #expect(clipboard.feedback == nil)
    }

    @Test func automaticReceiveDoesNotPublishManualFeedback() async throws {
        let writer = ClipboardWriter()
        let clipboard = RemoteClipboard(writer: writer)
        clipboard.update(.init(ready: true, nativeApple: true, canSubscribe: true, wantsAutomatic: true, tagged: { 1 }))
        clipboard.receiveApple(.reply(1, nil))
        clipboard.receiveApple(.requestStarted(2, changeNotice: true, localUploadPending: false))
        clipboard.receiveApple(.reply(2, .text("new")))
        let deadline = ContinuousClock.now + .seconds(2)
        while writer.writes.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(writer.writes == [.text("new")])
        #expect(clipboard.feedback == nil)
    }

    @Test func realItemProviderLoadsOnlyOneExplicitItem() async throws {
        let clipboard = RemoteClipboard(writer: ClipboardWriter())
        var received: VNCClipboardContent?
        clipboard.update(.init(ready: true, nativeApple: true, accepts: { _ in true }, send: { received = $0 }))
        let coordinator = RemotePasteControl.Coordinator(clipboard: clipboard, intent: .sendOnly)
        coordinator.update(intent: .sendOnly, revision: clipboard.revision, allowed: true)
        let provider = NSItemProvider(object: "Example 文本" as NSString)
        #expect(!coordinator.canPaste([provider, provider]))
        try #require(coordinator.canPaste([provider]))
        #expect(received == nil)
        coordinator.paste(itemProviders: [provider])
        let deadline = ContinuousClock.now + .seconds(2)
        while received == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(received == .text("Example 文本"))
        #expect(clipboard.feedback?.message == String(localized: "Sent to Mac"))
    }

    @Test func rejectsMalformedAndOversizedValuesWithoutTruncation() throws {
        let valid = VNCClipboardContent.text("中文 🖥\r\n")
        #expect(try ClipboardPayload.normalize(valid) == valid)
        #expect(throws: ClipboardTransferError.self) {
            try ClipboardPayload.normalize(.text(String(repeating: "x", count: 1_048_577)))
        }
        #expect(throws: ClipboardTransferError.self) {
            try ClipboardPayload.normalize(.init(items: [[.init(type: "public.utf8-plain-text", data: Data([255]))]]))
        }
        #expect(throws: ClipboardTransferError.self) {
            try ClipboardPayload.normalize(.init(items: valid.items + valid.items))
        }
    }
}

@MainActor
private final class ClipboardWriter: LocalClipboardWriting {
    var changeCount = 0
    var writes: [VNCClipboardContent] = []
    func write(_ content: VNCClipboardContent) { writes.append(content); changeCount += 1 }
}
