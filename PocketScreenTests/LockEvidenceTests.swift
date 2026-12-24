import UIKit
import Testing
@testable import PocketScreen

struct LockEvidenceTests {
    @Test func consumesOneEpisodeAcrossTransportAndPromptChanges() {
        var evidence = LockEvidence()
        evidence.observe(report: true, prompt: true)
        #expect(evidence.signal.episode == 1 && evidence.sawReportedLock)
        evidence.observe(report: nil, prompt: false)
        #expect(evidence.signal.isLocked && evidence.sawReportedLock)
        evidence.observe(report: true, prompt: true)
        #expect(evidence.signal.episode == 1 && evidence.sawReportedLock)
        evidence.observe(report: false, prompt: false)
        #expect(evidence.signal.state == .checkingDesktop && evidence.sawReportedLock)
        evidence.confirmedDesktop()
        #expect(evidence.signal.state == .desktop && !evidence.sawReportedLock)
        evidence.observe(report: false, prompt: true)
        #expect(evidence.signal.state == .locked && !evidence.sawReportedLock)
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

    @Test func toleratesCaretMarksHintBadgeAndScaledMatchTolerance() {
        let user = line("Lin Xiaoyu", 0.5, 0.14)
        for text in ["|Enter Password", "| Enter Password", "lEnter Password", "IEnter Password",
                     "I Enter Password", "Enter Password ?", "Enter  Password", "|输入密码", "│輸入密碼"] {
            #expect(target([line(text, 0.5, 0.095), user], reported: false) != nil)
        }
        for rejected in ["Forgot Password?", "Confirm Password", "IlEnter Password", "in password"] {
            #expect(target([line(rejected, 0.5, 0.095), user], reported: false) == nil)
        }
        let field = line("Enter Password", 0.5, 0.095)
        for badge in ["?", "？", "②", "(?)", "•", "→"] {
            let icon = LockEvidence.Line(text: badge, confidence: 0.9,
                                         bounds: CGRect(x: 0.56, y: 0.088, width: 0.015, height: 0.015))
            #expect(target([field, user, icon], reported: false) != nil)
        }
        let farBadge = LockEvidence.Line(text: "?", confidence: 0.9,
                                         bounds: CGRect(x: 0.85, y: 0.088, width: 0.015, height: 0.015))
        let upperBadge = LockEvidence.Line(text: "?", confidence: 0.9,
                                           bounds: CGRect(x: 0.56, y: 0.50, width: 0.015, height: 0.015))
        let wordNext = LockEvidence.Line(text: "OK", confidence: 0.9,
                                         bounds: CGRect(x: 0.56, y: 0.088, width: 0.02, height: 0.015))
        let digitNext = LockEvidence.Line(text: "1", confidence: 0.9,
                                          bounds: CGRect(x: 0.56, y: 0.088, width: 0.01, height: 0.015))
        #expect(target([field, user, farBadge], reported: false) == nil)
        #expect(target([field, user, upperBadge], reported: false) == nil)
        #expect(target([field, user, wordNext], reported: false) == nil)
        #expect(target([field, user, digitNext], reported: false) == nil)

        let small = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let smallA = UnlockTarget(generation: 1, episode: 1, region: small, point: CGPoint(x: 500, y: 700))
        #expect(smallA.matches(.init(generation: 1, episode: 1, region: small, point: CGPoint(x: 508, y: 708))))
        #expect(!smallA.matches(.init(generation: 1, episode: 1, region: small, point: CGPoint(x: 509, y: 700))))

        let retina = CGRect(x: 0, y: 0, width: 5120, height: 2880)
        let retinaA = UnlockTarget(generation: 1, episode: 1, region: retina, point: CGPoint(x: 2560, y: 2600))
        #expect(retinaA.matches(.init(generation: 1, episode: 1, region: retina, point: CGPoint(x: 2584, y: 2614))))
        #expect(!retinaA.matches(.init(generation: 1, episode: 1, region: retina, point: CGPoint(x: 2586, y: 2600))))
        #expect(!retinaA.matches(.init(generation: 1, episode: 1, region: retina, point: CGPoint(x: 2560, y: 2615))))
    }

    @Test func mergePrefersFocusedReadsWithoutDroppingConflicts() {
        let userBounds = CGRect(x: 0.47, y: 0.125, width: 0.06, height: 0.018)
        let fieldBounds = CGRect(x: 0.46, y: 0.088, width: 0.08, height: 0.016)
        let full = [
            LockEvidence.Line(text: "Lin Xiac", confidence: 1.0, bounds: userBounds.offsetBy(dx: 0.002, dy: 0)),
            LockEvidence.Line(text: "Enter Password", confidence: 1.0, bounds: fieldBounds.offsetBy(dx: 0.002, dy: 0)),
        ]
        let focused = [
            LockEvidence.Line(text: "Lin Xiaoyu", confidence: 1.0, bounds: userBounds),
            LockEvidence.Line(text: "Enter Password", confidence: 1.0, bounds: fieldBounds),
        ]
        let merged = LockEvidence.merge(full: full, focused: focused)
        #expect(merged.count == 2)
        #expect(target(merged, reported: false) != nil)

        let url = line("https://example.org", 0.4, 0.85)
        #expect(target(LockEvidence.merge(full: full + [url], focused: focused), reported: false) == nil)
        let otherUser = LockEvidence.Line(text: "Visitor", confidence: 1.0,
                                          bounds: CGRect(x: 0.68, y: 0.125, width: 0.05, height: 0.018))
        #expect(target(LockEvidence.merge(full: full + [otherUser], focused: focused), reported: false) == nil)

        let signIn = LockEvidence.Line(text: "Sign In", confidence: 1.0,
                                       bounds: CGRect(x: 0.47, y: 0.22, width: 0.06, height: 0.02))
        let tinyDot = LockEvidence.Line(text: "•", confidence: 1.0,
                                        bounds: CGRect(x: 0.47, y: 0.225, width: 0.005, height: 0.01))
        let weakNoise = LockEvidence.Line(text: "noise", confidence: 0.3, bounds: signIn.bounds)
        #expect(target(LockEvidence.merge(full: full + [signIn], focused: focused + [tinyDot]), reported: false) == nil)
        #expect(target(LockEvidence.merge(full: full + [signIn], focused: focused + [weakNoise]), reported: false) == nil)
    }

    @Test @MainActor func visionOnRetinaLockWithLightPillCaretHintAndClock() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2560, height: 1440), format: format)
        let region = CGRect(x: 0, y: 0, width: 5120, height: 2880)
        func inspect(caret: Bool, url: Bool = false) async throws -> UnlockTarget? {
            let image = renderer.image { ctx in
                let cg = ctx.cgContext
                let colors = [UIColor(red: 0.95, green: 0.72, blue: 0.35, alpha: 1).cgColor,
                              UIColor(red: 0.15, green: 0.22, blue: 0.28, alpha: 1).cgColor,
                              UIColor(white: 0.04, alpha: 1).cgColor] as CFArray
                let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.55, 1])!
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: 1440), options: [])
                func drawCentered(_ text: NSString, y: CGFloat, font: UIFont, color: UIColor) {
                    let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                    let size = text.size(withAttributes: attrs)
                    text.draw(at: CGPoint(x: (2560 - size.width) / 2, y: y - size.height / 2), withAttributes: attrs)
                }
                drawCentered("Fri Dec 18", y: 180, font: .systemFont(ofSize: 32, weight: .semibold), color: UIColor(white: 1, alpha: 0.88))
                drawCentered("22:42", y: 300, font: .systemFont(ofSize: 130, weight: .bold), color: UIColor(white: 1, alpha: 0.85))
                if url {
                    drawCentered("https://example.org", y: 110, font: .systemFont(ofSize: 24), color: .white)
                }
                drawCentered("Lin Xiaoyu", y: 1260, font: .systemFont(ofSize: 13, weight: .semibold), color: .white)
                let pill = CGRect(x: 1280 - 76, y: 1303 - 12, width: 152, height: 24)
                UIColor(white: 0.68, alpha: 1).setFill()
                UIBezierPath(roundedRect: pill, cornerRadius: 12).fill()
                let pAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12),
                                                             .foregroundColor: UIColor(white: 1, alpha: 0.6)]
                let pStr: NSString = "Enter Password"
                let pSize = pStr.size(withAttributes: pAttrs)
                let textX = pill.minX + 12
                pStr.draw(at: CGPoint(x: textX, y: pill.midY - pSize.height / 2), withAttributes: pAttrs)
                if caret {
                    UIColor.white.setFill()
                    UIRectFill(CGRect(x: textX - 1, y: pill.midY - 7, width: 1.5, height: 14))
                }
                let qRect = CGRect(x: pill.maxX + 7, y: pill.midY - 9, width: 18, height: 18)
                UIColor(white: 1, alpha: 0.75).setStroke()
                let circle = UIBezierPath(ovalIn: qRect)
                circle.lineWidth = 1.5
                circle.stroke()
                let qAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 11, weight: .semibold),
                                                             .foregroundColor: UIColor(white: 1, alpha: 0.9)]
                let qSize = ("?" as NSString).size(withAttributes: qAttrs)
                ("?" as NSString).draw(at: CGPoint(x: qRect.midX - qSize.width / 2, y: qRect.midY - qSize.height / 2),
                                       withAttributes: qAttrs)
            }
            let pixels = try #require(image.cgImage)
            let source = DisconnectBackdrop.image(pixels, region)
            return try await Task.detached(priority: .utility) {
                let frame = try #require(source.desktopEvidence())
                return LockEvidence.inspect(frame, username: "linxiaoyu", reported: false, visualPrompt: true,
                                            region: region, generation: 1, episode: 1)
            }.value
        }
        let withoutCaret = try #require(try await inspect(caret: false))
        let withCaret = try #require(try await inspect(caret: true))
        #expect(withoutCaret.matches(withCaret))
        #expect((2408...2712).contains(withCaret.point.x))
        #expect((2582...2630).contains(withCaret.point.y))
        #expect(try await inspect(caret: true, url: true) == nil)
    }
}
