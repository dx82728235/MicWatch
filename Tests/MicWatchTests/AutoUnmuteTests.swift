import XCTest
@testable import MicWatch

final class AutoUnmuteTests: XCTestCase {
    private final class RecordingNotifier: SpeakingNotifier {
        let channel = Notifier.Channel.fallback
        var sent: [String] = []

        func requestAuthorization() async -> Bool { false }

        func notifySpeaking(nickname: String, roomTitle: String, roomId: String, unverified: Bool) {
            sent.append(nickname)
        }
    }

    @MainActor
    private func withRoom(notifier: RecordingNotifier = RecordingNotifier(),
                          _ check: (AppState, ConfigStore, Date) throws -> Void) throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("MicWatchAutoUnmute-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        let state = AppState(configStore: store, notifier: notifier)
        XCTAssertTrue(state.addRoom(roomId: "123456", title: "测试房"))
        state.switchRoom(to: "123456")
        XCTAssertTrue(state.addTarget(nickname: "阿岩"))

        let start = AppStateFlowTests.date(minute: 10)
        state.tick(at: start)
        XCTAssertFalse(state.inQuietPeriod)
        try check(state, store, start)
    }

    private func line(
        _ id: Int, _ nickname: String = "阿岩", body: String = "大家好", isLatest: Bool = true
    ) -> SubtitleLine {
        SubtitleLine(id: id, nickname: nickname, body: body, isLatest: isLatest)
    }

