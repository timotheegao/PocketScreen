import Testing
import UIKit
@testable import PocketScreen

@MainActor
struct UnlockSequencerTests {
    @Test func pairsPrintableASCIIAndKeepsReturnSeparate() async throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let keyboard = RemoteKeyboard(client: client)
        keyboard.toggle(.shift)
        keyboard.toggle(.command)
        try await UnlockSequencer(pace: .zero).fill("A! 7", on: client, clearModifiers: keyboard.clear)
        #expect(keyboard.armed.isEmpty)
        #expect(client.events == ["down:41", "up:41", "down:21", "up:21", "down:20", "up:20", "down:37", "up:37"])
        client.tapKey(0xff0d)
        #expect(Array(client.events.suffix(2)) == ["down:ff0d", "up:ff0d"])
    }

    @Test func explicitSubmissionAppendsOneReturn() async throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        try await UnlockSequencer(pace: .zero).fill("a", on: client, submit: true, clearModifiers: {})
        #expect(client.events == ["down:61", "up:61", "down:ff0d", "up:ff0d"])
    }

    @Test func losingLoginStateAfterLastCharacterSuppressesReturn() async {
        let client = RecordingMockSessionClient(drawDesktop: false)
        await #expect(throws: CancellationError.self) {
            try await UnlockSequencer(pace: .zero).fill("a", on: client, submit: true,
                isActive: { !client.events.contains("up:61") }, clearModifiers: {})
        }
        #expect(client.events == ["down:61", "up:61"])
    }

    @Test func rotatedKeyboardReservesOnlyTheMissingAccessoryInset() {
        let window = CGRect(x: 0, y: 0, width: 834, height: 1210)
        let bar = CGRect(x: 0, y: 818, width: 834, height: 52)
        #expect(RemoteKeyField.dockedOverlap(bottom: 870, bar: bar, windowBounds: window) == 52)
        #expect(RemoteKeyField.dockedOverlap(bottom: 830, bar: bar, windowBounds: window) == 12)
        #expect(RemoteKeyField.dockedOverlap(bottom: 818, bar: bar, windowBounds: window) == 0)
        let floating = CGRect(x: 42, y: 432, width: 340, height: 99)
        #expect(RemoteKeyField.dockedOverlap(bottom: 870, bar: floating, windowBounds: window) == 0)
    }

    @Test func hardwareFocusRequiresAKeyboardAndAnInteractiveCanvas() {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let field = RemoteKeyField(keyboard: RemoteKeyboard(client: client))
        field.configureFocus(requested: false, allowsHardware: true, attached: false)
        #expect(!field.wantsFocus)
        field.configureFocus(requested: false, allowsHardware: true, attached: true)
        #expect(field.wantsFocus)
        #expect(field.inputAccessoryView == nil)
        field.configureFocus(requested: false, allowsHardware: false, attached: true)
        #expect(!field.wantsFocus)
        field.configureFocus(requested: true, allowsHardware: true, attached: false)
        #expect(field.wantsFocus)
        #expect(field.inputAccessoryView != nil)
        #expect(client.events.isEmpty)
    }

    @Test func validatesAllCharactersBeforeFirstKey() async {
        let client = RecordingMockSessionClient(drawDesktop: false)
        for password in ["abcé", "abc\n", "abc🔑", ""] {
            await #expect(throws: UnlockError.self) {
                try await UnlockSequencer().fill(password, on: client, clearModifiers: {})
            }
        }
        #expect(client.events.isEmpty)
    }

    @Test func disconnectInterruptsAtKeyPairBoundary() async throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let fill = Task { try await UnlockSequencer(pace: .milliseconds(300)).fill("abc", on: client, clearModifiers: {}) }
        try await waitForFirstKey(client)
        client.disconnect()
        await #expect(throws: CancellationError.self) { try await fill.value }
        #expect(client.events == ["down:61", "up:61", "disconnect"])
    }

    @Test func generationChangeNeverReplaysRemainingKeys() async throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let fill = Task { try await UnlockSequencer(pace: .milliseconds(300)).fill("abc", on: client, clearModifiers: {}) }
        try await waitForFirstKey(client)
        client.attemptGeneration += 1
        await #expect(throws: CancellationError.self) { try await fill.value }
        #expect(client.events == ["down:61", "up:61"])
    }

    @Test func stickyModifiersReleaseInReverseOrderAndMapOptionToMeta() {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let keyboard = RemoteKeyboard(client: client)
        keyboard.toggle(.option)
        keyboard.toggle(.command)
        keyboard.tap(0xff09)
        #expect(client.events == ["down:ffe7", "down:ffeb", "down:ff09", "up:ff09", "up:ffeb", "up:ffe7"])
        #expect(keyboard.armed.isEmpty)
    }

    @Test func inactiveSceneStopsFillBeforeNextKeyPair() async throws {
        let client = RecordingMockSessionClient(drawDesktop: false)
        var active = true
        let fill = Task {
            try await UnlockSequencer(pace: .milliseconds(100)).fill("abc", on: client, isActive: { active },
                                                                     clearModifiers: {})
        }
        try await waitForFirstKey(client)
        active = false
        await #expect(throws: CancellationError.self) { try await fill.value }
        #expect(client.events == ["down:61", "up:61"])
    }

    @Test func nativeResponderCommitsIMEOnceAndDiscardsAbandonedComposition() {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let field = RemoteKeyField(keyboard: RemoteKeyboard(client: client))
        field.wantsFocus = true
        field.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0))
        #expect(client.events.isEmpty)
        field.insertText("中文")
        #expect(client.events == ["down:1004e2d", "up:1004e2d", "down:1006587", "up:1006587"])
        field.setMarkedText("文", selectedRange: NSRange(location: 1, length: 0))
        field.unmarkText()
        #expect(Array(client.events.suffix(2)) == ["down:1006587", "up:1006587"])
        let count = client.events.count
        field.setMarkedText("abc", selectedRange: NSRange(location: 3, length: 0))
        field.wantsFocus = false
        _ = field.resignFirstResponder()
        field.unmarkText()
        #expect(client.events.count == count)
    }

    @Test func committedSymbolsAndAccessoryShiftUseProducedKeysyms() {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let keyboard = RemoteKeyboard(client: client)
        let field = RemoteKeyField(keyboard: keyboard)
        field.wantsFocus = true
        let symbols = "A!@#$%^&*()_+-=中文🖥"
        field.insertText(symbols)
        let expected = symbols.unicodeScalars.flatMap { scalar in
            let value = scalar.value <= 255 ? scalar.value : 0x01000000 | scalar.value
            let hex = String(value, radix: 16)
            return ["down:" + hex, "up:" + hex]
        }
        #expect(client.events == expected)
        keyboard.toggle(.shift)
        field.insertText("a")
        #expect(Array(client.events.suffix(4)) == ["down:ffe1", "down:41", "up:41", "up:ffe1"])
        keyboard.toggle(.shift)
        field.insertText("1")
        #expect(Array(client.events.suffix(4)) == ["down:ffe1", "down:21", "up:21", "up:ffe1"])
        field.deleteBackward()
        _ = field.textFieldShouldReturn(field)
        #expect(Array(client.events.suffix(4)) == ["down:ff08", "up:ff08", "down:ff0d", "up:ff0d"])
    }

    private func waitForFirstKey(_ client: RecordingMockSessionClient) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while client.events.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!client.events.isEmpty)
    }
}
