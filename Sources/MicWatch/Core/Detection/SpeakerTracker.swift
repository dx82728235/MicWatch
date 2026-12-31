import Foundation

/// 发言状态追踪器。
///
/// ## 为什么不再用「前缀收敛去重」
///
/// 旧实现靠 `新正文.hasPrefix(旧正文)` 判断「这是同一句的增长」，实测有两处致命错误：
///
/// 1. **拿到的永远是半截文本**。抖音 ASR 的 DOM 行是逐字追加的，
///    `addedNodes` 第一次触发时正文只有 6 个字（"淡紫色的回忆"），
///    而直播间显示的是完整的 25 字句。面板因此永远停在半截字。
///
/// 2. **修订版被误判成新发言**。ASR 在句末会做一次修订，把整句换成带标点的版本：
///    `"淡紫色的回忆太在心里你不会成为我的过去"` →
///    `"淡紫色的回忆带在心里，你不会成为我的过去。"`
///    修订版**不是**旧版的前缀（"太" 变成了 "带"），
///    于是被判成一句新话。实测 100 秒内产生了 31 条「独立发言」，实际只有 4 句。
///
/// ## 现在怎么做
///
/// 直接读容器里的完整行 —— 那就是直播间所见。
///
/// ### 判定「谁开始说话了」
///
/// 关键认识：**多个麦位可以同时说话**，容器里同时有多行在增长。
/// 早期实现只看「容器最后一行」，结果漏掉了同时说话的其他麦位
/// （实测目标在麦上且正在说话，但因为不是最后一个说话人而始终没触发通知）。
///
/// 正确判定是**行级**的：
/// - 某行的正文变长了 → 那个人正在说这句（延续，不算新发言）
/// - 某行的正文被替换成非前缀版本 → ASR 修订（不算新发言）
/// - **容器里出现了新的一行** → 有人开始说新的一句（算新发言）
///
/// 注入脚本用 `WeakMap` 将 DOM 节点映射为页面内稳定行 ID，正文与昵称变化不会改变行身份。
/// 页面导航会重建这张映射，原生收到 `ready` 时必须同步清空跟踪器。
final class SpeakerTracker {
    /// 一次发言事件
    struct SpeechEvent {
        let lineID: Int
        let nickname: String
        let body: String
        let timestamp: Date
    }

    /// 行 ID → 该行最后一次的正文
    private var bodyByLine: [Int: String] = [:]
    /// 行 ID → 该行的昵称
    private var nicknameByLine: [Int: String] = [:]
    /// 每个人最后一次发言的时间
    private var lastSpeechAt: [String: Date] = [:]
    /// 归一化 key → 原始昵称（用于界面展示）
    private var originalNicknames: [String: String] = [:]
    private var previousLines: [SubtitleLine]?
    private(set) var lastSnapshotChanged = true
    private(set) var lastActivitySpeakers: [String] = []

    /// 处理一次字幕快照，返回其中「新开始发言」的人。
    ///
    /// 判定规则（基于**稳定的行 ID**，不依赖内容或位置）：
    /// - 某个行 ID 首次出现 → 有人开始说新的一句 → 算新发言
    /// - 已存在的行 ID 正文变了 → 同一句在增长或被 ASR 修订 → 不算新发言
    ///
    /// 用行 ID 而非「容器最后一行」是关键：
    /// 多个麦位可以同时说话，只看最后一行会漏掉其他人
    /// （实测目标在麦上且正在说话，却因不是最后一个说话人而始终不触发通知）。
    func isDuplicate(_ snapshot: SubtitleSnapshot) -> Bool {
        previousLines == snapshot.lines
    }

    func process(_ snapshot: SubtitleSnapshot, at date: Date = Date()) -> [SpeechEvent] {
        if previousLines == snapshot.lines {
            lastSnapshotChanged = false
            lastActivitySpeakers = []
            return []
        }
        previousLines = snapshot.lines
        lastSnapshotChanged = true
        lastActivitySpeakers = []
        var activityKeys = Set<String>()
        var events: [SpeechEvent] = []
        var aliveLineIDs: Set<Int> = []

        for line in snapshot.lines {
            aliveLineIDs.insert(line.id)

            let previousBody = bodyByLine[line.id]
            let previousNickname = nicknameByLine[line.id]
            nicknameByLine[line.id] = line.nickname

            if previousBody == nil {
                // 新的一行 → 这个人开始说新的一句
                bodyByLine[line.id] = line.body
                recordSpeech(nickname: line.nickname, at: date)
                if activityKeys.insert(SubtitleDeduplicator.normalizeKey(line.nickname)).inserted {
                    lastActivitySpeakers.append(line.nickname)
                }
                events.append(SpeechEvent(lineID: line.id, nickname: line.nickname, body: line.body, timestamp: date))
            } else {
                // 已存在的行 → 同一句的增长或 ASR 修订，不是新发言
                bodyByLine[line.id] = line.body
                if previousBody != line.body || previousNickname != line.nickname {
                    recordSpeech(nickname: line.nickname, at: date)
                    if activityKeys.insert(SubtitleDeduplicator.normalizeKey(line.nickname)).inserted {
                        lastActivitySpeakers.append(line.nickname)
                    }
                }
            }
        }

        // 清理已经滚出容器的行
        for key in bodyByLine.keys where !aliveLineIDs.contains(key) {
            bodyByLine.removeValue(forKey: key)
            nicknameByLine.removeValue(forKey: key)
        }

        return events
    }

    /// 记录某人最近一次发言
    private func recordSpeech(nickname: String, at date: Date) {
        let key = SubtitleDeduplicator.normalizeKey(nickname)
        lastSpeechAt[key] = date
        originalNicknames[key] = nickname
    }

    /// 某人最后一次发言的时间
    func lastSpeechAt(for nickname: String) -> Date? {
        lastSpeechAt[SubtitleDeduplicator.normalizeKey(nickname)]
    }

    /// 最近正在说话的人（按最近发言时间倒序）。
    ///
    /// 多个麦位可以同时说话，因此这里返回的是一个列表而不是单个人。
    /// `within` 之内有发言就算「正在说话」。
    func recentSpeakers(at date: Date = Date(), within: TimeInterval = 3.0) -> [String] {
        lastSpeechAt
            .filter { date.timeIntervalSince($0.value) < within }
            .sorted { $0.value > $1.value }
            .compactMap { key, _ in
                // key 是归一化后的昵称，需要还原成显示用的原始昵称
                originalNicknames[key]
            }
    }

    /// 某人当前是否正在说话（最近有发言且未超过 3 秒）
    func isSpeaking(_ nickname: String, at date: Date = Date()) -> Bool {
        guard let last = lastSpeechAt(for: nickname) else { return false }
        return date.timeIntervalSince(last) < 3.0
    }

    /// 重置（切换房间时）
    func reset() {
        bodyByLine.removeAll()
        nicknameByLine.removeAll()
        lastSpeechAt.removeAll()
        originalNicknames.removeAll()
        previousLines = nil
        lastSnapshotChanged = true
        lastActivitySpeakers = []
    }
}

/// 昵称归一化工具。
///
/// 去空白、全角空格、零宽字符，转小写。
/// 注意：只影响比较用的 key，展示与匹配仍用原始昵称。
enum SubtitleDeduplicator {
    static func normalizeKey(_ nickname: String) -> String {
        String(String.UnicodeScalarView(nickname.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar) &&
                scalar.value != 0x200B && scalar.value != 0xFEFF
        })).lowercased()
    }
}
