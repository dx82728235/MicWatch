import XCTest
@testable import MicWatch

/// 状态机测试：冷却、下麦清零、降级、头像二次校验。
/// 这些规则直接决定「会不会误报」和「会不会漏报」。
final class MonitorEngineTests: XCTestCase {

    private func makeEngine(
        targets: [TargetConfig] = [TargetConfig(nickname: "珑· 例外🖇️")],
        cooldown: TimeInterval = 120
    ) -> MonitorEngine {
        let engine = MonitorEngine()
        engine.cooldownSeconds = cooldown
        engine.reset(targets: targets)
        return engine
    }

    private func notifies(in outputs: [MonitorEngine.Output]) -> [String] {
        outputs.compactMap { output in
            if case .notify(let nickname) = output { return nickname }
            return nil
        }
    }

    // MARK: - 基本触发

    func testFirstSpeechTriggersNotification() {
        let engine = makeEngine()
        let outputs = engine.handleSubtitle(nickname: "珑· 例外🖇️")

        XCTAssertEqual(notifies(in: outputs), ["珑· 例外🖇️"])
    }

    func testNonTargetSpeechDoesNotNotify() {
        let engine = makeEngine()
        let outputs = engine.handleSubtitle(nickname: "陌生人")

        XCTAssertTrue(notifies(in: outputs).isEmpty)
    }

    // MARK: - 冷却

    func testSecondSpeechWithinCooldownDoesNotNotify() {
        let engine = makeEngine()
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        let outputs = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(30))

