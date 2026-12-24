import Foundation

/// Composition stays on the device. Only an explicit selection becomes remote input.
struct PinyinComposer {
    struct Candidate: Equatable {
        let text: String
        let spelling: String
    }

    private(set) var draft = ""

    mutating func append(_ letter: Character) {
        guard draft.count < 48, letter.isASCII, letter.isLowercase else { return }
        draft.append(letter)
    }

    mutating func delete() {
        if !draft.isEmpty { draft.removeLast() }
    }

    mutating func select(_ candidate: Candidate) -> String? {
        guard !candidate.spelling.isEmpty, draft.hasPrefix(candidate.spelling) else { return nil }
        draft.removeFirst(candidate.spelling.count)
        return candidate.text
    }

    mutating func takeLiteral() -> String {
        defer { draft.removeAll() }
        return draft
    }
}

/// A small, read-only offline index. No learned words, clipboard access or network calls.
struct PinyinIndex: Sendable {
    // Building the index invokes ICU thousands of times. Never block the main thread on it.
    static let shared = Task.detached(priority: .utility) { PinyinIndex() }

    private var entries: [String: [String]] = [:]

    private init() {
        // Give common words and characters priority over the encoding's default order.
        let phrases = """
        你好 你们好 早上好 早安 晚安 谢谢 谢谢你 不客气 不用谢 对不起 没关系 再见 拜拜 没事
        我们 你们 他们 她们 大家 大家好 朋友 好的 可以 没问题 没有 不能 不是 不知道 知道 觉得
        收到 明白 明天 今天 昨天 现在 马上 一会 等一下 好了 什么 为什么 怎么 这样 这个 那个
        已经 还是 但是 如果 因为 所以 一起 时间 上午 中午 下午 晚上 明白了 在吗 这里 那里
        怎么样 下午好 早晨 好久不见 吃饭 回家 喜欢 需要 帮忙 一下 等等 准备 上班 下班
        学习 任务 完成 看看 沟通 联系 练习 常用 注意 确定 取消 稍等 麻烦 辛苦
        世界 你好世界 中国 中国人 中文 简体中文 英文 拼音 中文输入 输入 输入法 汉字 测试 中文测试
        苹果 手机 电脑 平板 键盘 鼠标 触摸 触控 屏幕 桌面 连接 远程 远程桌面 网络 设置 窗口
        系统 调试 开发 代码 编程 软件 应用 程序 打开 关闭 使用 搜索 浏览器 登录 文件 文件夹
        保存 下载 上传 图片 视频 照片 消息 微信 邮件 复制 粘贴 发送 办公 工作 会议 记录
        北京 上海 深圳 广州 西安 重庆 成都 香港 台湾 杭州 南京 生活 快乐 我爱你
        """.split(whereSeparator: \.isWhitespace)
        for phrase in phrases { add(String(phrase)) }
        let common = """
        的了是我你在有这不他和就也都要上对好可以吗没去来中说给个会到时为小下能把大看还那
        她它们人多少过天家想做很见事文请进生开从里工作用再么子让现自已明如知得谢点
        同分发回下该新起后长成方经最定前所美法当加与样学重实手主行间高国无只本年果问
        更种次先车电脑机到水理比正等教打叫什电东西应两真写动边听爱姐师友名让界面快
        输入试测键盘云远程桌屏网搜连应用户系统文件找门关场切换雨月心男女人绿旅游
        吧呢啦啊哪着给早安准真直至于近友家因传达先后才米走是此自总很期讲品作表走
        """
        for character in common where !character.isWhitespace { add(String(character)) }
        for (spelling, word) in [("yinyue", "音乐"), ("chongqing", "重庆"), ("hang", "行"),
                                 ("zhang", "长"), ("le", "了"), ("de", "地"), ("hai", "还")] {
            insert(word, for: spelling)
        }

        // The two-byte GB 2312 Han rows put common simplified characters first.
        let raw = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let encoding = String.Encoding(rawValue: raw)
        for row: UInt8 in 0xb0...0xf7 {
            for cell: UInt8 in 0xa1...0xfe {
                if row == 0xd7 && cell > 0xf9 { continue }
                if let character = String(bytes: [row, cell], encoding: encoding) { add(character) }
            }
        }
    }

    private mutating func add(_ word: String) {
        guard let latin = word.applyingTransform(.mandarinToLatin, reverse: false) else { return }
        // Keep ü distinct from u. Chinese keyboards spell 女 as nv, not nu.
        let spelling = String(latin.filter { !$0.isWhitespace }.map { "üǖǘǚǜ".contains($0) ? "v" : $0 })
            .folding(options: .diacriticInsensitive, locale: nil)
        insert(word, for: spelling)
    }

    private mutating func insert(_ word: String, for spelling: String) {
        if entries[spelling]?.contains(word) != true { entries[spelling, default: []].append(word) }
    }

    func candidates(for draft: String) -> [PinyinComposer.Candidate] {
        guard !draft.isEmpty else { return [] }
        // Offer complete words, then shorter matching prefixes. Choosing a prefix leaves
        // the remaining syllables in the candidate strip for the next selection.
        var choices: [PinyinComposer.Candidate] = []
        if entries[draft] == nil, let phrase = composedPhrase(draft) {
            choices.append(.init(text: phrase, spelling: draft))
        }
        var prefix = draft
        while !prefix.isEmpty {
            if let words = entries[prefix] {
                choices += words.map { .init(text: $0, spelling: prefix) }
            }
            prefix.removeLast()
        }
        return choices
    }

    /// Prefer a complete segmentation with the fewest words. A longer prefix of equal
    /// cost wins, but it must not strand an unrecognizable tail (e.g. xin + gan).
    private func composedPhrase(_ draft: String) -> String? {
        var best: [String.Index: (count: Int, text: String)] = [draft.endIndex: (0, "")]
        var validEnds = [draft.endIndex]
        for start in draft.indices.reversed() {
            for end in validEnds {
                guard let word = entries[String(draft[start..<end])]?.first, let suffix = best[end] else { continue }
                let count = 1 + suffix.count
                if let existing = best[start], existing.count <= count { continue }
                best[start] = (count, word + suffix.text)
            }
            if best[start] != nil { validEnds.append(start) }
        }
        return best[draft.startIndex]?.text
    }
}
