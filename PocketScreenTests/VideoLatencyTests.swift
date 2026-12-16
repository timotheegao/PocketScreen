import AVFoundation
import Foundation
import CoreImage
import RFBRendering
import Testing
import VideoToolbox
@testable import rootshellVNC

/// A moving 720p source with seven high-contrast bars encoding the frame
/// number. Checking decoded pixels catches duplicate, stale or reordered frames.
private enum MovingDesktop {
    static let width = 1280
    static let height = 720
    static let count = 120
    enum Failure: Error { case status(OSStatus), missingData }

    static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw Failure.status(status) }
    }

    static func frame(_ number: Int) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        try check(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                      [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image))
        guard let image else { throw Failure.missingData }
        try check(CVPixelBufferLockBaseAddress(image, []))
        defer { CVPixelBufferUnlockBaseAddress(image, []) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let uv = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { throw Failure.missingData }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(image, 1) * height / 2)
        for row in 0..<height {
            let line = y.advanced(by: stride * row)
            memset(line, Int32(36 + ((row + number * 5) % 192)), width)
            memset(line.advanced(by: (number * 9) % (width - 140)), 232, 140)
            if row < 64 {
                for bit in 0..<7 {
                    memset(line.advanced(by: bit * 64), (number >> bit) & 1 == 1 ? 224 : 16, 64)
                }
            }
        }
        return image
    }

    private static let context = CIContext(options: [.cacheIntermediates: false])

    static func number(_ image: CVPixelBuffer) -> Int {
        guard CVPixelBufferGetWidth(image) == width, CVPixelBufferGetHeight(image) == height else { return -1 }
        switch CVPixelBufferGetPixelFormatType(image) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_32BGRA: break
        default:
            // Apple's hardware decoder can return lossless-compressed surfaces.
            // Only read the marker line and let Core Image interpret the format.
            var line = [UInt8](repeating: 0, count: 448 * 4)
            context.render(CIImage(cvPixelBuffer: image), toBitmap: &line, rowBytes: 448 * 4,
                           bounds: CGRect(x: 0, y: height - 32, width: 448, height: 1),
                           format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return (0..<7).reduce(0) { $0 | (line[($1 * 64 + 32) * 4] > 128 ? 1 << $1 : 0) }
        }
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return -1 }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let planar = CVPixelBufferIsPlanar(image)
        guard let base = planar ? CVPixelBufferGetBaseAddressOfPlane(image, 0)
                : CVPixelBufferGetBaseAddress(image) else { return -1 }
        let stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(image, 0) : CVPixelBufferGetBytesPerRow(image)
        return (0..<7).reduce(0) { value, bit in
            let offset = 32 * stride + (bit * 64 + 32) * (planar ? 1 : 4)
            return value | (base.load(fromByteOffset: offset, as: UInt8.self) > 128 ? 1 << bit : 0)
        }
    }

    static func encode(into receiver: VideoReceiver) async throws {
        var session: VTCompressionSession?
        #if targetEnvironment(simulator)
        let spec: CFDictionary? = nil
        #else
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        #endif
        try check(VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                             codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec,
                                             imageBufferAttributes: nil, compressedDataAllocator: nil,
                                             outputCallback: nil, refcon: nil, compressionSessionOut: &session))
        guard let session else { throw Failure.missingData }
        defer { VTCompressionSessionInvalidate(session) }
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue))
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse))
        try check(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: 60 as CFNumber))
        try check(VTCompressionSessionPrepareToEncodeFrames(session))
        #if !targetEnvironment(simulator)
        var hardware: CFTypeRef?
        let hwStatus = withUnsafeMutablePointer(to: &hardware) { out in
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: nil, valueOut: out)
        }
        try check(hwStatus)
        try #require(hardware as? Bool == true)
        print("HEVC hardware encoding verified")
        #endif
        let start = ContinuousClock.now
        var due = start
        for id in 0..<count {
            let image = try frame(id)
            try await Task.sleep(until: due, tolerance: .microseconds(100), clock: .continuous)
            due = max(due + .nanoseconds(1_000_000_000 / 60), .now + .milliseconds(12))
            try check(VTCompressionSessionEncodeFrame(
                session, imageBuffer: image, presentationTimeStamp: CMTime(value: Int64(id), timescale: 60),
                duration: CMTime(value: 1, timescale: 60), frameProperties: nil, infoFlagsOut: nil
            ) { status, _, sample in
                guard status == noErr, let sample else { Issue.record("HEVC encoder status \(status)"); return }
                do { try receiver.receive(sample, id: id) }
                catch { Issue.record("HEVC packetization failed: \(error)") }
            })
        }
        try check(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid))
        print("HEVC encode elapsed=\(start.duration(to: .now))")
    }

    static func nals(_ sample: CMSampleBuffer, first: Bool) throws -> [Data] {
        var units: [Data] = []
        guard let description = sample.formatDescription, let block = sample.dataBuffer else { throw Failure.missingData }
        if first {
            for index in 0...2 {
                var bytes: UnsafePointer<UInt8>?
                var size = 0
                var header: Int32 = 0
                try check(CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    description, parameterSetIndex: index, parameterSetPointerOut: &bytes, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: &header))
                guard let bytes, header == 4 else { throw Failure.missingData }
                units.append(Data(bytes: bytes, count: size))
            }
        }
        var data = Data(count: CMBlockBufferGetDataLength(block))
        try data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.missingData }
            try check(CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: base))
        }
        var offset = 0
        while offset + 4 <= data.count {
            let size = data[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            offset += 4
            guard size >= 2, offset + size <= data.count else { throw Failure.missingData }
            units.append(data.subdata(in: offset..<(offset + size)))
            offset += size
        }
        guard offset == data.count else { throw Failure.missingData }
        return units
    }
}

