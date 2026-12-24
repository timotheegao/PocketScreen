import Observation
import UIKit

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
    static let chordReleaseDelay: Duration = .milliseconds(75)
    static let doubleTapInterval: Duration = .milliseconds(300)

    private enum Owner: Hashable {
        case physical(UInt32), inferred(UInt32), armed(UInt32), locked(RemoteModifier), chord(UUID)
    }

    private enum Action {
        case target([UInt32], [RemoteModifier], explicit: Bool)
        case lock(RemoteModifier, Bool)
        case down(UInt32, UInt32, UIKeyModifierFlags, [RemoteModifier])
        case up(UInt32)
    }

    private struct HardwareKey {
        let symbol: UInt32
        let inferred: [UInt32]
        let armed: [UInt32]
        let deadline: ContinuousClock.Instant
    }

    private(set) var armed: Set<RemoteModifier> = []
    private(set) var locked: Set<RemoteModifier> = []
    private(set) var status: String?
    @ObservationIgnored private var physical = Set<UInt32>()
    @ObservationIgnored private var hardware: [UInt32: HardwareKey] = [:]
    @ObservationIgnored private var owners: [UInt32: Set<Owner>] = [:]
    @ObservationIgnored private var order: [UInt32] = []
    @ObservationIgnored private var pending: [Action] = []
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var token = UUID()
    @ObservationIgnored private var generation: UInt64
    @ObservationIgnored private var lastTap: (RemoteModifier, ContinuousClock.Instant)?
    private let client: any RemoteSessionClient
    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleepUntil: @MainActor (ContinuousClock.Instant) async throws -> Void

    var hasPhysicalKeys: Bool { !physical.isEmpty }
    var clipboard: RemoteClipboard { client.clipboard }

    init(client: any RemoteSessionClient, now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         sleepUntil: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = {
             try await Task.sleep(until: $0, clock: .continuous)
         }) {
        self.client = client
        self.now = now
        self.sleepUntil = sleepUntil
        generation = client.attemptGeneration
    }

    func toggle(_ modifier: RemoteModifier) {
        if locked.contains(modifier) {
            setLocked(modifier, false)
        } else if armed.remove(modifier) != nil {
            if let (previous, time) = lastTap, previous == modifier,
               time.duration(to: now()) <= Self.doubleTapInterval {
                setLocked(modifier, true)
            } else {
                lastTap = nil
            }
        } else {
            armed.insert(modifier)
            lastTap = (modifier, now())
        }
    }

    func setLocked(_ modifier: RemoteModifier, _ enabled: Bool) {
        lastTap = nil
        armed.remove(modifier)
        if enabled { locked.insert(modifier) } else { locked.remove(modifier) }
        enqueue(.lock(modifier, enabled))
    }

    func clear() {
        armed.removeAll()
        lastTap = nil
    }

    func tap(_ keysym: UInt32) {
        let modifiers = consumeArmed()
        let symbol = modifiers.contains(.shift) || locked.contains(.shift) ? Self.shifted(keysym) : keysym
        targets([symbol], modifiers: modifiers)
    }

    func commit(_ text: String) {
        let modifiers = consumeArmed()
        let symbols = text.unicodeScalars.compactMap(Self.keysym)
        let shifted = symbols.count == 1 && (modifiers.contains(.shift) || locked.contains(.shift))
        targets(shifted ? symbols.map(Self.shifted) : symbols, modifiers: modifiers)
    }

    private func targets(_ symbols: [UInt32], modifiers: [RemoteModifier]) {
        guard !symbols.isEmpty else { return }
        if worker == nil, modifiers.isEmpty, locked.isEmpty, client.isInputReady,
           generation == client.attemptGeneration {
            for symbol in symbols { client.tapKey(symbol) }
        } else {
            enqueue(.target(symbols, modifiers, explicit: false))
        }
    }

    func chord(_ keysym: UInt32, modifiers: [RemoteModifier]) {
        clear()
        enqueue(.target([keysym], modifiers, explicit: true))
    }

    func verifiedPaste() -> Bool {
        guard !hasPhysicalKeys, client.isInputReady, generation == client.attemptGeneration else { return false }
        releaseAll()
        chord(0x76, modifiers: [.command])
        return true
    }

    func desktopShortcut(_ gesture: DesktopGesture) {
        guard !client.lockSignal.isLocked else { return }
        let arrow: UInt32
        switch gesture {
        case .previousSpace: arrow = 0xff51
        case .missionControl: arrow = 0xff52
        case .nextSpace: arrow = 0xff53
        case .appWindows: arrow = 0xff54
        case .controls: return
        }
        chord(arrow, modifiers: [.control])
    }

    func spotlight() { chord(32, modifiers: [.command]) }

    func hardwareDown(usage: UInt32, symbol: UInt32, flags: UIKeyModifierFlags) {
        guard physical.insert(usage).inserted else { return }
        let modifiers = Self.isModifier(symbol) ? [] : consumeArmed()
        lastTap = nil
        enqueue(.down(usage, symbol, flags, modifiers))
    }

    func hardwareUp(usage: UInt32) {
        guard physical.remove(usage) != nil else { return }
        enqueue(.up(usage))
    }

    func releaseAllModifiers() { releaseAll() }

    func releaseAll() {
        if generation == client.attemptGeneration {
            for symbol in order.reversed() { client.key(symbol, down: false) }
            client.releaseAllInput()
        }
        abandonRetiredGeneration()
    }

    func abandonRetiredGeneration() {
        token = UUID()
        worker?.cancel()
        worker = nil
        pending.removeAll()
        hardware.removeAll()
        physical.removeAll()
        owners.removeAll()
        order.removeAll()
        status = nil
        clear()
        locked.removeAll()
        generation = client.attemptGeneration
    }

    func waitForIdle() async { await worker?.value }

    private func consumeArmed() -> [RemoteModifier] {
        let result = RemoteModifier.allCases.filter(armed.contains)
        clear()
        return result
    }

    private func enqueue(_ action: Action) {
        guard client.isInputReady else { return }
        status = nil
        if generation != client.attemptGeneration { abandonRetiredGeneration() }
        guard pending.count < 64 else {
            releaseAll()
            status = String(localized: "Input stopped. Try typing again.")
            return
        }
        pending.append(action)
        guard worker == nil else { return }
        let token = self.token
        worker = Task { [weak self] in
            guard let self else { return }
            defer { if self.token == token { self.worker = nil } }
            while self.isValid(token), !self.pending.isEmpty {
                let next = self.pending.removeFirst()
                do { try await self.perform(next, token: token) } catch { return }
            }
        }
    }

    private func isValid(_ token: UUID) -> Bool {
        !Task.isCancelled && token == self.token && client.isInputReady && generation == client.attemptGeneration
    }

    private func perform(_ action: Action, token: UUID) async throws {
        switch action {
        case .lock(let modifier, let lock):
            if lock { hold(modifier.keysym, owner: .locked(modifier)) }
            else { release(modifier.keysym, owner: .locked(modifier)) }
        case .target(let symbols, let modifiers, let explicit):
            let held = order.filter(Self.isModifier)
            if explicit && held.contains(where: { symbol in
                !modifiers.contains { symbol == $0.keysym || symbol == $0.keysym + 1 }
            }) {
                status = String(localized: "Release the other keys first.")
                return
            }
            let owner = Owner.chord(UUID())
            let added = modifiers.map(\.keysym)
            for symbol in added { hold(symbol, owner: owner) }
            for symbol in symbols {
                hold(symbol, owner: owner)
                if !held.isEmpty || !added.isEmpty {
                    try await sleepUntil(now().advanced(by: Self.chordReleaseDelay))
                    guard isValid(token) else { return }
                }
                release(symbol, owner: owner)
            }
            for symbol in added.reversed() { release(symbol, owner: owner) }
        case .down(let usage, let symbol, let flags, let armed):
            let inferred = Self.isModifier(symbol) ? [] : inferredModifiers(flags)
            let armedSymbols = armed.map(\.keysym)
            for modifier in inferred { hold(modifier, owner: .inferred(usage)) }
            for modifier in armedSymbols { hold(modifier, owner: .armed(usage)) }
            hold(symbol, owner: .physical(usage))
            hardware[usage] = HardwareKey(symbol: symbol, inferred: inferred, armed: armedSymbols,
                                          deadline: now().advanced(by: Self.chordReleaseDelay))
        case .up(let usage):
            guard let key = hardware.removeValue(forKey: usage) else { return }
            if !key.armed.isEmpty, now() < key.deadline {
                try await sleepUntil(key.deadline)
                guard isValid(token) else { return }
            }
            release(key.symbol, owner: .physical(usage))
            for symbol in key.armed.reversed() { release(symbol, owner: .armed(usage)) }
            for symbol in key.inferred.reversed() { release(symbol, owner: .inferred(usage)) }
        }
    }

    private func inferredModifiers(_ flags: UIKeyModifierFlags) -> [UInt32] {
        let modifiers: [(RemoteModifier, UIKeyModifierFlags)] = [
            (.shift, .shift), (.control, .control), (.option, .alternate), (.command, .command)
        ]
        return modifiers.compactMap { modifier, flag in
            let symbol = modifier.keysym
            guard flags.contains(flag), owners[symbol] == nil, owners[symbol + 1] == nil else { return nil }
            return symbol
        }
    }

    private func hold(_ symbol: UInt32, owner: Owner) {
        let prior = owners[symbol]
        owners[symbol, default: []].insert(owner)
        if prior == nil {
            order.append(symbol)
            client.key(symbol, down: true)
        }
    }

    private func release(_ symbol: UInt32, owner: Owner) {
        guard owners[symbol]?.remove(owner) != nil, owners[symbol]?.isEmpty == true else { return }
        owners.removeValue(forKey: symbol)
        order.removeAll { $0 == symbol }
        client.key(symbol, down: false)
    }

    nonisolated static func isModifier(_ symbol: UInt32) -> Bool { (0xffe1...0xffee).contains(symbol) }

    nonisolated static func shifted(_ symbol: UInt32) -> UInt32 {
        if (97...122).contains(symbol) { return symbol - 32 }
        let base = Array("`1234567890-=[]\\;',./".utf8)
        let shifted = Array("~!@#$%^&*()_+{}|:\"<>?".utf8)
        guard let byte = UInt8(exactly: symbol), let index = base.firstIndex(of: byte) else { return symbol }
        return UInt32(shifted[index])
    }

    nonisolated static func keysym(_ value: Unicode.Scalar) -> UInt32? {
        switch value.value {
        case 9: 0xff09
        case 10, 13: 0xff0d
        case 32...126, 160...255: value.value
        case 256...0x10ffff: 0x01000000 | value.value
        default: nil
        }
    }
}
