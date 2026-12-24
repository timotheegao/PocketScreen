import SwiftUI
import Testing
@testable import PocketScreen

struct FloatingKeyboardTests {
    @Test func landscapeKeyboardLeavesRoomForCenteredSearch() {
        let window = CGSize(width: 875, height: 402)
        let field = CGPoint(x: 438, y: 201)
        let layout = FloatingKeyboardLayout(window: window,
            safeArea: EdgeInsets(top: 0, leading: 47, bottom: 21, trailing: 47), field: field)
        let anchor = layout.avoiding(field, from: CGPoint(x: 0.5, y: 1))
        #expect(abs(layout.center(anchor).y - field.y) >= layout.size.height / 2 + 21)
        #expect(layout.row >= 32)
    }

    @Test func automaticPlacementClearsTheFieldAndKeepsUnobstructedPositions() {
        for size in [CGSize(width: 1210, height: 834), CGSize(width: 402, height: 875),
                     CGSize(width: 875, height: 402)] {
            let layout = FloatingKeyboardLayout(window: size, safeArea: .init())
            let top = CGPoint(x: 0.42, y: 0)
            let bottom = CGPoint(x: 0.42, y: 1)
            let search = CGPoint(x: size.width / 2, y: size.height * 0.25)
            let chat = CGPoint(x: size.width / 2, y: size.height * 0.87)
            #expect(layout.avoiding(search, from: top) == bottom)
            #expect(layout.avoiding(chat, from: bottom) == top)
            #expect(layout.avoiding(search, from: bottom) == bottom)
            #expect(layout.avoiding(nil, from: top) == top)
            if size.width > 1000 {
                #expect(layout.avoiding(CGPoint(x: 25, y: chat.y), from: bottom) == bottom)
            }
        }
    }

    @Test func keyboardStaysInsideSafeBoundsAcrossRotationAndSplitViews() {
        let windows = [
            CGSize(width: 1210, height: 834), CGSize(width: 834, height: 1210),
            CGSize(width: 875, height: 402), CGSize(width: 402, height: 875),
            CGSize(width: 320, height: 528)
        ]
        let safe = EdgeInsets(top: 22, leading: 18, bottom: 24, trailing: 7)
        var anchor = CGPoint(x: 0.5, y: 1)
        for window in windows {
            let layout = FloatingKeyboardLayout(window: window, safeArea: safe)
            for delta in [CGSize.zero, CGSize(width: -2000, height: -2000), CGSize(width: 2000, height: 2000)] {
                anchor = layout.moved(anchor, by: delta)
                let center = layout.center(anchor)
                let frame = CGRect(x: center.x - layout.size.width / 2, y: center.y - layout.size.height / 2,
                                   width: layout.size.width, height: layout.size.height)
                #expect(layout.bounds.insetBy(dx: -0.01, dy: -0.01).contains(frame))
                #expect(layout.row > 32)
                #expect(layout.size.height < window.height * 0.55)
            }
        }
    }

    @Test func draggingUsesGlobalDisplacementAndKeepsDockedEdgeAcrossWindowSizes() {
        let large = FloatingKeyboardLayout(window: CGSize(width: 1210, height: 834), safeArea: .init())
        let start = CGPoint(x: 0.5, y: 1)
        let next = large.moved(start, by: CGSize(width: 100, height: -124))
        #expect(abs(large.center(next).x - large.center(start).x - 100) < 0.001)
        #expect(abs(large.center(next).y - large.center(start).y + 124) < 0.001)
        let narrow = FloatingKeyboardLayout(window: CGSize(width: 393, height: 860), safeArea: .init())
        let moved = narrow.moved(next, by: CGSize(width: -200, height: -2000))
        #expect(moved.x == next.x)
        #expect(moved.y == 0)
    }

    @Test func pinyinRanksWholeWordsAndKeepsUnselectedSyllables() async throws {
        let index = await PinyinIndex.shared.value
        var composer = PinyinComposer()
        for key in "nihaozhongwen" { composer.append(key) }
        let choices = index.candidates(for: composer.draft)
        #expect(choices.first?.text == "你好中文")
        #expect(index.candidates(for: "nihaoma").first?.text == "你好吗")
        let greeting = try #require(choices.first { $0.text == "你好" })
        #expect(composer.select(greeting) == "你好")
        #expect(composer.draft == "zhongwen")
        #expect(composer.select(greeting) == nil)
        let language = try #require(index.candidates(for: composer.draft).first)
        #expect(composer.select(language) == "中文")
        #expect(composer.draft.isEmpty)
    }

    @Test func pinyinDistinguishesUmlautAndSupportsSimplifiedCharactersOutsideShortcuts() async {
        let index = await PinyinIndex.shared.value
        #expect(index.candidates(for: "nv").first?.text == "女")
        #expect(index.candidates(for: "lv").contains { $0.text == "吕" })
        #expect(index.candidates(for: "guo").contains { $0.text == "锅" })
        #expect(index.candidates(for: "zhongguo").first?.text == "中国")
        #expect(index.candidates(for: "ceshi").first?.text == "测试")
        #expect(index.candidates(for: "yinyue").first?.text == "音乐")
        #expect(index.candidates(for: "").isEmpty)
    }

    @Test func draftCanBeCorrectedAndSentLiterally() {
        var composer = PinyinComposer()
        composer.delete()
        for key in "pinyinx" { composer.append(key) }
        composer.delete()
        #expect(composer.takeLiteral() == "pinyin")
        #expect(composer.draft.isEmpty)
        for key in "123！中A" { composer.append(key) }
        #expect(composer.draft.isEmpty)
        for _ in 0..<120 { composer.append("a") }
        #expect(composer.draft.count == 48)
    }
}
