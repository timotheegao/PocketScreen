// Includes regression cases from rootshell-vnc dd8ad8c2 and 5ec9aff4.
// Copyright (c) 2026 Rootshell LLC, Kit Knox. MIT, see ../../LICENSE.
import Foundation
import XCTest
@testable import RFBTransport

final class PocketScreenMediaRecoveryTests: XCTestCase {
    private func makeReorderBuffer() -> AppleMediaRTPReorderBuffer {
        AppleMediaRTPReorderBuffer(
            startupHoldNanos: 8,
            maximumGapWaitNanos: 30,
            nackRetryNanos: 10,
            maximumBufferedPacketsPerStream: 64)
    }

    private func packet(_ value: UInt8) -> Data { Data([value]) }

    func testQueuedArrivalBeforeLossFlushDoesNotCloseQualityWindow() {
        let flush: UInt64 = 10_000_000_000
        XCTAssertFalse(TransportSession.appleMediaQualityWindowElapsed(
            startNanos: flush, nowNanos: flush - 1))
        XCTAssertFalse(TransportSession.appleMediaQualityWindowElapsed(
            startNanos: flush, nowNanos: flush + 4_999_999_999))
        XCTAssertTrue(TransportSession.appleMediaQualityWindowElapsed(
            startNanos: flush, nowNanos: flush + 5_000_000_000))
    }

    func testMediaInterruptionDiscardsHeldSiblingAndPreservesExpectedSequence() {
        var reorder = makeReorderBuffer()
        _ = reorder.insert(packet: packet(10), ssrc: 1, sequence: 10, nowNanos: 0)
        _ = reorder.insert(packet: packet(20), ssrc: 2, sequence: 20, nowNanos: 1)
        _ = reorder.flushExpired(nowNanos: 9)

        _ = reorder.insert(packet: packet(12), ssrc: 1, sequence: 12, nowNanos: 10)
        let held = reorder.insert(packet: packet(21), ssrc: 2, sequence: 21, nowNanos: 11)
        XCTAssertTrue(held.packets.isEmpty)

        reorder.markMediaInterruption()
        XCTAssertNil(reorder.nextDeadlineNanos)
        let resumed = reorder.insert(packet: packet(13), ssrc: 1, sequence: 13, nowNanos: 12)
        XCTAssertEqual(resumed.packets, [packet(13)])
        XCTAssertEqual(resumed.gaps, [.init(ssrc: 1, missingPacketCount: 2)])
    }

    func testMediaInterruptionRestartsStartupHoldOnNextPacket() {
        var reorder = makeReorderBuffer()
        _ = reorder.insert(packet: packet(10), ssrc: 1, sequence: 10, nowNanos: 0)
        reorder.markMediaInterruption()
        XCTAssertNil(reorder.nextDeadlineNanos)

        _ = reorder.insert(packet: packet(40), ssrc: 1, sequence: 40, nowNanos: 100)
        XCTAssertEqual(reorder.nextDeadlineNanos, 108)
        XCTAssertTrue(reorder.flushExpired(nowNanos: 107).packets.isEmpty)
        XCTAssertEqual(reorder.flushExpired(nowNanos: 108).packets, [packet(40)])
    }

    func testRepairedGapReleasesBothSourcesWithoutWaitingForTimeout() {
        var reorder = makeReorderBuffer()
        _ = reorder.insert(packet: packet(10), ssrc: 1, sequence: 10, nowNanos: 0)
        _ = reorder.insert(packet: packet(20), ssrc: 2, sequence: 20, nowNanos: 1)
        _ = reorder.flushExpired(nowNanos: 9)
        let missing = reorder.insert(packet: packet(12), ssrc: 1, sequence: 12, nowNanos: 10)
        XCTAssertEqual(missing.retransmissionRequests, [.init(ssrc: 1, missingSequences: [11])])
        XCTAssertTrue(reorder.insert(packet: packet(21), ssrc: 2, sequence: 21, nowNanos: 11).packets.isEmpty)
        let result = reorder.insert(packet: packet(11), ssrc: 1, sequence: 11, nowNanos: 12)
        XCTAssertEqual(result.packets, [packet(11), packet(12), packet(21)])
        XCTAssertTrue(result.gaps.isEmpty)
        XCTAssertNil(reorder.nextDeadlineNanos)
    }

    func testSingleStreamReleasesRepairedPrefixBeforeNextHole() {
        var reorder = makeReorderBuffer()
        _ = reorder.insert(packet: packet(10), ssrc: 1, sequence: 10, nowNanos: 0)
        _ = reorder.flushExpired(nowNanos: 8)
        _ = reorder.insert(packet: packet(12), ssrc: 1, sequence: 12, nowNanos: 10)
        _ = reorder.insert(packet: packet(14), ssrc: 1, sequence: 14, nowNanos: 11)

        let first = reorder.insert(packet: packet(11), ssrc: 1, sequence: 11, nowNanos: 12)
        XCTAssertEqual(first.packets, [packet(11), packet(12)])
        XCTAssertEqual(first.retransmissionRequests, [.init(ssrc: 1, missingSequences: [13])])
        XCTAssertTrue(first.gaps.isEmpty)
        XCTAssertEqual(reorder.queuedPacketCount, 1)

        let second = reorder.insert(packet: packet(13), ssrc: 1, sequence: 13, nowNanos: 13)
        XCTAssertEqual(second.packets, [packet(13), packet(14)])
        XCTAssertTrue(second.gaps.isEmpty)
        XCTAssertNil(reorder.nextDeadlineNanos)
    }

    func testInOrderVideoDoesNotWaitAfterStartup() {
        var reorder = makeReorderBuffer()
        _ = reorder.insert(packet: packet(1), ssrc: 7, sequence: 65535, nowNanos: 0)
        XCTAssertEqual(reorder.flushExpired(nowNanos: 8).packets, [packet(1)])
        let next = reorder.insert(packet: packet(2), ssrc: 7, sequence: 0, nowNanos: 9)
        XCTAssertEqual(next.packets, [packet(2)])
        XCTAssertTrue(next.gaps.isEmpty)
        XCTAssertNil(reorder.nextDeadlineNanos)
    }
}