        XCTAssertTrue(notifies(in: outputs).isEmpty, "冷却期内不应重复通知")
    }

    func testSpeechAfterCooldownExpiresNotifiesAgain() {
        let engine = makeEngine(cooldown: 120)
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        // 121 秒后：超过冷却时长
        let outputs = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(121))

        XCTAssertEqual(notifies(in: outputs), ["珑· 例外🖇️"], "冷却期满后应重新通知")
    }

    /// 冷却期的定义是「该人持续不出声满 N 秒」，
    /// 所以只要他一直在说，冷却窗口就不断后延。
    func testContinuedSpeakingKeepsExtendingCooldown() {
        let engine = makeEngine(cooldown: 120)
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        // 每 100 秒说一次，永远在冷却期内
        var notifyCount = 1
        for step in 1...4 {
            let outputs = engine.handleSubtitle(
                nickname: "珑· 例外🖇️",
                at: base.addingTimeInterval(Double(step) * 100)
            )
            notifyCount += notifies(in: outputs).count
        }

        XCTAssertEqual(notifyCount, 1, "持续说话期间不应重复通知")
    }

    func testCooldownStateIsReported() {
        let engine = makeEngine()
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        let outputs = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(30))

        let coolingStates = outputs.compactMap { output -> TargetState? in
            if case .stateChanged(_, let state) = output { return state }
            return nil
        }
        XCTAssertTrue(coolingStates.contains { $0.isCoolingDown }, "冷却期内状态应为 coolingDown")
    }

    func testCooldownRemainingCountsDown() {
        let engine = makeEngine(cooldown: 120)
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        let remaining = engine.cooldownRemaining(for: "珑· 例外🖇️", at: base.addingTimeInterval(48))

        XCTAssertEqual(remaining, 72, accuracy: 0.5)
    }

    // MARK: - 下麦清零

    /// 下麦立即清零冷却 → 重新上麦说话必通知
    func testLeavingMicClearsCooldown() {
        let engine = makeEngine()
        let base = Date()

        // 他在麦上
        _ = engine.handleSeats(nicknames: ["珑· 例外🖇️"], avatarHashes: [:], at: base)
        // 说话了
        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(1))

        // 他下麦了（需过宽限期才判定）
        _ = engine.handleSeats(nicknames: [], avatarHashes: [:], at: base.addingTimeInterval(20))

        // 又上麦说话 —— 距首次通知才 30 秒，但下麦已清零
        _ = engine.handleSeats(nicknames: ["珑· 例外🖇️"], avatarHashes: [:], at: base.addingTimeInterval(25))
        let speechOutputs = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(30))

        XCTAssertEqual(notifies(in: speechOutputs), ["珑· 例外🖇️"], "下麦后重新上麦说话必须通知")
    }

    /// 麦位快照迟到不能立刻清掉冷却，否则会通知风暴
    func testLateSeatSnapshotDoesNotClearCooldownImmediately() {
        let engine = makeEngine()
        let base = Date()

        _ = engine.handleSeats(nicknames: ["珑· 例外🖇️"], avatarHashes: [:], at: base)
        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(1))

        // 快照刚说他人不在麦，但还没过宽限期
        _ = engine.handleSeats(nicknames: [], avatarHashes: [:], at: base.addingTimeInterval(5))

        // 仍在冷却期内 → 不应通知
        let outputs = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(6))
        XCTAssertTrue(notifies(in: outputs).isEmpty, "宽限期内不应因快照延迟而清掉冷却")
    }

    /// 人先开口、麦位快照后到，也必须能正确判定在麦
    func testSpeechBeforeSeatSnapshotStillCountsAsOnMic() {
        let engine = makeEngine()
        let base = Date()

        // 还没拿到快照，人就开口了
        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)

        // 快照后到，确认他仍在麦上且保留当前说话状态。
        _ = engine.handleSeats(nicknames: ["珑· 例外🖇️"], avatarHashes: [:], at: base.addingTimeInterval(2))
        XCTAssertEqual(engine.state(for: "珑· 例外🖇️"), .speaking)
    }

    func testSubtitleRevisionDuringCooldownPreservesCooldownOnSeatRefresh() {
        let engine = makeEngine(cooldown: 120)
        let base = Date(timeIntervalSince1970: 1_000)
        _ = engine.handleSeats(nicknames: ["珑· 例外🖇️"], at: base)
        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(1))
        _ = engine.tick(at: base.addingTimeInterval(4))
        XCTAssertTrue(engine.state(for: "珑· 例外🖇️").isCoolingDown)

        _ = engine.observeSpeechActivity(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(10))
        XCTAssertTrue(engine.state(for: "珑· 例外🖇️").isCoolingDown)
        XCTAssertEqual(engine.cooldownRemaining(for: "珑· 例外🖇️", at: base.addingTimeInterval(10)), 120)

        _ = engine.handleSeats(nicknames: ["珑· 例外🖇️"], at: base.addingTimeInterval(11))
        XCTAssertTrue(engine.state(for: "珑· 例外🖇️").isCoolingDown)
        XCTAssertEqual(engine.cooldownRemaining(for: "珑· 例外🖇️", at: base.addingTimeInterval(11)), 119)
    }

    func testLeavingMicSetsStateOffMic() {
        let engine = makeEngine()
        let base = Date()

        _ = engine.handleSeats(nicknames: ["珑· 例外🖇️"], avatarHashes: [:], at: base)
        XCTAssertEqual(engine.state(for: "珑· 例外🖇️"), .onMicSilent)

        let outputs = engine.handleSeats(nicknames: [], avatarHashes: [:], at: base.addingTimeInterval(20))
        let offMic = outputs.contains { output in
            if case .stateChanged(_, let state) = output { return state == .offMic }
            return false
        }
        XCTAssertTrue(offMic)
    }

    // MARK: - 上麦

    func testJoiningMicSetsOnMicSilent() {
        let engine = makeEngine()
        let outputs = engine.handleSeats(nicknames: ["珑· 例外🖇️"], avatarHashes: [:])

        let onMic = outputs.contains { output in
            if case .stateChanged(_, let state) = output { return state == .onMicSilent }
            return false
        }
        XCTAssertTrue(onMic)
    }

    // MARK: - 降级模式

    /// 字幕长时间静默 → 降级
    func testSubtitleSilenceTriggersDegradedMode() {
        let engine = makeEngine()
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        XCTAssertFalse(engine.isDegraded)

        // 181 秒没有任何字幕
        let outputs = engine.tick(at: base.addingTimeInterval(181))

        XCTAssertTrue(engine.isDegraded)
        XCTAssertTrue(outputs.contains { output in
            if case .subtitleAvailabilityChanged(let available) = output { return !available }
            return false
        })
    }

    /// 降级后新字幕到来 → 恢复可用
    func testSubtitleArrivalRestoresAvailability() {
        let engine = makeEngine()
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        _ = engine.tick(at: base.addingTimeInterval(181))
        XCTAssertTrue(engine.isDegraded)

        let outputs = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base.addingTimeInterval(185))

        XCTAssertFalse(engine.isDegraded)
        XCTAssertTrue(outputs.contains { output in
            if case .subtitleAvailabilityChanged(let available) = output { return available }
            return false
        })
    }

    /// 降级时只报上麦，不报「开始说话」
    func testDegradedModeReportsOnMicOnly() {
        let engine = makeEngine()
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        _ = engine.tick(at: base.addingTimeInterval(181))
        XCTAssertTrue(engine.isDegraded)

        let outputs = engine.handleSeats(nicknames: ["珑· 例外🖇️"], avatarHashes: [:])
        let onMicOnly = outputs.compactMap { output -> String? in
            if case .onMicOnly(let nickname) = output { return nickname }
            return nil
        }
        XCTAssertEqual(onMicOnly, ["珑· 例外🖇️"], "降级模式应产出 onMicOnly")
        XCTAssertTrue(notifies(in: outputs).isEmpty, "降级模式不应产出 notify")
    }

    /// 麦位快照是高频的，降级通知只能在上麦时发一次，不能每次刷新都发
    func testDegradedNotificationFiresOnlyOncePerMicSession() {
        let engine = makeEngine()
        let base = Date()

        _ = engine.handleSubtitle(nickname: "珑· 例外🖇️", at: base)
        _ = engine.tick(at: base.addingTimeInterval(181))
        XCTAssertTrue(engine.isDegraded)

        var onMicOnlyCount = 0
        for step in 0..<5 {
            let outputs = engine.handleSeats(nicknames: ["珑· 例外🖇️"], avatarHashes: [:], at: base.addingTimeInterval(182 + Double(step)))
            onMicOnlyCount += outputs.compactMap { output -> String? in
                if case .onMicOnly = output { return "x" }
                return nil
            }.count
        }

        XCTAssertEqual(onMicOnlyCount, 1, "降级通知只在首次上麦时发一次")
    }

    // MARK: - 头像二次校验

    /// 昵称相同但头像不同 → 同名不同人，不应通知
    func testSameNicknameDifferentAvatarIsRejected() {
        let engine = makeEngine(targets: [TargetConfig(nickname: "阿岩", avatarHash: "aaaa1111bbbb2222")])

        // 麦位上的阿岩头像是另一个 hash
        _ = engine.handleSeats(nicknames: ["阿岩"], avatarHashes: ["阿岩": "cccc3333dddd4444"])
        let outputs = engine.handleSubtitle(nickname: "阿岩")

        XCTAssertTrue(notifies(in: outputs).isEmpty, "同名不同人不应触发通知")
    }

    /// 昵称相同且头像一致 → 同一个人，通知
    func testSameNicknameSameAvatarNotifies() {
        let engine = makeEngine(targets: [TargetConfig(nickname: "阿岩", avatarHash: "aaaa1111bbbb2222")])

        _ = engine.handleSeats(nicknames: ["阿岩"], avatarHashes: ["阿岩": "aaaa1111bbbb2222"])
        let outputs = engine.handleSubtitle(nickname: "阿岩")

        XCTAssertEqual(notifies(in: outputs), ["阿岩"])
    }

    /// 首次匹配自动记住头像
    func testAvatarIsLearnedOnFirstMatch() {
        let engine = makeEngine(targets: [TargetConfig(nickname: "小满")])

        let outputs = engine.handleSeats(nicknames: ["小满"], avatarHashes: ["小满": "eeee5555ffff6666"])

        let learned = outputs.contains { output in
            if case .avatarLearned(_, let hash) = output { return hash == "eeee5555ffff6666" }
            return false
        }
        XCTAssertTrue(learned, "首次匹配应学习并上报头像 hash")
    }

    /// 抖音对部分麦位显示 `**` 占位符，此时学到的头像是错的。
    /// 自动学到的头像**不能**用于拒绝匹配，否则目标永远匹配不上。
    func testLearnedAvatarDoesNotBlockMatching() {
        let engine = makeEngine(targets: [TargetConfig(nickname: "珑·纳迪牙⛓️")])

        // 麦位上该人的昵称是占位符，学到的头像是错的
        _ = engine.handleSeats(nicknames: ["**"], avatarHashes: ["**": "deadbeefdeadbeef"])

        let outputs = engine.handleSubtitle(nickname: "珑·纳迪牙⛓️")
        XCTAssertEqual(notifies(in: outputs), ["珑·纳迪牙⛓️"], "自动学到的错误头像不应导致匹配失败")
    }

    /// 目标没配置头像时，麦位头像与之不同也不应拒绝
    func testUnconfiguredAvatarNeverBlocksMatching() {
        let engine = makeEngine(targets: [TargetConfig(nickname: "阿岩")])

        _ = engine.handleSeats(nicknames: ["阿岩"], avatarHashes: ["阿岩": "aaaa1111bbbb2222"])
        let outputs = engine.handleSubtitle(nickname: "阿岩")

        XCTAssertEqual(notifies(in: outputs), ["阿岩"])
    }

    // MARK: - 匹配

    func testFuzzyNicknameMatch() {
        let engine = makeEngine(targets: [TargetConfig(nickname: "珑· 例外🖇️")])
        // 昵称带了个额外空格
        let outputs = engine.handleSubtitle(nickname: "珑·例外🖇️")

        XCTAssertEqual(notifies(in: outputs).count, 1, "空格差异应能模糊匹配")
    }

    func testMultipleTargetsAllNotified() {
        let engine = makeEngine(targets: [
            TargetConfig(nickname: "珑· 例外🖇️"),
            TargetConfig(nickname: "珑·Yeps♾️")
        ])

        let outputs = engine.handleSubtitle(nickname: "珑·Yeps♾️")
        XCTAssertEqual(notifies(in: outputs), ["珑·Yeps♾️"])
    }
}
