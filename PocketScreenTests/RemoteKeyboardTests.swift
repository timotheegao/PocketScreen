import Testing
import UIKit
@testable import PocketScreen

@MainActor
struct RemoteKeyboardTests {
    @Test func hardwareResponderSurvivesCanvasGesturesAndRestoresAfterRestart() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let window = try #require(scene.keyWindow)
        let client = RecordingMockSessionClient(drawDesktop: false)
        let canvas = RemoteCanvas(client: client)
        let host = RemoteResponderHost(keyboard: RemoteKeyboard(client: client))
        window.addSubview(canvas)
        window.addSubview(host)
        defer {
            host.detach()
            canvas.detach()
            host.removeFromSuperview()
            canvas.removeFromSuperview()
        }
        canvas.frame = window.bounds
        canvas.configure(size: client.framebufferSize, mode: .trackpad, resetCounter: 0, allowsInput: true,
                         generation: client.attemptGeneration, onInteraction: {})
        canvas.layoutIfNeeded()
        host.reconcileFocus(.hardware, generation: client.attemptGeneration, epoch: 0)
        try #require(host.hardware.isFirstResponder)
        let center = canvas.center
        let delta = CGPoint(x: 0, y: 20)
        let actions: [TouchMotion.Action] = [
            .click(center, 1), .dragBegan(center), .dragEnded,
            .scrollBegan(at: center, delta: delta, timestamp: 0),
            .scrollChanged(delta, timestamp: 0.02), .scrollEnded(.zero, timestamp: 0.04),
            .viewport(from: center, to: center, multiplier: 1.5)
        ]
        for action in actions {
            canvas.finishTouch([action])
            #expect(host.hardware.isFirstResponder)
        }
        #expect(client.eventLog.contains("scroll:"))
        host.reconcileFocus(.none, generation: client.attemptGeneration, epoch: 1)
        #expect(!host.hardware.isFirstResponder)
        client.attemptGeneration += 1
        host.reconcileFocus(.hardware, generation: client.attemptGeneration, epoch: 2)
        #expect(host.hardware.isFirstResponder)
    }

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
