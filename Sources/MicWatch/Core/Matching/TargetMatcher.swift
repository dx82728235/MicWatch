import Foundation

/// 目标匹配器：把字幕里的昵称对上配置里的目标。
///
/// 主键是昵称，但抖音昵称允许 emoji 和特殊符号，用户手打容易错，
/// 所以采用三级匹配 + 头像 hash 二次校验：
/// 1. 唯一精确匹配（归一化后完全相同）
/// 2. 唯一模糊匹配（一方包含另一方，且较短一方至少 2 个字符）
/// 3. 头像 hash 校验：昵称相同但头像不同 → 视为不同人，拒绝匹配
struct TargetMatcher {
    /// 匹配结果
    struct Match {
        let target: TargetConfig
        /// 匹配方式，用于日志
        let kind: Kind
        enum Kind { case exact, fuzzy }
    }

    /// 归一化昵称：去掉空白与全角空格，转小写。
    /// 保留 emoji 与符号——它们是昵称的一部分，能区分同名用户。
    static func normalize(_ nickname: String) -> String {
        SubtitleDeduplicator.normalizeKey(nickname)
    }

    struct Index {
        private let exact: [String: [TargetConfig]]
        private let normalized: [(String, TargetConfig)]

        init(_ targets: [TargetConfig]) {
            var exact: [String: [TargetConfig]] = [:]
            var normalized: [(String, TargetConfig)] = []
            for target in targets {
                let key = TargetMatcher.normalize(target.nickname)
                guard !key.isEmpty else { continue }
                exact[key, default: []].append(target)
                normalized.append((key, target))
            }
            self.exact = exact
            self.normalized = normalized
        }

        func match(_ nickname: String) -> Match? {
            let key = TargetMatcher.normalize(nickname)
            guard !key.isEmpty else { return nil }
            if let candidates = exact[key] {
                guard candidates.count == 1, let target = candidates.first else { return nil }
                return Match(target: target, kind: .exact)
            }
            var fuzzyMatch: TargetConfig?
            for (candidate, target) in normalized {
                if min(candidate.count, key.count) >= 2 &&
                    (candidate.contains(key) || key.contains(candidate)) {
                    guard fuzzyMatch == nil else { return nil }
                    fuzzyMatch = target
                }
            }
            return fuzzyMatch.map { Match(target: $0, kind: .fuzzy) }
        }
    }

    /// 头像二次校验。
    ///
    /// 规则：`configuredHash` 必须是**用户显式配置**的头像 hash，才会用于拒绝匹配。
    /// 从麦位自动学习到的 hash 不能用于拒绝——抖音对部分麦位会显示 `**` 占位符，
    /// 此时学到的是错误的头像，若用它拒绝匹配会导致目标永远无法被识别。
    /// 自动学到的 hash 只能用于「确认是同一人」，不能用于「否定」。
    static func verifyAvatar(configuredHash: String?, seatHash: String) -> Bool {
        guard let configured = configuredHash, !configured.isEmpty else {
            // 用户没配头像 → 不做拒绝
            return true
        }
        guard !seatHash.isEmpty else {
            // 麦位没取到头像 → 无法反证同名不同人，放行
            return true
        }
        return configured == seatHash
    }
}
