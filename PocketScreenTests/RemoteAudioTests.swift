import Foundation
@testable import RFBRendering
import Testing
@testable import PocketScreen

@MainActor
struct RemoteAudioTests {
    @Test func muteAndStopRejectPacketsAndBalanceActivation() throws {
        let observations = AudioSessionSpy()
        let packet = Data([0x80, 101, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0x20, 0, 0, 0])
        var player: AppleRemoteAudioPlayer? = try AppleRemoteAudioPlayer(audioSession: .init(
            activate: { observations.record(true) }, deactivate: { observations.record(false) }
        ))
        weak let previous = player
        player?.updatePlaybackGate(false)
        player?.enqueueRTPPacket(packet)
        _ = player?.diagnosticsSnapshot()
        #expect(observations.values.isEmpty)
        player?.updatePlaybackGate(true)
        player?.enqueueRTPPacket(packet)
        _ = player?.diagnosticsSnapshot()
        #expect(observations.values == [true])
        player?.updatePlaybackGate(false)
        player?.updatePlaybackGate(true)
        player?.enqueueRTPPacket(packet)
        _ = player?.diagnosticsSnapshot()
        #expect(observations.values == [true, false, true])
        player?.stop()
        player?.stop()
        player?.updatePlaybackGate(true)
        player?.enqueueRTPPacket(packet)
        _ = player?.diagnosticsSnapshot()
        #expect(observations.values == [true, false, true, false])
        player = nil
        #expect(previous == nil)
    }

    @Test func defersPlaybackUntilActiveVideoAndLocksOnOutputLoss() {
        let controller = RemoteAudioController()
        var preferences = SessionPreferences()
        preferences.playRemoteAudio = true
        func step(attached: Bool = true, active: Bool = true, video: Bool = true,
                  locked: Bool = false, expected: Bool) -> RemoteAudioState {
            controller.reconcile(preferences, attached: attached, active: active, video: video,
                                 standard: false, locked: locked, phase: .running) {
                #expect($0 == expected)
            }
        }
        #expect(step(attached: false, expected: false) == .waitingForVideo)
        #expect(step(video: false, expected: false) == .waitingForVideo)
        #expect(step(expected: true) == .playing)
        #expect(step(locked: true, expected: false) == .locked)
        #expect(step(active: false, expected: false) == .waitingForVideo)
        #expect(step(expected: true) == .playing)
        controller.receive(.interruption)
        #expect(step(expected: false) == .interrupted)
        controller.receive(.recommendation(true))
        #expect(step(expected: true) == .playing)
        controller.receive(.routeLost)
        controller.receive(.recommendation(true))
        #expect(step(expected: false) == .needsResume)
        controller.resume()
        #expect(step(expected: true) == .playing)
        controller.receive(.mediaReset)
        #expect(controller.needsRebuild)
        #expect(step(expected: false) == .needsResume)
        preferences.playRemoteAudio = false
        #expect(step(expected: false) == .off)
    }
}


private final class AudioSessionSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [Bool] = []
    var values: [Bool] { lock.withLock { events } }
    func record(_ active: Bool) { lock.withLock { events.append(active) } }
}
