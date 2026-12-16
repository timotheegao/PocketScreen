import AudioToolbox
import AVFoundation
import Foundation
@testable import RFBRendering
import Testing
@testable import PocketScreen

@MainActor
struct RemoteAudioTests {
    @Test func physicalDisplayReopensOnlyAfterReplacementVideoIsReady() {
        let controller = RemoteAudioController()
        var settings = SessionPreferences()
        settings.playRemoteAudio = true
        func state(video: Bool, standard: Bool = false) -> RemoteAudioState {
            controller.reconcile(settings, attached: true, active: true, video: video,
                                 standard: standard, locked: false, phase: .running) {
                #expect($0 == (video && !standard))
            }
        }
        #expect(state(video: true) == .playing)
        settings.displaySizingMode = .physical
        #expect(state(video: false) == .waitingForVideo)
        #expect(state(video: false, standard: true) == .standard)
        #expect(state(video: true) == .playing)
    }

    @Test(.timeLimit(.minutes(1))) func liveELDRendererSurvivesMuteAndResume() async throws {
        let packets = try encodedTonePackets(count: 140)
        let player = try AppleRemoteAudioPlayer()
        defer { player.stop() }
        #expect(player.diagnosticsSnapshot().formatID == kAudioFormatMPEG4AAC_ELD)
        for start in [0, 70] {
            player.updatePlaybackGate(false)
            for packet in packets[start ..< start + 20] { player.enqueueRTPPacket(packet) }
            try await Task.sleep(for: .milliseconds(50))
            let muted = player.diagnosticsSnapshot()
            #expect(muted.phase == .muted)
            #expect(muted.queuedUnits == 0)
            #expect(muted.muted)
            #expect(muted.rate == 0)

            player.updatePlaybackGate(true)
            var clock: [Double] = []
            for packet in packets[start + 20 ..< start + 70] {
                player.enqueueRTPPacket(packet)
                try await Task.sleep(for: .milliseconds(10))
                let snapshot = player.diagnosticsSnapshot()
                try #require(snapshot.error == nil)
                try #require(!snapshot.rendererFailed)
                // setRate is asynchronous. Allow the previous clock to settle after a restart.
                if snapshot.queuedUnits >= 20, snapshot.phase == .running,
                   snapshot.status == .rendering, snapshot.rate > 0 {
                    clock.append(snapshot.time.seconds)
                }
            }
            let playing = player.diagnosticsSnapshot()
            print("ELD renderer format=\(playing.formatID), status=\(playing.status.rawValue), "
                + "error=\(String(describing: playing.error)), phase=\(playing.phase), rate=\(playing.rate), "
                + "clock=\(clock.first ?? -1)...\(clock.last ?? -1), units=\(playing.queuedUnits)")
            #expect(playing.phase == .running)
            #expect(!playing.muted)
            #expect(playing.status == .rendering)
            #expect(playing.rate > 0)
            #expect((clock.last ?? 0) - (clock.first ?? 0) > 0.1)
        }
    }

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
    @Test func outputLossWhileMutedOrWaitingDoesNotBlockFirstPlay() {
        let controller = RemoteAudioController()
        var preferences = SessionPreferences()
        func state(video: Bool = true) -> RemoteAudioState {
            controller.reconcile(preferences, attached: true, active: true, video: video,
                                 standard: false, locked: false, phase: .running) { _ in }
        }
        #expect(state() == .off)
        controller.receive(.routeLost)
        controller.receive(.interruption)
        controller.receive(.recommendation(false))
        preferences.playRemoteAudio = true
        #expect(state(video: false) == .waitingForVideo)
        controller.receive(.routeLost)
        controller.receive(.interruption)
        #expect(state(video: false) == .interrupted)
        controller.receive(.recommendation(false))
        #expect(state() == .playing)
    }

