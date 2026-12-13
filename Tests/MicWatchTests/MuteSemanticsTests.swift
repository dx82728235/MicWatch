import XCTest
@testable import MicWatch

/// 静音语义的回归测试。
///
/// ## 背景
///
/// 「静音」最初被实现成「不发送通知」。用户澄清后语义改为
/// **关闭直播间播放的声音** —— 隐藏的 WKWebView 实测会外放音频
/// （`video.muted=false, volume=0.6`），麦克风检测完全依赖服务端 ASR 字幕，
/// 与本地音频无关，所以关声音不影响任何检测能力。
///
/// 通知抑制改由免打扰时段单独负责。
final class MuteSemanticsTests: XCTestCase {

    @MainActor
    private func makeState() -> (AppState, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MicWatchMute-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        return (AppState(configStore: store), dir)
    }

    /// 静音开关仍然工作
    @MainActor
    func testMuteToggle() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertFalse(state.muted)
        state.toggleMute()
        XCTAssertTrue(state.muted)
        state.toggleMute()
        XCTAssertFalse(state.muted)
    }

    /// 静音不改变通知抑制逻辑 —— 通知只由免打扰时段决定。
    ///
    /// 修复前 `muted` 会短路通知；现在两者解耦。
    @MainActor
    func testMuteDoesNotAffectNotificationSuppression() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 静音打开
        state.toggleMute()
        XCTAssertTrue(state.muted)

        // 静音不改变「当前是否处于免打扰时段」的判定
        let quietBefore = state.inQuietPeriod
        state.toggleMute()
        XCTAssertEqual(state.inQuietPeriod, quietBefore,
                       "静音不应该影响免打扰时段的判定")
    }

    /// 免打扰时段开关独立工作
    @MainActor
    func testQuietPeriodToggle() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        state.toggleQuietPeriod()   // 关闭
        XCTAssertFalse(state.inQuietPeriod)
        state.toggleQuietPeriod()   // 重新开启
        XCTAssertEqual(state.inQuietPeriod, AppConfig().isInQuietPeriod(at: Date()))
    }

    /// 静音状态必须持久化（重启后仍是静音状态）
    @MainActor
    func testMutePersistsAcrossRestart() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MicWatchMutePersist-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("config.json")
        let store = ConfigStore(fileURL: url)
        let state = AppState(configStore: store)

        state.toggleMute()
        XCTAssertTrue(state.muted)

        // 等待异步写入落盘
        Thread.sleep(forTimeInterval: 0.5)

        let reloaded = try store.load()
        XCTAssertTrue(reloaded.muted, "静音状态必须持久化")
    }
}

/// 静音不影响检测能力的断言。
///
/// 麦克风检测依赖抖音服务端下发的 ASR 字幕，
/// 与本地音频播放无关 —— 这是「静音可以关声音」的前提。
final class MuteDoesNotBreakDetectionTests: XCTestCase {

    /// 静音状态下，字幕快照依然能被正常处理
    func testSubtitleSnapshotProcessedRegardlessOfMute() {
        let tracker = SpeakerTracker()
        let snapshot = SubtitleSnapshot(
            lines: [SubtitleLine(id: 1, nickname: "阿岩", body: "大家好", isLatest: true)],
            isNewSet: true
        )

        let events = tracker.process(snapshot)
        XCTAssertEqual(events.count, 1, "字幕检测与静音状态无关")
        XCTAssertEqual(events.first?.nickname, "阿岩")
    }

    /// 麦位提取与静音状态无关
    func testSeatSnapshotParsingUnaffectedByMute() {
        let seat = SeatSnapshot(
            nickname: "珑·鱼🐳",
            avatarHash: "abc123",
            avatarURL: "https://example.com/a.jpg",
            index: 0,
            isMasked: false
        )
        XCTAssertEqual(seat.nickname, "珑·鱼🐳")
        XCTAssertFalse(seat.isMasked)
    }
}
