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
        guard reported == true || visualPrompt, frame.menuBarDetected() == false else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US", "zh-Hans", "zh-Hant"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.001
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
        guard reported == true || visualPrompt, !region.isEmpty, !accountKey(username).isEmpty else { return nil }
        let labels: Set = ["enter password", "password", "输入密码", "輸入密碼"]
        let readable = lines.filter { $0.confidence >= 0.65 && !$0.bounds.isEmpty }
        let candidates = readable.filter { labels.contains(normalize($0.text)) }
        guard candidates.count == 1, let field = candidates.first, field.confidence >= 0.8,
              (0.2 ... 0.8).contains(field.bounds.midX), (0 ... 0.7).contains(field.bounds.midY) else { return nil }

        // A visual prompt alone can be triggered by an ordinary web form. Check the
        // whole picture, including fields and other accounts outside the center.
        let text = readable.map { normalize($0.text) }
        let conflicts = ["switch user", "other user", "guest user", "切换用户", "切換使用者", "其他用户", "其他使用者",
                         "访客用户", "訪客使用者", "://", "www.", "sign in", "log in", "sign up", "forgot password",
                         "email", "username", "remember me", "登录", "登入", "注册", "邮箱", "用户名", "忘记密码"]
        guard !text.contains(where: { line in
            !isTouchID(line) && conflicts.contains(where: line.contains)
        }) else { return nil }

        let systemActions: Set = ["restart", "shut down", "sleep", "cancel", "重新启动", "关机", "睡眠", "取消",
                                  "重新啟動", "關機"]
        let actions = Set(readable.filter { $0.bounds.midY < 0.18 && $0.confidence >= 0.8 }
            .map { normalize($0.text) }).intersection(systemActions)
        let nearby = readable.filter {
            abs($0.bounds.midX - field.bounds.midX) <= 0.15 && abs($0.bounds.midY - field.bounds.midY) < 0.2
        }
        let touchID = nearby.contains { $0.confidence >= 0.8 && isTouchID($0.text) }
        let captions = readable.filter {
            $0.bounds.midY > field.bounds.maxY && $0.bounds.midY < field.bounds.midY + 0.20
                && !isTouchID($0.text) && !systemActions.contains(normalize($0.text))
        }
        // A row of labels beneath different avatars is ambiguous even if one
        // label matches the saved account. Never select between users.
        for label in captions {
            if captions.contains(where: {
                abs($0.bounds.midY - label.bounds.midY) < 0.035 && abs($0.bounds.midX - label.bounds.midX) > 0.10
            }) { return nil }
        }
        let centered = captions.filter { abs($0.bounds.midX - field.bounds.midX) < 0.13 && $0.confidence >= 0.8 }
        let matchesAccount = centered.contains { accountKey($0.text) == accountKey(username) }
        if reported != true {
            // UnlockSequencer requires two stable samples before clicking on
            // visual-only locks, then a fresh sample after the click.
            let isolatedAccount = centered.count == 1 && abs(field.bounds.midX - 0.5) < 0.10
                && (matchesAccount || field.bounds.midY < 0.18)
                && readable.filter { $0.bounds.midY < 0.7 }.count == 2
            guard touchID || actions.count >= 2 || isolatedAccount else { return nil }
        }
        // Vision normalizes the already selected display, with a bottom-left
        // origin. Only CanvasPresentation.coordinates adds the RFB origin.
        return UnlockTarget(generation: generation, episode: episode, region: region,
                            point: CGPoint(x: field.bounds.midX * region.width, y: (1 - field.bounds.midY) * region.height))
    }

    private static func isTouchID(_ text: String) -> Bool {
        let key = accountKey(text)
        return key.contains("touchid") || key.contains("触控id") || key.contains("觸控id")
    }

    private static func accountKey(_ text: String) -> String {
        normalize(text).filter { $0.isLetter || $0.isNumber }
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
