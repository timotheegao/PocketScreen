import CoreGraphics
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

    @Test func passwordLabelNeedsMatchingAccountAndProducesLocalPixels() {
        let field = LockEvidence.Line(text: "输入密码", confidence: 0.95,
                                     bounds: CGRect(x: 0.4, y: 0.25, width: 0.2, height: 0.1))
        let user = LockEvidence.Line(text: "Studio", confidence: 0.95,
                                    bounds: CGRect(x: 0.45, y: 0.36, width: 0.1, height: 0.04))
        let region = CGRect(x: 1920, y: 20, width: 1000, height: 800)
        func target(_ lines: [LockEvidence.Line], reported: Bool = true) -> UnlockTarget? {
            LockEvidence.target(lines, username: "studio", reported: reported, visualPrompt: true,
                                region: region, generation: 3, episode: 8)
        }
        #expect(target([field, user])?.point == CGPoint(x: 500, y: 560))
        #expect(target([field]) == nil)
        #expect(target([field, field, user]) == nil)
        #expect(target([field, user], reported: false) == nil)
    }
}