    @MainActor
    func testOnlyConfirmedFollowedSpeechWithSettingEnabledUnmutes() throws {
        try withRoom { state, _, start in
            XCTAssertFalse(state.autoUnmuteEnabled)
            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(1)])), at: start)
            XCTAssertTrue(state.muted)
            XCTAssertEqual(state.events.count, 1)

            state.setAutoUnmuteEnabled(true)
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(2, "陌生人")])),
                         at: start.addingTimeInterval(4))
            state.tick(at: start.addingTimeInterval(120))
            XCTAssertTrue(state.muted, "满两分钟时仍需等到开口")
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(3, "阿 岩")])),
                         at: start.addingTimeInterval(120))
            XCTAssertFalse(state.muted)
            XCTAssertEqual(state.events.count, 2)
            XCTAssertFalse(state.inQuietPeriod)

            state.tick(at: start.addingTimeInterval(130))
            XCTAssertFalse(state.muted, "发言结束后保持房间声音开启")

            state.setAutoUnmuteEnabled(false)
            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(4)])),
                         at: start.addingTimeInterval(240))
            XCTAssertTrue(state.muted)
            XCTAssertEqual(state.events.count, 3)
        }
    }

    @MainActor
    func testQuietPeriodBoundariesUseEventTimeBeforeNextTick() throws {
        let quietStart = AppStateFlowTests.date(minute: 58)
        for seconds in [-1, 0, 60, 120, 180, 239, 240] {
            let notifier = RecordingNotifier()
            try withRoom(notifier: notifier) { state, _, _ in
                let time = quietStart.addingTimeInterval(Double(seconds))
                let quiet = (0..<240).contains(seconds)
                state.setAutoUnmuteEnabled(true)
                state.toggleMute()
                state.tick(at: time.addingTimeInterval(-1))
                state.handle(.subtitles(SubtitleSnapshot(lines: [line(1)])), at: time)
                XCTAssertEqual(state.inQuietPeriod, quiet, "偏移 \(seconds) 秒")
                XCTAssertEqual(state.muted, quiet, "偏移 \(seconds) 秒")
                XCTAssertEqual(notifier.sent, quiet ? [] : ["阿岩"])
                XCTAssertEqual(state.events.first?.nickname, "阿岩")
                XCTAssertEqual(state.subtitleFeed.first?.body, "大家好")
            }
        }
    }

    @MainActor
    func testQuietPeriodKeepsTrackingAndDoesNotReplaySuppressedSpeech() throws {
        let notifier = RecordingNotifier()
        try withRoom(notifier: notifier) { state, _, _ in
            let end = AppStateFlowTests.date(minute: 2, hour: 13)
            state.setAutoUnmuteEnabled(true)
            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(1)])), at: end.addingTimeInterval(-30))
            XCTAssertTrue(state.muted)
            state.toggleMute()
            XCTAssertFalse(state.muted, "免打扰期间仍可手动恢复播放")
            state.toggleMute()
            state.tick(at: end)
            XCTAssertTrue(state.muted, "免打扰结束不补播")
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(2)])), at: end)
            XCTAssertTrue(state.muted, "免打扰期间的发言也计入两分钟间隔")
            XCTAssertTrue(notifier.sent.isEmpty)
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(3)])), at: end.addingTimeInterval(120))
            XCTAssertFalse(state.muted)
            XCTAssertEqual(notifier.sent, ["阿岩"])
        }
    }

    @MainActor
    func testQuietPeriodSuppressesUnverifiedNotificationsWithoutMutingPlayback() throws {
        let notifier = RecordingNotifier()
        try withRoom(notifier: notifier) { state, _, _ in
            let quietStart = AppStateFlowTests.date(minute: 58)
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(1, "路人")])),
                         at: quietStart.addingTimeInterval(-182))
            state.tick(at: quietStart.addingTimeInterval(-1))
            XCTAssertFalse(state.subtitleAvailable)
            state.handle(.seats([SeatSnapshot(
                nickname: "阿岩", avatarHash: "", avatarURL: "", index: 0, isMasked: false
            )]), at: quietStart)
            XCTAssertTrue(notifier.sent.isEmpty)
            XCTAssertEqual(state.events.first?.unverified, true)
            XCTAssertFalse(state.muted, "进入免打扰不改变正在播放的声音")
        }
    }

    @MainActor
    func testDisabledQuietPeriodAllowsNotificationsAndAutoUnmute() throws {
        let notifier = RecordingNotifier()
        try withRoom(notifier: notifier) { state, _, _ in
            state.toggleQuietPeriod()
            state.setAutoUnmuteEnabled(true)
            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(1)])),
                         at: AppStateFlowTests.date(minute: 58))
            XCTAssertFalse(state.muted)
            XCTAssertEqual(notifier.sent, ["阿岩"])
        }
    }

    @MainActor
    func testContinuousSpeechDoesNotOverrideManualMute() throws {
        try withRoom { state, _, start in
            state.setAutoUnmuteEnabled(true)
            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(1)])), at: start)
            XCTAssertFalse(state.muted)

            state.toggleMute()
            // 同行修订也算字幕活动，下一句离它还差一点才满两分钟。
            let revised = line(1, body: "大家下午好")
            state.handle(.subtitles(SubtitleSnapshot(lines: [revised])), at: start.addingTimeInterval(30))
            XCTAssertTrue(state.muted)
            let continued = SubtitleSnapshot(lines: [line(2)])
            let lastActivity = start.addingTimeInterval(149.999)
            state.handle(.subtitles(continued), at: lastActivity)
            XCTAssertTrue(state.muted)
            state.handle(.subtitles(continued), at: start.addingTimeInterval(200))
            XCTAssertTrue(state.muted, "重复快照不会触发恢复，也不会延后发言间隔")

            state.handle(.subtitles(SubtitleSnapshot(lines: [line(3)])),
                         at: lastActivity.addingTimeInterval(120))
            XCTAssertFalse(state.muted, "停顿达到 120 秒后重新发言可以恢复声音")
        }
    }

    @MainActor
    func testEachFollowedPersonHasAnIndependentSilenceInterval() throws {
        try withRoom { state, _, start in
            XCTAssertTrue(state.addTarget(nickname: "小满"))
            state.setAutoUnmuteEnabled(true)
            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(1)])), at: start)
            XCTAssertFalse(state.muted)

            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(2, "小满")])),
                         at: start.addingTimeInterval(60))
            XCTAssertFalse(state.muted, "另一位关注对象首次开口应立即恢复声音")

            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(3)])),
                         at: start.addingTimeInterval(120))
            XCTAssertFalse(state.muted, "其他人的字幕不应延后阿岩的计时")
        }
    }

    func testAutoUnmuteIgnoresSeatChangesAndNotificationCooldown() {
        for cooldown in [0.0, 30, 120, 300] {
            let engine = MonitorEngine()
            engine.cooldownSeconds = cooldown
            engine.reset(targets: [TargetConfig(nickname: "阿岩")])
            let start = Date(timeIntervalSince1970: 100)
            func canUnmute(at seconds: TimeInterval) -> Bool {
                engine.handleSubtitle(nickname: "阿岩", at: start.addingTimeInterval(seconds)).contains {
                    if case .targetStartedSpeaking = $0 { return true }
                    return false
                }
            }

            XCTAssertTrue(canUnmute(at: 0))
            engine.handleSeats(nicknames: [], at: start.addingTimeInterval(15))
            XCTAssertEqual(engine.state(for: "阿岩"), .offMic)
            engine.handleSeats(nicknames: ["阿岩"], at: start.addingTimeInterval(20))
            XCTAssertFalse(canUnmute(at: 30), "下麦不应清除自动取消静音的计时")
            engine.tick(at: start.addingTimeInterval(100))
            XCTAssertFalse(canUnmute(at: 149))
            XCTAssertTrue(canUnmute(at: 269))
        }
    }

    @MainActor
    func testHistoryAndUnverifiedSeatDoNotUnmute() throws {
        try withRoom { state, _, start in
            state.setAutoUnmuteEnabled(true)
            state.toggleMute()
            state.handle(.ready, at: start)
            state.handle(.subtitles(SubtitleSnapshot(lines: [
                line(1, isLatest: false), line(2, "陌生人")
            ])), at: start)
            XCTAssertTrue(state.muted, "首次快照中关注对象的历史字幕不恢复声音")

            let degraded = start.addingTimeInterval(181)
            state.tick(at: degraded)
            XCTAssertFalse(state.subtitleAvailable)
            state.handle(.seats([SeatSnapshot(
                nickname: "阿岩", avatarHash: "", avatarURL: "", index: 0, isMasked: false
            )]), at: degraded)
            XCTAssertTrue(state.muted)
            XCTAssertEqual(state.events.first?.unverified, true)

            state.handle(.subtitles(SubtitleSnapshot(lines: [line(3)])), at: degraded.addingTimeInterval(1))
            XCTAssertFalse(state.muted)
        }
    }

    func testConfiguredAvatarMismatchIsNotRecognizedAsFollowedSpeech() {
        let engine = MonitorEngine()
        engine.reset(targets: [TargetConfig(nickname: "阿岩", avatarHash: "expected")])
        let start = Date(timeIntervalSince1970: 100)
        engine.handleSeats(nicknames: ["阿岩"], avatarHashes: ["阿岩": "other"], at: start)
        XCTAssertFalse(engine.handleSubtitle(nickname: "阿岩", at: start).contains {
            if case .targetStartedSpeaking = $0 { return true }
            return false
        })
        engine.handleSeats(nicknames: ["阿岩"], avatarHashes: ["阿岩": "expected"], at: start)
        XCTAssertTrue(engine.handleSubtitle(nickname: "阿岩", at: start).contains {
            if case .targetStartedSpeaking = $0 { return true }
            return false
        })
    }

    @MainActor
    func testAutoUnmuteSettingAndRestoredAudioStatePersistTogether() throws {
        try withRoom { state, store, start in
            state.toggleMute()
            state.setAutoUnmuteEnabled(true)

            let initial = try waitForStoredConfig(store) { $0.autoUnmuteEnabled && $0.muted }
            XCTAssertTrue(initial.autoUnmuteEnabled)
            XCTAssertTrue(initial.muted)

            state.handle(.subtitles(SubtitleSnapshot(lines: [line(1)])), at: start)
            let restored = try waitForStoredConfig(store) { $0.autoUnmuteEnabled && !$0.muted }
            XCTAssertTrue(restored.autoUnmuteEnabled)
            XCTAssertFalse(restored.muted)

            state.setAutoUnmuteEnabled(false)
            XCTAssertFalse(try waitForStoredConfig(store) { !$0.autoUnmuteEnabled }.autoUnmuteEnabled)
        }
    }

    private func waitForStoredConfig(_ store: ConfigStore, until matches: (AppConfig) -> Bool) throws -> AppConfig {
        for _ in 0..<100 {
            let config = try store.load()
            if matches(config), !config.rooms.isEmpty { return config }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTFail("等待配置写入超时")
        return try store.load()
    }
}
