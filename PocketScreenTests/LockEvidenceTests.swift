import UIKit
import Testing
@testable import PocketScreen

struct LockEvidenceTests {
    @Test func consumesOneEpisodeAcrossTransportAndPromptChanges() {
        var evidence = LockEvidence()
        evidence.observe(report: true, prompt: true)
        #expect(evidence.signal.episode == 1)
        evidence.observe(report: nil, prompt: false)
        #expect(evidence.signal.isLocked)
        evidence.observe(report: true, prompt: true)
        #expect(evidence.signal.episode == 1)
        evidence.observe(report: false, prompt: false)
        #expect(evidence.signal.state == .checkingDesktop)
        evidence.confirmedDesktop()
        #expect(evidence.signal.state == .desktop)
        evidence.observe(report: false, prompt: true)
        #expect(evidence.signal.state == .locked)
        #expect(evidence.signal.episode == 2)
    }

    private func line(_ text: String, _ x: CGFloat, _ y: CGFloat, confidence: Float = 0.95) -> LockEvidence.Line {
        .init(text: text, confidence: confidence, bounds: CGRect(x: x - 0.05, y: y - 0.015, width: 0.10, height: 0.03))
    }

    private func target(_ lines: [LockEvidence.Line], reported: Bool? = true, visual: Bool = true) -> UnlockTarget? {
        LockEvidence.target(lines, username: "linxiaoyu", reported: reported, visualPrompt: visual,
                            region: CGRect(x: 1920, y: 20, width: 1000, height: 800), generation: 3, episode: 8)
    }

    @Test func fullNameAndSingleUserNickname() {
        let field = line("输入密码", 0.5, 0.30)
        let nickname = line("大大", 0.5, 0.40)
        for name in ["Lin Xiaoyu", "LIN Xiao-Yu", "lin.xiao_yu"] {
            #expect(target([field, line(name, 0.5, 0.40)], reported: false)?.point == CGPoint(x: 500, y: 560))
        }
        #expect(target([field, nickname], visual: false) != nil)
        #expect(target([field], visual: false) != nil)
        #expect(target([field, nickname, line("Use Touch ID", 0.5, 0.22)], reported: false) != nil)
        #expect(target([field, nickname, line("睡眠", 0.3, 0.08), line("重新启动", 0.5, 0.08)], reported: nil) != nil)
        #expect(target([field, nickname], reported: false) == nil)
        #expect(target([line("输入密码", 0.5, 0.09), line("大大", 0.5, 0.15)], reported: false) != nil)
        #expect(target([field, nickname], reported: nil, visual: false) == nil)
    }

    @Test func chineseTouchIDHintIdentifiesVisualLockWithoutSystemButtons() {
        for name in ["Lin Xiaoyu", "大大"] {
            let lines = [line(name, 0.5, 0.40), line("输入密码", 0.5, 0.30),
                         line("使用触控 ID 或输入密码", 0.5, 0.22)]
            #expect(target(lines, reported: false)?.point == CGPoint(x: 500, y: 560))
            #expect(target(lines, reported: false, visual: false) == nil)
            #expect(target(lines + [line("登录", 0.5, 0.15)], reported: false) == nil)
        }
        let traditional = [line("大大", 0.5, 0.40), line("輸入密碼", 0.5, 0.30),
                           line("使用觸控 ID 或輸入密碼", 0.5, 0.22)]
        #expect(target(traditional, reported: false)?.point == CGPoint(x: 500, y: 560))
    }

    @Test func rejectsConflictingUsersAndEmbeddedWebForms() {
        let field = line("Enter Password", 0.5, 0.32)
        let user = line("Lin Xiaoyu", 0.5, 0.4)
        #expect(target([field, user, line("Visitor", 0.7, 0.4)]) == nil)
        #expect(target([field, user, line("Switch User", 0.9, 0.05)]) == nil)
        #expect(target([field, user, line("Password", 0.9, 0.83)]) == nil)
        #expect(target([line("Password", 0.5, 0.32, confidence: 0.79), user]) == nil)
        #expect(target([field, user, line("Sign In", 0.5, 0.24)], reported: false) == nil)
        #expect(target([field, user, line("https://example.org", 0.4, 0.85)]) == nil)
        #expect(target([field, user, line("Email", 0.4, 0.55), line("Touch ID", 0.5, 0.22)]) == nil)
    }

    @Test func mapsNormalizedFieldToRFBOnce() throws {
        for region in [CGRect(x: 0, y: 0, width: 5120, height: 2880),
                       CGRect(x: 1920, y: 20, width: 1280, height: 800),
                       CGRect(x: 1920, y: 20, width: 2560, height: 1600)] {
            let target = try #require(LockEvidence.target([line("Password", 0.45, 0.25)], username: "studio",
                                                         reported: true, visualPrompt: false, region: region,
                                                         generation: 3, episode: 8))
            let (x, y) = CanvasPresentation(path: .standard, region: region).coordinates(target.point)
            #expect(x == UInt16(region.minX + region.width * 0.45))
            #expect(y == UInt16(region.minY + region.height * 0.75))
        }
    }

    @Test @MainActor func visionOnRetinaLockAndDesktop() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2560, height: 1440), format: format)
        let region = CGRect(x: 320, y: 80, width: 5120, height: 2880)
        let sampleName = "Studio"
        func inspect(menu: Bool) async throws -> UnlockTarget? {
            let image = renderer.image { context in
                UIColor.darkGray.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 2560, height: 1440))
                func draw(_ text: NSString, center: CGPoint, size: CGFloat) {
                    let style: [NSAttributedString.Key: Any] = [.foregroundColor: UIColor.white,
                                                              .font: UIFont.systemFont(ofSize: size)]
                    let bounds = text.size(withAttributes: style)
                    text.draw(at: CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2),
                              withAttributes: style)
                }
                draw(sampleName as NSString, center: CGPoint(x: 1280, y: 1230), size: 26)
                draw("Enter Password", center: CGPoint(x: 1280, y: 1280), size: 18)
                if menu {
                    draw("Finder    File    Edit    View    Window    Help", center: CGPoint(x: 300, y: 18), size: 20)
                }
            }
            let pixels = try #require(image.cgImage)
            #expect(pixels.width == 5120 && pixels.height == 2880)
            let source = DisconnectBackdrop.image(pixels, CGRect(origin: .zero, size: region.size))
            return try await Task.detached(priority: .utility) {
                let frame = try #require(source.desktopEvidence())
                guard case .image(let scaled) = frame else {
                    Issue.record("Missing downsampled lock image")
                    return nil as UnlockTarget?
                }
                #expect(scaled.width == 2560 && scaled.height == 1440)
                #expect(frame.menuBarDetected() == menu)
                return LockEvidence.inspect(frame, username: sampleName.lowercased(), reported: true, visualPrompt: false,
                                            region: region, generation: 1, episode: 1)
            }.value
        }
        let found = try #require(try await inspect(menu: false))
        let (x, y) = CanvasPresentation(path: .standard, region: region).coordinates(found.point)
        #expect(abs(Int(x) - 2880) <= 8)
        #expect(abs(Int(y) - 2640) <= 8)
        #expect(try await inspect(menu: true) == nil)
    }
}
