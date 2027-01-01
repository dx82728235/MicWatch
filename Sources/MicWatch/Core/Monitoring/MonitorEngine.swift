import Foundation

/// 单个目标的运行时状态。
enum TargetState: Equatable {
    /// 不在麦上
    case offMic
    /// 在麦上，但还没确认出声
    case onMicSilent
    /// 正在说话
    case speaking
    /// 冷却中（刚通知过，等待其持续不出声满冷却时长）
    case coolingDown(remaining: TimeInterval)
    /// 字幕不可用，只能确认在麦上
    case onMicUnverified

    var isSpeaking: Bool { if case .speaking = self { return true }; return false }
    var isCoolingDown: Bool { if case .coolingDown = self { return true }; return false }
}

/// 监测引擎的状态机：接收字幕与麦位事件，产出「该通知谁」。
///
/// 冷却规则（用户已确认）：
/// - 某人首次开始出声 → 通知一次
/// - 通知后进入冷却，冷却期 = 该人**持续不出声满 N 秒**
/// - 冷却期内他再说 → 不重复通知
/// - 满 N 秒无输出 → 冷却解除，下次他再说话重新通知
/// - 他下麦 → 立即清零，下次上麦说话必通知
final class MonitorEngine {
    private let speakingWindow: TimeInterval = 3
    /// 同一人再次触发自动取消静音前，必须连续多久没有字幕活动。
    private let autoUnmuteSilenceInterval: TimeInterval = 120
    /// 冷却时长（秒）
    var cooldownSeconds: TimeInterval = 120
    /// 是否允许降级模式
    var allowDegradedMode: Bool = true

    /// 连续多久没有任何字幕就判定字幕不可用
    private let subtitleSilenceThreshold: TimeInterval = 180

    /// 配置中的目标列表
    private(set) var targets: [TargetConfig] = []
    private var targetIndex = TargetMatcher.Index([])
    /// 目标昵称 → 状态
    private(set) var states: [String: TargetState] = [:]
    /// 目标昵称 → 最后一次出声时间（用于冷却）
    private var lastSpeechAt: [String: Date] = [:]
    /// 最近一次实际观察到的发言活动，独立于通知冷却。
    private var lastLiveActivityAt: [String: Date] = [:]
    /// 归一化昵称 → 麦位头像 hash（来自最近一次麦位快照）
    private var seatAvatarHash: [String: String] = [:]
    /// 目标昵称 → 已记住的头像 hash
    private var learnedAvatarHash: [String: String] = [:]
    /// 当前在麦上的昵称（归一化）
    private(set) var onMicNicknames: Set<String> = []
    /// 当前被认为在麦上的**目标**昵称。
    /// 与 onMicNicknames 分开维护：麦位快照可能还没渲染出来，
    /// 但目标已经开口了（启动瞬间很常见），此时必须认为他在麦上。
    private var onMicTargets: Set<String> = []
    /// 目标昵称 → 最后一次有证据表明他在麦上的时间
    private var lastSeenOnMicAt: [String: Date] = [:]
    /// 已经为降级「已上麦」通知过的目标。
    /// 降级期间的上麦沿必须单独记：字幕路径也会把目标标记为在麦，
    /// 若复用 onMicTargets 会导致麦位快照到达时误判为「他一直在麦上」而漏发通知。
    private var degradedNotifiedTargets: Set<String> = []
    /// 判定「已下麦」的宽限期。
    /// 麦位快照相对说话有延迟，若不给宽限，迟到的快照会立刻清掉冷却 → 通知风暴。
    private let offMicGracePeriod: TimeInterval = 10

    /// 字幕可用性
    private var lastSubtitleAt: Date?
    /// 降级模式是否生效
    private(set) var isDegraded = false

    /// 事件输出
    enum Output {
        /// 关注的人首次开口，或静默满两分钟后再次开口。
        case targetStartedSpeaking
        /// 某人开始说话，应发通知
        case notify(targetNickname: String)
        /// 某人上麦了（仅降级模式下产出）
        case onMicOnly(targetNickname: String)
        /// 目标状态发生变化
        case stateChanged(targetNickname: String, state: TargetState)
        /// 字幕可用性变化
        case subtitleAvailabilityChanged(available: Bool)
        /// 需要把新学到的头像 hash 写回配置
        case avatarLearned(targetNickname: String, avatarHash: String)
    }

    // MARK: - 生命周期