private final class VideoReceiver: @unchecked Sendable {
    let manager = VideoStreamManager()
    private let lock = NSLock()
    private var enqueued: [Int: CFTimeInterval] = [:]
    private var packetCount = 0
    private struct ReadOnlyFrame: @unchecked Sendable { let buffer: CVPixelBuffer }
    private let inspection = DispatchQueue(label: "PocketScreenTests.HEVC.inspection")
    private var identities: [ObjectIdentifier: Int] = [:]
    private var decoded: [Int] = []
    private var decodeTimes: [Double] = []
    private var peak = 0

    var result: (packets: Int, frames: [Int], times: [Double], peak: Int) {
        inspection.sync { lock.withLock { (packetCount, decoded, decodeTimes, peak) } }
    }

    func receive(_ sample: CMSampleBuffer, id: Int) throws {
        let units = try MovingDesktop.nals(sample, first: id == 0)
        var packets: [Data] = []
        let start = lock.withLock { packetCount }
        func append(_ payload: Data, last: Bool) {
            let sequence = UInt16(truncatingIfNeeded: start + packets.count)
            var packet = Data([0x80, last ? 0xe4 : 100, UInt8(sequence >> 8), UInt8(truncatingIfNeeded: sequence)])
            withUnsafeBytes(of: UInt32(id * 1500).bigEndian) { packet.append(contentsOf: $0) }
            packet.append(contentsOf: [0, 0, 0, 1])
            packet.append(payload)
            packets.append(packet)
        }
        for (index, nal) in units.enumerated() {
            let last = index == units.count - 1
            if nal.count <= 1100 { append(nal, last: last); continue }
            for offset in stride(from: 2, to: nal.count, by: 1097) {
                let end = min(offset + 1097, nal.count)
                var type = (nal[0] >> 1) & 63
                if offset == 2 { type |= 0x80 }
                if end == nal.count { type |= 0x40 }
                var fragment = Data([(nal[0] & 0x81) | 98, nal[1], type])
                fragment.append(nal[offset..<end])
                append(fragment, last: last && end == nal.count)
            }
        }
        lock.withLock {
            packetCount += packets.count
            enqueued[id] = CACurrentMediaTime()
            peak = max(peak, enqueued.count - decodeTimes.count)
        }
        manager.feedRTPBatch(packets)
    }

