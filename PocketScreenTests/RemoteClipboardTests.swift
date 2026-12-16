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
        clipboard.paste = { pasted += 1 }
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