    /// 重置为新的房间监听
    func reset(targets newTargets: [TargetConfig]) {
        targets = newTargets
        targetIndex = TargetMatcher.Index(newTargets)
        states.removeAll()
        lastSpeechAt.removeAll()
        lastLiveActivityAt.removeAll()
        seatAvatarHash.removeAll()
        onMicNicknames.removeAll()
        onMicTargets.removeAll()
        lastSeenOnMicAt.removeAll()
        degradedNotifiedTargets.removeAll()
        lastSubtitleAt = nil
        isDegraded = false
        learnedAvatarHash.removeAll()
        for target in newTargets {
            states[target.nickname] = .offMic
            if let hash = target.avatarHash, !hash.isEmpty {
                learnedAvatarHash[target.nickname] = hash
            }
        }
    }

    /// 只更新目标列表（不重置运行时状态），用于增删目标
    func updateTargets(_ newTargets: [TargetConfig]) {
        let removed = Set(targets.map(\.nickname)).subtracting(Set(newTargets.map(\.nickname)))
        for nickname in removed {
            states.removeValue(forKey: nickname)
            lastSpeechAt.removeValue(forKey: nickname)
            lastLiveActivityAt.removeValue(forKey: nickname)
            learnedAvatarHash.removeValue(forKey: nickname)
            lastSeenOnMicAt.removeValue(forKey: nickname)
            onMicTargets.remove(nickname)
            degradedNotifiedTargets.remove(nickname)
        }
        targets = newTargets
        targetIndex = TargetMatcher.Index(newTargets)
        for target in newTargets where states[target.nickname] == nil {
            states[target.nickname] = .offMic
            if let hash = target.avatarHash, !hash.isEmpty {
                learnedAvatarHash[target.nickname] = hash
            }
        }
    }

    // MARK: - 事件处理

    /// 任何新的字幕快照都是字幕管道活跃的证据，即使它只是现有行的 ASR 修订。
    @discardableResult
    func observeSubtitleSnapshot(at date: Date = Date()) -> [Output] {
        lastSubtitleAt = date
        guard isDegraded else { return [] }

        isDegraded = false
        var outputs: [Output] = [.subtitleAvailabilityChanged(available: true)]
        for target in targets where states[target.nickname] == .onMicUnverified {
            let state: TargetState
            if onMicTargets.contains(target.nickname),
               let lastSpeech = lastSpeechAt[target.nickname],
               max(0, date.timeIntervalSince(lastSpeech)) < cooldownSeconds {
                state = .coolingDown(remaining: cooldownSeconds - max(0, date.timeIntervalSince(lastSpeech)))
            } else {
                state = onMicTargets.contains(target.nickname) ? .onMicSilent : .offMic
            }
            states[target.nickname] = state
            outputs.append(.stateChanged(targetNickname: target.nickname, state: state))
        }
        return outputs
    }

    /// 更新已通知目标的说话活动时间，不产生新的通知。
    @discardableResult
    func observeSpeechActivity(nickname: String, at date: Date = Date()) -> [Output] {
        var outputs = observeSubtitleSnapshot(at: date)
        guard let target = resolveTarget(matching: nickname) else { return outputs }
        let key = target.nickname
        lastLiveActivityAt[key] = date
        let wasOnMic = onMicTargets.contains(key)
        let hadUnexpiredCooldown = lastSpeechAt[key].map {
            max(0, date.timeIntervalSince($0)) < cooldownSeconds
        } ?? false

        lastSpeechAt[key] = date
        onMicTargets.insert(key)
        lastSeenOnMicAt[key] = date
        let newState: TargetState
        if isDegraded {
            newState = .onMicUnverified
        } else if wasOnMic && hadUnexpiredCooldown {
            newState = states[key]?.isCoolingDown == true
                ? .coolingDown(remaining: cooldownSeconds)
                : .speaking
        } else if states[key]?.isSpeaking == true || !hadUnexpiredCooldown {
            newState = .speaking
        } else {
            newState = .coolingDown(remaining: cooldownSeconds)
        }
        guard states[key] != newState else { return outputs }
        states[key] = newState
        outputs.append(.stateChanged(targetNickname: key, state: newState))
        return outputs
    }

