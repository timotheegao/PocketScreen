import Foundation
import Observation

enum UnlockError: LocalizedError {
    case unsupportedPassword
    var errorDescription: String? { String(localized: "Automatic entry supports printable ASCII characters only. Use the keyboard to enter this password.") }
}

@MainActor
struct UnlockSequencer {
    var pace: Duration = .milliseconds(38)

    func fill(
        _ password: String, on client: any RemoteSessionClient,
        submit: Bool = false, isActive: () -> Bool = { true }, clearModifiers: () -> Void
    ) async throws {
        let symbols = password.utf8
        guard !symbols.isEmpty, symbols.allSatisfy({ (32...126).contains($0) }) else {
            throw UnlockError.unsupportedPassword
        }
        let generation = client.attemptGeneration
        try Task.checkCancellation()
        guard isActive(), client.isInputReady else { throw CancellationError() }
        clearModifiers()
        for symbol in symbols {
            try Task.checkCancellation()
            guard isActive(), client.isInputReady, client.attemptGeneration == generation else {
                throw CancellationError()
            }
            client.tapKey(UInt32(symbol))
            await client.flushInput()
            try await Task.sleep(for: pace)
        }
        if submit {
            try Task.checkCancellation()
            guard isActive(), client.isInputReady, client.attemptGeneration == generation else {
                throw CancellationError()
            }
            client.tapKey(0xff0d)
            await client.flushInput()
        }
    }
}

enum RemoteModifier: String, CaseIterable {
    case shift = "⇧", control = "⌃", option = "⌥", command = "⌘"

    var keysym: UInt32 {
        switch self {
        case .shift: 0xffe1
        case .control: 0xffe3
        case .option: 0xffe7
        case .command: 0xffeb
        }
    }

    var label: String {
        switch self {
        case .shift: "Shift"
        case .control: "Control"
        case .option: "Option"
        case .command: "Command"
        }
    }
}

@MainActor @Observable
final class RemoteKeyboard {
    private(set) var armed: Set<RemoteModifier> = []
    private var heldModifiers: [UInt32: Int] = [:]
    private let client: any RemoteSessionClient

    init(client: any RemoteSessionClient) { self.client = client }

    func toggle(_ modifier: RemoteModifier) {
        if armed.remove(modifier) == nil { armed.insert(modifier) }
    }

    func clear() { armed.removeAll() }

    func tap(_ keysym: UInt32) {
        let modifiers = consumeModifiers()
        let symbol = modifiers.contains(RemoteModifier.shift.keysym) ? Self.shifted(keysym) : keysym
        client.tapKey(symbol)
        releaseModifiers(modifiers)
    }

    func consumeModifiers() -> [UInt32] {
        let modifiers = RemoteModifier.allCases.filter { armed.contains($0) }.map(\.keysym)
        clear()
        for modifier in modifiers { transition(modifier, down: true) }
        return modifiers
    }

    func releaseModifiers(_ modifiers: [UInt32]) {
        for modifier in modifiers.reversed() { transition(modifier, down: false) }
    }

    func transition(_ keysym: UInt32, down: Bool) {
        if (0xffe1...0xffee).contains(keysym) {
            let count = heldModifiers[keysym, default: 0]
            if down {
                heldModifiers[keysym] = count + 1
                guard count == 0 else { return }
            } else {
                guard count > 0 else { return }
                if count > 1 { heldModifiers[keysym] = count - 1; return }
                heldModifiers.removeValue(forKey: keysym)
            }
        }
        client.key(keysym, down: down)
    }

    func releaseAllModifiers() {
        clear()
        for symbol in heldModifiers.keys.sorted(by: >) { client.key(symbol, down: false) }
        heldModifiers.removeAll()
    }

    // The accessory Shift key uses the US punctuation printed on iOS's English keyboard.
    // Already-committed symbols (including IME text) retain their exact RFB keysym.
    static func shifted(_ symbol: UInt32) -> UInt32 {
        if (97...122).contains(symbol) { return symbol - 32 }
        let base = Array("`1234567890-=[]\\;',./".utf8)
        let shifted = Array("~!@#$%^&*()_+{}|:\"<>?".utf8)
        guard let byte = UInt8(exactly: symbol), let index = base.firstIndex(of: byte) else { return symbol }
        return UInt32(shifted[index])
    }

    func spotlight() {
        clear()
        toggle(.command)
        tap(32)
    }

    static func keysym(_ value: Unicode.Scalar) -> UInt32? {
        switch value.value {
        case 9: 0xff09
        case 10, 13: 0xff0d
        case 32...126, 160...255: value.value
        case 256...0x10ffff: 0x01000000 | value.value
        default: nil
        }
    }
}