    func record(_ image: CVPixelBuffer) {
        let time = CACurrentMediaTime()
        lock.withLock {
            let index = decodeTimes.count
            identities[ObjectIdentifier(image)] = index
            if let start = enqueued[index] { decodeTimes.append((time - start) * 1000) }
        }
        // Reading compressed surfaces can compile a Core Image kernel. Keep
        // verification off both the decoder lane and the UI commit path.
        let frame = ReadOnlyFrame(buffer: image)
        inspection.async { [self] in
            let id = MovingDesktop.number(frame.buffer)
            lock.withLock { decoded.append(id) }
        }
    }

    func commit(_ image: CVPixelBuffer) -> (Int, Double)? {
        let time = CACurrentMediaTime()
        return lock.withLock {
            guard let id = identities[ObjectIdentifier(image)], let start = enqueued[id] else { return nil }
            return (id, (time - start) * 1000)
        }
    }
}

struct VideoLatencyTests {
    @MainActor @Test func realTimeHEVCOverRTP() async throws {
        let receiver = VideoReceiver()
        let renderer = VideoBandLayerRenderer()
        renderer.setScreenSize(width: MovingDesktop.width, height: MovingDesktop.height)
        renderer.setViewBounds(CGRect(x: 0, y: 0, width: 640, height: 360))
        renderer.configureExpectedBandCount(1)
        var presented: [Int] = []
        var times: [Double] = []
        renderer.onFrameCommitted = { image, _ in
            guard let (id, elapsed) = receiver.commit(image) else {
                Issue.record("Expected the original decoder surface")
                return
            }
            presented.append(id)
            times.append(elapsed)
        }
        let coalescer = BandFrameCoalescer(renderer: renderer, expectedSourceCount: 1)
        receiver.manager.startStream(streamID: 1, width: MovingDesktop.width, height: MovingDesktop.height,
                                     usesDecodingOrderNumbers: false, numberOfTiles: 1) { image, ssrc in
            receiver.record(image)
            coalescer.submit(ssrc: ssrc, pixelBuffer: image)
        }
        defer {
            receiver.manager.stopStream()
            coalescer.invalidate()
            renderer.reset()
        }
        try await Task.detached(priority: .userInitiated) { try await MovingDesktop.encode(into: receiver) }.value
        let deadline = ContinuousClock.now + .seconds(3)
        while presented.last != MovingDesktop.count - 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let result = receiver.result
        let progress = receiver.manager.decodeProgress
        #expect(progress.submittedFrameCount == MovingDesktop.count)
        #expect(progress.decoderOutputCount == MovingDesktop.count)
        #expect(receiver.manager.lossStatsSnapshot.gapsDetected == 0)
        #expect(result.frames == Array(0..<MovingDesktop.count))
        #expect(presented == Set(presented).sorted())
        #expect(presented.count >= 100)
        #expect(presented.last == MovingDesktop.count - 1)
        #expect(renderer.partialCommitCount == 0)
        try #require(result.times.count == MovingDesktop.count && !times.isEmpty)
        func percentile(_ values: [Double], _ p: Double) -> Double {
            values.sorted()[Int(ceil(Double(values.count) * p)) - 1]
        }
        let median = percentile(result.times, 0.50)
        let p95 = percentile(result.times, 0.95)
        print("HEVC 720p60 packets=\(result.packets) decoded=\(result.frames.count) committed=\(presented.count) peak=\(result.peak) decode_ms=\(median),\(p95) commit_ms=\(percentile(times, 0.5)),\(percentile(times, 0.95))")
        #expect(result.peak <= 3)
        #expect(median < 10)
        #expect(p95 < 1000.0 / 60)
    }
}