    /// 收到一条字幕事件。返回需要执行的动作。
    @discardableResult
    func handleSubtitle(nickname: String, isLive: Bool = true, at date: Date = Date()) -> [Output] {
        var outputs: [Output] = []

        // 降级判定必须基于**收到这条字幕之前**的状态。
        // 字幕一旦到达就说明字幕可用，所以先记下旧状态，再恢复。
        let wasDegraded = isDegraded

        // 字幕可用性恢复
        outputs.append(contentsOf: observeSubtitleSnapshot(at: date))
        // 匹配目标（含头像二次校验）
        guard let target = resolveTarget(matching: nickname) else { return outputs }
        let key = target.nickname

        if isLive {
            let lastActivity = lastLiveActivityAt.updateValue(date, forKey: key)
            if lastActivity.map({ date.timeIntervalSince($0) >= autoUnmuteSilenceInterval }) ?? true {
                outputs.append(.targetStartedSpeaking)
            }
        }

        // 他开口了 → 这是他还在麦上的直接证据。
        // 不能只靠麦位快照判断在麦：启动瞬间可能人先开口、快照后到。
        onMicTargets.insert(key)
        lastSeenOnMicAt[key] = date

        // 降级期间收到字幕 → 说明字幕恢复了，这条字幕本身就是有效发言。
        // 降级通知只在「确认在麦且无法判断出声」时发；
        // 此时字幕已恢复可用，走正常的「开始说话」通知。
        if wasDegraded {
            let newState: TargetState = .speaking
            if states[key] != newState {
                states[key] = newState
                outputs.append(.stateChanged(targetNickname: key, state: newState))
            }
            lastSpeechAt[key] = date
            outputs.append(.notify(targetNickname: key))
            return outputs
        }
        // 冷却判定
        if let last = lastSpeechAt[key], date.timeIntervalSince(last) < cooldownSeconds {
            // 冷却期内他又在说话 → 冷却窗口必须后延。
            // 否则「每 100 秒说一句、冷却 120 秒」会在第三次误触发通知。
            // 这正是「持续不出声满 N 秒」的定义：只要他还在说，冷却就不算开始消耗。
            lastSpeechAt[key] = date
            let remaining = cooldownSeconds
            let newState = TargetState.coolingDown(remaining: remaining)
            if states[key] != newState {
                states[key] = newState
                outputs.append(.stateChanged(targetNickname: key, state: newState))
            }
            return outputs
        }

        // 冷却已过（或从未通知过）→ 通知
        lastSpeechAt[key] = date
        if states[key] != .speaking {
            states[key] = .speaking
            outputs.append(.stateChanged(targetNickname: key, state: .speaking))
        }
        outputs.append(.notify(targetNickname: key))
        return outputs
    }

    /// 收到麦位快照。返回需要执行的动作。
    /// - Parameter at: 判定时间，测试可注入固定值
    @discardableResult
    func handleSeats(nicknames: [String], avatarHashes hashes: [String: String] = [:], at date: Date = Date()) -> [Output] {
        var outputs: [Output] = []

        let current = Set(nicknames.map { SubtitleDeduplicator.normalizeKey($0) })

        // 更新麦位头像 hash，并学习目标的头像
        for (nick, hash) in hashes where !hash.isEmpty {
            let normalized = SubtitleDeduplicator.normalizeKey(nick)
            seatAvatarHash[normalized] = hash
            // 抖音对部分麦位显示 `**` 占位符，这种昵称无法定位到目标，更不能学头像
            guard !nick.contains("*") else { continue }
            guard let target = resolveTarget(matching: nick) else { continue }
            let key = target.nickname
            if learnedAvatarHash[key] == nil {
                learnedAvatarHash[key] = hash
                outputs.append(.avatarLearned(targetNickname: key, avatarHash: hash))
            }
        }

        // 逐个目标判断在麦状态。
        // 不能只靠快照差分：目标可能先开口、麦位快照后到（或反之）。
        for target in targets {
            let key = target.nickname
            let normalized = SubtitleDeduplicator.normalizeKey(key)
            let isOnSeat = current.contains(normalized)

            if isOnSeat {
                onMicTargets.insert(key)
                lastSeenOnMicAt[key] = date

                // 新麦位快照不能把仍活跃或正在冷却的目标重置成静音。
                let newState = stateForTargetOnMic(key, at: date)
                if states[key] != newState {
                    states[key] = newState
                    outputs.append(.stateChanged(targetNickname: key, state: newState))
                }
                // 降级通知只在**首次上麦**时发一次。
                // 麦位快照是高频的，若每次都发会造成通知轰炸。
                if isDegraded && allowDegradedMode && !degradedNotifiedTargets.contains(key) {
                    degradedNotifiedTargets.insert(key)
                    outputs.append(.onMicOnly(targetNickname: key))
                }
                continue
            }

            // 不在快照里。宽限期过后才判定为下麦，避免快照延迟导致误清冷却。
            guard let lastSeen = lastSeenOnMicAt[key] else { continue }
            guard date.timeIntervalSince(lastSeen) >= offMicGracePeriod else { continue }

            onMicTargets.remove(key)
            lastSeenOnMicAt.removeValue(forKey: key)
            // 下麦只清除通知冷却，自动取消静音仍从此人最后一次字幕活动计时。
            lastSpeechAt.removeValue(forKey: key)
            degradedNotifiedTargets.remove(key)
            if states[key] != .offMic {
                states[key] = .offMic
                outputs.append(.stateChanged(targetNickname: key, state: .offMic))
            }
        }

        onMicNicknames = current
        return outputs
    }

