import Testing
import UIKit
@testable import PocketScreen

@MainActor
struct RemoteKeyboardTests {
    @Test func retainsLockedOwnerAfterChordWhileHardwareSharesIt() async {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let start = ContinuousClock.now
        var time = start
        let keyboard = RemoteKeyboard(client: client, now: { time }, sleepUntil: { deadline in
            #expect(time.duration(to: deadline) == .milliseconds(75))
            time = deadline
        })
        keyboard.toggle(.command)
        time = start + .milliseconds(300)
        keyboard.toggle(.command)
        keyboard.hardwareDown(usage: 0xe3, symbol: 0xffeb, flags: .command)
        keyboard.tap(0xff09)
        keyboard.hardwareUp(usage: 0xe3)
        await keyboard.waitForIdle()
        #expect(keyboard.locked == [.command])
        #expect(client.events == ["down:ffeb", "down:ff09", "up:ff09"])
        keyboard.toggle(.command)
        await keyboard.waitForIdle()
        #expect(client.events.last == "up:ffeb")
        #expect(time == start + .milliseconds(375))
    }

    @Test func retiredGenerationNeverReceivesOldKeyUp() async {
        let client = RecordingMockSessionClient(drawDesktop: false)
        let keyboard = RemoteKeyboard(client: client)
        keyboard.hardwareDown(usage: 0xe6, symbol: 0xffe8, flags: .alternate)
        await keyboard.waitForIdle()
        client.attemptGeneration &+= 1
        keyboard.releaseAll()
        keyboard.hardwareUp(usage: 0xe6)
        #expect(client.events == ["down:ffe8"])
    }

    @Test func translatesFKeysAndMacModifierPairs() {
        for number in 1...12 {
            let symbol = MacKeyMapping.symbol(usage: UInt32(0x39 + number), characters: "",
                                              ignoringModifiers: "", flags: [])
            #expect(symbol == UInt32(0xffbd + number))
        }
        #expect(MacKeyMapping.symbol(usage: 0xe6, characters: "", ignoringModifiers: "", flags: .alternate) == 0xffe8)
        #expect(MacKeyMapping.symbol(usage: 6, characters: "\u{3}", ignoringModifiers: "c", flags: .control) == 0x63)
    }
}
