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
        isActive: () -> Bool = { true }, clearModifiers: () -> Void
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
    }
}


enum UnlockTargetError: LocalizedError {
    case unconfirmed
    var errorDescription: String? {
        String(localized: "Couldn’t confirm the password field. Tap it on your Mac’s screen and use Manual Unlock.")
    }
}

extension UnlockSequencer {
    func unlock(
        _ password: String, on client: any RemoteSessionClient,
        isActive: () -> Bool, phase: (UnlockPhase) -> Void
    ) async throws {
        guard !password.isEmpty, password.utf8.allSatisfy({ (32...126).contains($0) }) else {
            throw UnlockError.unsupportedPassword
        }
        let generation = client.attemptGeneration
        let episode = client.lockSignal.episode
        let region = client.presentation.region
        func check() throws {
            try Task.checkCancellation()
            guard isActive(), client.isInputReady, client.allowsSavedPasswordEntry,
                  client.attemptGeneration == generation, client.lockSignal.episode == episode, client.lockSignal.state == .locked,
                  client.presentation.region == region else { throw CancellationError() }
        }

        try check()
        phase(.waking)
        client.wake()
        await client.flushInput()
        try check()
        try await Task.sleep(for: .milliseconds(350))
        try check()
        phase(.checkingField)
        // Bound the age of each OCR sample independently. Three accurate
        // 5K scans plus the settling delays can exceed a single 3 s budget.
        func sample() async throws -> UnlockTarget? {
            let deadline = ContinuousClock.now + .seconds(3)
            let target = await client.inspectUnlockTarget()
            try check()
            guard ContinuousClock.now < deadline else { throw UnlockTargetError.unconfirmed }
            return target
        }
        var candidate = try await sample()
        if candidate == nil || client.lockSignal.reported != true {
            try await Task.sleep(for: .milliseconds(700))
            try check()
            let second = try await sample()
            if let first = candidate, let second, !first.matches(second) {
                throw UnlockTargetError.unconfirmed
            }
            if candidate == nil, client.lockSignal.reported != true { throw UnlockTargetError.unconfirmed }
            candidate = second
        }
        guard let candidate, candidate.generation == generation, candidate.episode == episode,
              candidate.region == region else { throw UnlockTargetError.unconfirmed }
        client.pointer(candidate.point, mask: 0)
        client.pointer(candidate.point, mask: 1)
        client.pointer(candidate.point, mask: 0)
        await client.flushInput()
        try check()
        try await Task.sleep(for: .milliseconds(150))
        try check()
        guard let captured = try await sample(), candidate.matches(captured) else { throw UnlockTargetError.unconfirmed }
        try await Task.sleep(for: .milliseconds(50))
        try check()
        phase(.entering)
        try await fill(password, on: client, isActive: {
            isActive() && client.allowsSavedPasswordEntry && client.lockSignal.episode == episode && client.lockSignal.state == .locked
                && client.presentation.region == region
        }, clearModifiers: {})
        try check()
        client.tapKey(0xff0d)
        await client.flushInput()
        try Task.checkCancellation()
        client.checkDesktopAfterReturn()
    }
}
