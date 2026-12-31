import XCTest
@testable import MicWatch

final class AutoUnmuteTests: XCTestCase {
    @MainActor
    private func withRoom(_ check: (AppState, ConfigStore, Date) throws -> Void) throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("MicWatchAutoUnmute-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        let state = AppState(configStore: store)
        XCTAssertTrue(state.addRoom(roomId: "123456", title: "测试房"))
        state.switchRoom(to: "123456")
        XCTAssertTrue(state.addTarget(nickname: "阿岩"))

        // 禁止系统通知，以确定的时刻驱动字幕和冷却。
        let start = AppStateFlowTests.date(minute: 58)
        state.tick(at: start)
        XCTAssertTrue(state.inQuietPeriod)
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
            XCTAssertTrue(state.muted)
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(3, "阿 岩")])),
                         at: start.addingTimeInterval(5))
            XCTAssertFalse(state.muted)
            XCTAssertEqual(state.events.count, 1, "通知仍在冷却")
            XCTAssertTrue(state.inQuietPeriod)

            state.tick(at: start.addingTimeInterval(130))
            XCTAssertFalse(state.muted, "发言结束后保持房间声音开启")

            state.setAutoUnmuteEnabled(false)
            state.toggleMute()
            state.handle(.subtitles(SubtitleSnapshot(lines: [line(4)])),
                         at: start.addingTimeInterval(131))
            XCTAssertTrue(state.muted)
            XCTAssertEqual(state.events.count, 2)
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
            // 同行修订更新发言活动。尽管第二行距第一行已满 3 秒，
            // 它距最近一次活动只有 2 秒，仍属同一次连续发言。
            let revised = line(1, body: "大家下午好")
            state.handle(.subtitles(SubtitleSnapshot(lines: [revised])), at: start.addingTimeInterval(2))
            XCTAssertTrue(state.muted)
            let continued = SubtitleSnapshot(lines: [line(2)])
            state.handle(.subtitles(continued), at: start.addingTimeInterval(4))
            XCTAssertTrue(state.muted)
            state.handle(.subtitles(continued), at: start.addingTimeInterval(6))
            XCTAssertTrue(state.muted, "重复快照不会触发恢复，也不会延后发言间隔")

            state.handle(.subtitles(SubtitleSnapshot(lines: [line(3)])),
                         at: start.addingTimeInterval(7))
            XCTAssertFalse(state.muted, "停顿达到 3 秒后重新发言可以恢复声音")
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