    /// 定期调用，推进冷却倒计时并检测字幕可用性。
    @discardableResult
    func tick(at date: Date = Date()) -> [Output] {
        var outputs: [Output] = []

        // 冷却推进
        for (key, last) in Array(lastSpeechAt) {
            let elapsed = max(0, date.timeIntervalSince(last))
            if elapsed >= cooldownSeconds {
                lastSpeechAt.removeValue(forKey: key)
                if states[key]?.isCoolingDown == true || states[key]?.isSpeaking == true {
                    let newState: TargetState = isDegraded
                        ? .onMicUnverified
                        : (onMicTargets.contains(key) ? .onMicSilent : .offMic)
                    if states[key] != newState {
                        states[key] = newState
                        outputs.append(.stateChanged(targetNickname: key, state: newState))
                    }
                }
            } else {
                let currentState = states[key]
                let nextState: TargetState?
                if currentState?.isSpeaking == true && elapsed >= speakingWindow {
                    nextState = .coolingDown(remaining: cooldownSeconds - elapsed)
                } else if currentState?.isCoolingDown == true {
                    nextState = .coolingDown(remaining: cooldownSeconds - elapsed)
                } else {
                    nextState = nil
                }
                if let nextState, currentState != nextState {
                    states[key] = nextState
                    outputs.append(.stateChanged(targetNickname: key, state: nextState))
                }
            }
        }

        // 字幕可用性检测
        if allowDegradedMode && !isDegraded, let last = lastSubtitleAt {
            if date.timeIntervalSince(last) > subtitleSilenceThreshold {
                isDegraded = true
                outputs.append(.subtitleAvailabilityChanged(available: false))
                // 降级时，把在麦上的目标状态改为「未确认」
                for (key, state) in states where state == .onMicSilent || state == .speaking {
                    states[key] = .onMicUnverified
                    outputs.append(.stateChanged(targetNickname: key, state: .onMicUnverified))
                }
            }
        }

        return outputs
    }

    // MARK: - 查询

    /// 目标当前状态
    func state(for targetNickname: String) -> TargetState {
        states[targetNickname] ?? .offMic
    }

    /// 冷却剩余秒数
    func cooldownRemaining(for targetNickname: String, at date: Date = Date()) -> TimeInterval {
        guard let last = lastSpeechAt[targetNickname] else { return 0 }
        let remaining = cooldownSeconds - max(0, date.timeIntervalSince(last))
        return remaining > 0 ? remaining : 0
    }

    // MARK: - 内部

    private func stateForTargetOnMic(_ key: String, at date: Date) -> TargetState {
        guard !isDegraded else { return .onMicUnverified }
        guard let last = lastSpeechAt[key] else { return .onMicSilent }
        let elapsed = max(0, date.timeIntervalSince(last))
        if states[key]?.isCoolingDown == true && elapsed < cooldownSeconds {
            return .coolingDown(remaining: cooldownSeconds - elapsed)
        }
        if elapsed < speakingWindow { return .speaking }
        if elapsed < cooldownSeconds { return .coolingDown(remaining: cooldownSeconds - elapsed) }
        return .onMicSilent
    }

    /// 把一个昵称（可能是任意写法）解析成配置中的目标，并做头像二次校验。
    /// 头像不一致时返回 nil（同名不同人）。
    ///
    /// 注意：只有**用户显式配置**的 avatarHash 才能用于拒绝匹配。
    /// 自动学习到的头像不能用于拒绝——抖音对部分麦位显示 `**` 占位符，
    /// 学到的是错误头像，用它拒绝会让目标永远匹配不上。
    private func resolveTarget(matching nickname: String) -> TargetConfig? {
        guard let match = targetIndex.match(nickname) else { return nil }
        let target = match.target

        let seat = seatAvatarHash[SubtitleDeduplicator.normalizeKey(nickname)]
            ?? seatAvatarHash[SubtitleDeduplicator.normalizeKey(target.nickname)]

        guard TargetMatcher.verifyAvatar(configuredHash: target.avatarHash, seatHash: seat ?? "") else {
            // 同名不同人 → 不认为是目标
            return nil
        }
        return target
    }

}
