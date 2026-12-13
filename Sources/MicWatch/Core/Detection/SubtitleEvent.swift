import Foundation

/// 一条字幕行。
///
/// 与旧的「增量事件」不同，这里代表的是**直播间当前显示的完整字幕行**。
/// 抖音 ASR 的行为实测为：
/// - 同一句在 DOM 里逐字追加（"的人来如梦" → "的人来如梦。"）
/// - 句末 ASR 会做一次**修订**，整句替换成带标点的最终版，且修订版**不是**旧版前缀
/// - 容器里同时保留多行，最后一行是正在增长的
///
/// 因此「谁在说话」的判定不能靠文本前缀，只能靠**这一行是不是当前正在变化的那一行**。
struct SubtitleLine: Equatable {
    /// 行的稳定身份。
    ///
    /// 由注入脚本用 WeakMap 给 DOM 节点分配，**不随内容变化**。
    /// 这是判定「同一句话在增长」的唯一可靠依据：
    /// - 内容会变（逐字追加）
    /// - 内容会被整个替换（ASR 修订）
    /// - 位置会变（容器滚动）
    /// 只有 DOM 节点本身的身份是稳定的。
    let id: Int
    /// 说话人昵称
    let nickname: String
    /// 字幕正文（完整句，可能仍在增长）
    let body: String
    /// 是否是容器中的最后一行 = 正在增长的当前句
    let isLatest: Bool

    init(id: Int, nickname: String, body: String, isLatest: Bool) {
        self.id = id
        self.nickname = nickname
        self.body = body
        self.isLatest = isLatest
    }

    /// 用于比较两行是否为同一句（昵称 + 正文完全一致）
    var identity: String {
        SubtitleDeduplicator.normalizeKey(nickname) + "\u{0000}" + body
    }
}

/// 字幕行的集合快照。
struct SubtitleSnapshot: Equatable {
    /// 当前显示的所有字幕行，按容器中的顺序
    let lines: [SubtitleLine]
    /// 本次快照相对于上次是否有新增行
    let isNewSet: Bool

    init(lines: [SubtitleLine], isNewSet: Bool) {
        self.lines = lines
        self.isNewSet = isNewSet
    }

    /// 正在说话的人（容器最后一行，且该行确实有内容）
    var currentSpeaker: SubtitleLine? {
        lines.last(where: { $0.isLatest && !$0.body.isEmpty })
    }
}

/// 字幕解析器：从「昵称：内容」形式的文本中切出昵称与正文。
///
/// 解析规则（JS 侧与 Swift 侧保持一致，两边都要过滤）：
/// 1. 文本形如 `昵称：内容`，昵称 ≤ 24 字且不含冒号
/// 2. 昵称不含句读符号与编程符号
/// 3. 昵称不是纯数字
enum SubtitleParser {
    /// 昵称允许包含 emoji、特殊符号、空格，但不允许包含冒号（冒号是分隔符）。
    /// 正文允许包含除换行外的任意字符。
    private static let pattern = #"^([^:：\n]{1,32})[:：]\s*(\S.*)$"#

    /// 昵称中不允许出现的字符。
    ///
    /// 抖音 ASR 引擎会把内部数据泄漏到字幕容器的 DOM 里，实测出现过
    /// `$RC("B:2","S:2")` 和 `self.__pace_f.push([1,"14:T1648,"])` 这类文本。
    /// 它们同样符合「昵称：内容」形态，若不拦截会被误当成字幕。
    /// 真实抖音昵称不含编程语言的符号，用这一条即可干净区分。
    private static let forbiddenInNickname = CharacterSet(charactersIn: "\"$()[]{}<>=\\|;`~,，。！？、")

    /// 解析一条字幕文本。失败返回 nil。
    static func parse(_ text: String) -> (nickname: String, body: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 300 else { return nil }
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }

        let ns = trimmed as NSString
        guard let match = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges == 3 else { return nil }

        var nickname = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        var body = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)

        guard !nickname.isEmpty, !body.isEmpty else { return nil }

        // 昵称里出现编程符号 → 是 ASR 引擎泄漏的内部数据，不是字幕
        if nickname.rangeOfCharacter(from: SubtitleParser.forbiddenInNickname) != nil { return nil }
        // 昵称里出现句读符号 → 这是句子内容而不是「昵称：内容」格式
        if nickname.contains(where: { "。！？，、.!?".contains($0) }) { return nil }
        // 纯数字开头且较短，很可能是时间戳或数字内容
        if nickname.allSatisfy(\.isNumber) { return nil }
        // 昵称过长（>24）几乎一定是句子被误切
        if nickname.count > 24 { return nil }

        nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return (nickname, body)
    }

    /// 提取昵称首字作为头像占位。emoji 会被取到（Swift 的 Character 视图对 emoji 是单字符）。
    static func initial(for nickname: String) -> String {
        guard let first = nickname.first else { return "?" }
        return String(first).uppercased()
    }
}
