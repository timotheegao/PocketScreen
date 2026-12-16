import CoreGraphics
import Vision

struct LockSignal: Equatable {
    enum State { case unknown, desktop, suspected, locked, checkingDesktop }

    var episode: UInt64 = 0
    var reported: Bool?
    var visualPrompt = false
    var state = State.unknown
    var isLocked: Bool { state == .locked || state == .checkingDesktop || state == .suspected }
}

struct UnlockTarget: Equatable, Sendable {
    let generation: UInt64
    let episode: UInt64
    let region: CGRect
    let point: CGPoint

    func matches(_ other: Self) -> Bool {
        generation == other.generation && episode == other.episode && region == other.region
            && abs(point.x - other.point.x) <= 8 && abs(point.y - other.point.y) <= 8
    }
}

struct LockEvidence {
    struct Line: Sendable {
        let text: String
        let confidence: Float
        let bounds: CGRect
    }

    private(set) var signal = LockSignal()
    private var lastPrompt = false
    private var lastReport: Bool?

    mutating func observe(report: Bool?, prompt: Bool) {
        let newPrompt = prompt && !lastPrompt
        let leavingReport = lastReport == true && report == false
        lastPrompt = prompt
        if let report { lastReport = report }
        signal.reported = report
        if report == true || newPrompt {
            if !signal.isLocked { signal.episode &+= 1 }
            signal.state = .locked
            signal.visualPrompt = signal.visualPrompt || newPrompt
        } else if leavingReport && signal.isLocked {
            signal.state = .checkingDesktop
        }
    }

    mutating func confirmedDesktop() {
        guard signal.reported != true else { return }
        signal.state = .desktop
        signal.visualPrompt = false
    }

    static func inspect(_ frame: DesktopEvidence, username: String, reported: Bool?, visualPrompt: Bool,
                        region: CGRect, generation: UInt64, episode: UInt64) -> UnlockTarget? {
        guard reported == true || visualPrompt, !frame.hasMenuBar() else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "zh-Hans", "zh-Hant"]
        request.usesLanguageCorrection = false
        let handler = switch frame {
        case .image(let image): VNImageRequestHandler(cgImage: image)
        case .video(let buffer): VNImageRequestHandler(cvPixelBuffer: buffer)
        }
        guard (try? handler.perform([request])) != nil else { return nil }
        let lines = (request.results ?? []).compactMap { observation -> Line? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            return Line(text: candidate.string, confidence: candidate.confidence, bounds: observation.boundingBox)
        }
        return target(lines, username: username, reported: reported, visualPrompt: visualPrompt,
                      region: region, generation: generation, episode: episode)
    }

    static func target(_ lines: [Line], username: String, reported: Bool?, visualPrompt: Bool,
                       region: CGRect, generation: UInt64, episode: UInt64) -> UnlockTarget? {
        let labels: Set = ["enter password", "password", "输入密码", "輸入密碼"]
        let fieldZone = CGRect(x: 0.2, y: 0, width: 0.6, height: 0.7)
        let candidates = lines.filter { line in
            line.confidence >= 0.8 && fieldZone.contains(CGPoint(x: line.bounds.midX, y: line.bounds.midY))
                && labels.contains(normalize(line.text))
        }
        guard candidates.count == 1, let field = candidates.first, !region.isEmpty,
              reported == true || visualPrompt else { return nil }
        let neighborhood = lines.filter {
            $0.confidence >= 0.8 && abs($0.bounds.midX - field.bounds.midX) < 0.13
                && $0.bounds.midY > field.bounds.midY && $0.bounds.midY < field.bounds.midY + 0.20
        }
        let account = normalize(username)
        guard !account.isEmpty, neighborhood.contains(where: { normalize($0.text) == account }) else { return nil }
        let systemActions: Set = ["restart", "shut down", "sleep", "cancel", "重新启动", "关机", "睡眠", "取消",
                                  "重新啟動", "關機"]
        if reported != true {
            let actions = Set(lines.map { normalize($0.text) }).intersection(systemActions)
            let touchID = neighborhood.contains { normalize($0.text).contains("touch id") }
            guard actions.count >= 2 || touchID else { return nil }
        }
        return UnlockTarget(generation: generation, episode: episode, region: region,
                            point: CGPoint(x: field.bounds.midX * region.width, y: (1 - field.bounds.midY) * region.height))
    }

    private static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