    @Test func togglingPlaybackClearsOrdinaryResumeButRetainsRequiredRebuild() {
        let controller = RemoteAudioController()
        var preferences = SessionPreferences()
        preferences.playRemoteAudio = true
        func state() -> RemoteAudioState {
            controller.reconcile(preferences, attached: true, active: true, video: true,
                                 standard: false, locked: false, phase: .running) { _ in }
        }
        #expect(state() == .playing)
        controller.receive(.interruption)
        #expect(state() == .interrupted)
        controller.receive(.routeLost)
        controller.receive(.recommendation(true))
        #expect(state() == .needsResume)
        preferences.playRemoteAudio = false
        #expect(state() == .off)
        preferences.playRemoteAudio = true
        #expect(state() == .playing)
        controller.receive(.interruption)
        #expect(state() == .interrupted)
        preferences.playRemoteAudio = false
        #expect(state() == .off)
        preferences.playRemoteAudio = true
        #expect(state() == .interrupted)
        controller.receive(.recommendation(false))
        #expect(state() == .playing)
        controller.receive(.mediaReset)
        preferences.playRemoteAudio = false
        #expect(state() == .off)
        preferences.playRemoteAudio = true
        #expect(state() == .needsResume)
        #expect(controller.needsRebuild)
    }

}


private final class AudioSessionSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [Bool] = []
    var values: [Bool] { lock.withLock { events } }
    func record(_ active: Bool) { lock.withLock { events.append(active) } }
}

/// Interleaved, signed 16-bit stereo PCM. The memory stays pinned throughout encoding.
private struct ToneSource {
    var next: UnsafeMutableRawPointer
    var frames: UInt32
}

private func encodedTonePackets(count: Int) throws -> [Data] {
    var pcm = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
        mBitsPerChannel: 16, mReserved: 0)
    var eld = AudioStreamBasicDescription(
        mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC_ELD, mFormatFlags: 0,
        mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0, mChannelsPerFrame: 2,
        mBitsPerChannel: 0, mReserved: 0)
    var encoder: AudioConverterRef?
    let status = AudioConverterNew(&pcm, &eld, &encoder)
    try #require(status == noErr)
    let converter = try #require(encoder)
    defer { AudioConverterDispose(converter) }
    var samples = (0 ..< (count + 8) * 480 * 2).map { index in
        Int16(sin(Double(index / 2) * 2 * .pi * 440 / 48_000) * 1024)
    }
    return try samples.withUnsafeMutableBytes { bytes in
        var source = ToneSource(next: bytes.baseAddress!, frames: UInt32(bytes.count / 4))
        var output = [UInt8](repeating: 0, count: 4096)
        return try (0 ..< count).map { index in
            try output.withUnsafeMutableBytes { storage in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: 2, mDataByteSize: UInt32(storage.count), mData: storage.baseAddress))
                var packetCount: UInt32 = 1
                var description = AudioStreamPacketDescription()
                let result = AudioConverterFillComplexBuffer(converter, { _, requested, input, _, context in
                    let source = context!.assumingMemoryBound(to: ToneSource.self)
                    let frames = min(requested.pointee, source.pointee.frames)
                    requested.pointee = frames
                    input.pointee.mNumberBuffers = 1
                    input.pointee.mBuffers = AudioBuffer(
                        mNumberChannels: 2, mDataByteSize: frames * 4, mData: source.pointee.next)
                    source.pointee.next += Int(frames * 4)
                    source.pointee.frames -= frames
                    return noErr
                }, &source, &packetCount, &buffers, &description)
                try #require(result == noErr)
                try #require(packetCount == 1 && description.mDataByteSize > 0)
                var packet = Data([0x80, 101])
                withUnsafeBytes(of: UInt16(index).bigEndian) { packet.append(contentsOf: $0) }
                withUnsafeBytes(of: UInt32(48_000 + index * 480).bigEndian) { packet.append(contentsOf: $0) }
                packet.append(contentsOf: [0, 0, 0, 1])
                let offset = Int(description.mStartOffset)
                packet.append(contentsOf: storage[offset ..< offset + Int(description.mDataByteSize)])
                return packet
            }
        }
    }
}
