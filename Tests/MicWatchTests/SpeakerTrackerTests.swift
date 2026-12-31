import XCTest
@testable import MicWatch

/// 发言状态追踪器的单元测试。
///
/// 这是替换掉旧「前缀收敛去重」后的核心逻辑，
/// 必须证明：完整句被正确读出、说话人切换被正确识别、修订版不被误判成新发言。
final class SpeakerTrackerTests: XCTestCase {

    /// 构造一个快照：最后一行是 isLatest。
    /// 行 ID 按序号分配，模拟注入脚本用 WeakMap 给 DOM 节点分配的稳定身份。
    private func snapshot(_ lines: [(nick: String, body: String)]) -> SubtitleSnapshot {
        SubtitleSnapshot(
            lines: lines.enumerated().map { index, line in
                SubtitleLine(
                    id: index + 1,
                    nickname: line.nick,
                    body: line.body,
                    isLatest: index == lines.count - 1
                )
            }
        )
    }

    /// 构造一个快照，并**显式指定行 ID**。
    ///
    /// 用于模拟「同一行在多次快照中保持同一 ID」的真实情况：
    /// 行 ID 稳定是判定「同一句话在增长」的唯一依据。
    private func snapshot(_ lines: [(id: Int, nick: String, body: String)]) -> SubtitleSnapshot {
        SubtitleSnapshot(
            lines: lines.enumerated().map { index, line in
                SubtitleLine(
                    id: line.id,
                    nickname: line.nick,
                    body: line.body,
                    isLatest: index == lines.count - 1
                )
            }
        )
    }

    func testFirstSnapshotProducesSpeechEvent() {
        let tracker = SpeakerTracker()
        // 第一次看到这一行 → 他开始说了这句
        let events = tracker.process(snapshot([("阿岩", "你好")]))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.nickname, "阿岩")
    }

    func testSameSpeakerGrowingTextIsNotNewSpeech() {
        let tracker = SpeakerTracker()
        _ = tracker.process(snapshot([(id: 1, nick: "阿岩", body: "你好")]))
        // 同一行 ID，正文增长 → 同一句 → 不是新发言
        let events = tracker.process(snapshot([(id: 1, nick: "阿岩", body: "你好啊")]))
        XCTAssertTrue(events.isEmpty, "同一句的增长不应算新发言")
    }

    func testUnchangedSnapshotDoesNotExtendSpeakingWindow() {
        let tracker = SpeakerTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        let line = snapshot([(id: 7, nick: "阿岩", body: "停顿中的字幕")])
        _ = tracker.process(line, at: start)

        XCTAssertTrue(tracker.process(line, at: start.addingTimeInterval(2)).isEmpty)
        XCTAssertEqual(tracker.lastSpeechAt(for: "阿岩"), start)
        XCTAssertFalse(tracker.isSpeaking("阿岩", at: start.addingTimeInterval(4)))
    }

    func testChangedTextRefreshesSpeakingWindowWithoutNewEvent() {
        let tracker = SpeakerTracker()
        let start = Date(timeIntervalSince1970: 1_000)
        _ = tracker.process(snapshot([(id: 7, nick: "阿岩", body: "正在说")]), at: start)

        let changed = snapshot([(id: 7, nick: "阿岩", body: "正在说话")])
        XCTAssertTrue(tracker.process(changed, at: start.addingTimeInterval(4)).isEmpty)
        XCTAssertEqual(tracker.lastSpeechAt(for: "阿岩"), start.addingTimeInterval(4))
        XCTAssertTrue(tracker.isSpeaking("阿岩", at: start.addingTimeInterval(6)))
    }

    func testDifferentSpeakerNewRowTriggersNewSpeech() {
        let tracker = SpeakerTracker()
        _ = tracker.process(snapshot([(id: 1, nick: "阿岩", body: "你好")]))
        // 换成另一个人，且是新的一行（新 ID）→ 新发言
        let events = tracker.process(snapshot([(id: 2, nick: "小满", body: "在的")]))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.nickname, "小满")
    }

    /// 关键回归：多个麦位可以同时说话。
    /// 早期实现只看「容器最后一行」，导致同时说话的非最后一人被漏掉，
    /// 目标在麦上且正在说话却始终不触发通知。
    func testSimultaneousSpeakersBothDetected() {
        let tracker = SpeakerTracker()
        // 容器里两行，两个人同时在说
        let events = tracker.process(snapshot([
            (id: 1, nick: "阿岩", body: "我在说话甲"),
            (id: 2, nick: "小满", body: "我在说话乙")
        ]))
        XCTAssertEqual(events.count, 2, "同时说话的两人都应被检测到")
        let nicks = Set(events.map(\.nickname))
        XCTAssertTrue(nicks.contains("阿岩"))
        XCTAssertTrue(nicks.contains("小满"))
    }

    /// 目标不是最后一个说话人时，也必须能触发
    func testTargetNotLastSpeakerStillDetected() {
        let tracker = SpeakerTracker()
        let events = tracker.process(snapshot([
            (id: 1, nick: "阿岩", body: "我是目标"),
            (id: 2, nick: "小满", body: "我在后面说话")
        ]))
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events.contains { $0.nickname == "阿岩" },
                      "目标不在最后一行时也必须被检测到")
    }

    /// ASR 修订版：整句被替换成带标点的版本，且不是旧版前缀。
    /// 关键：修订发生时说话人没变，且容器行数没增加 → 不该产生新发言事件。
    func testASRRevisionIsNotNewSpeech() {
        let tracker = SpeakerTracker()
        _ = tracker.process(snapshot([(id: 1, nick: "阿岩", body: "淡紫色的回忆太在心里")]))
        // 修订版：同一行 ID，内容整个替换
        let events = tracker.process(snapshot([(id: 1, nick: "阿岩", body: "淡紫色的回忆带在心里，你不会成为我的过去。")]))
        XCTAssertTrue(events.isEmpty, "ASR 修订不应被误判成新发言")
    }

    /// 同一个容器里出现新行 = 他说完了上一句，开始新的一句。
    func testNewRowInContainerIsNewSpeech() {
        let tracker = SpeakerTracker()
        _ = tracker.process(snapshot([(id: 1, nick: "阿岩", body: "第一句")]))
        // 容器里多了一行（新 ID = 2）
        let events = tracker.process(
            snapshot([(id: 1, nick: "阿岩", body: "第一句"), (id: 2, nick: "阿岩", body: "第二句")])
        )
        XCTAssertEqual(events.count, 1, "容器新增一行应算一次新发言")
    }

    /// 连续多个说话人交替，事件数应等于切换次数
    func testAlternatingSpeakers() {
        let tracker = SpeakerTracker()
        var total = 0
        let sequence = ["阿岩", "小满", "阿岩", "小满"]
        for (index, nick) in sequence.enumerated() {
            // 每次都是新的一行（新 ID）→ 每次都算新发言
            let events = tracker.process(snapshot([(id: index + 1, nick: nick, body: "第\(index)句")]))
            total += events.count
        }
        XCTAssertEqual(total, 4)
    }

    func testCurrentSpeakerDetection() {
        let tracker = SpeakerTracker()
        _ = tracker.process(snapshot([(id: 1, nick: "阿岩", body: "你好"), (id: 2, nick: "小满", body: "在的")]))
        // 两个人都是「最近 3 秒内发过言」
        XCTAssertTrue(tracker.isSpeaking("小满"))
        XCTAssertTrue(tracker.isSpeaking("阿岩"))
    }

    func testEmptySnapshotClearsSpeaker() {
        let tracker = SpeakerTracker()
        _ = tracker.process(snapshot([(id: 1, nick: "阿岩", body: "你好")]))
        XCTAssertTrue(tracker.isSpeaking("阿岩"))
        // 3 秒后不再算「正在说话」
        let later = Date().addingTimeInterval(5)
        XCTAssertFalse(tracker.isSpeaking("阿岩", at: later))
    }

    func testResetClearsState() {
        let tracker = SpeakerTracker()
        let original = snapshot([(id: 1, nick: "阿岩", body: "你好")])
        XCTAssertEqual(tracker.process(original).count, 1)
        tracker.reset()
        XCTAssertFalse(tracker.isSpeaking("阿岩"))
        XCTAssertNil(tracker.lastSpeechAt(for: "阿岩"))
        XCTAssertEqual(tracker.process(original).count, 1, "新页面可重用旧 DOM 行 ID")
    }

    /// 真实房间抓到的样本：整句带标点，昵称带 emoji
    func testRealWorldSample() {
        let tracker = SpeakerTracker()
        let events = tracker.process(snapshot([
            (id: 1, nick: "珑·尹艺璇🍭（泥巴姐）", body: "好嘞，接住！大家中午好，我们唱一首。"),
            (id: 2, nick: "珑·尹艺璇🍭（泥巴姐）", body: "我去，好冷。我们唱首匆匆那年送给大家。")
        ]))
        XCTAssertEqual(events.count, 2, "两行都是新的，各算一次发言")
        XCTAssertEqual(events.last?.nickname, "珑·尹艺璇🍭（泥巴姐）")
        XCTAssertTrue(events.last?.body.contains("好冷") ?? false)
    }
}

/// 免打扰时段的单元测试。
final class QuietPeriodTests: XCTestCase {

    /// 构造某个分钟数的日期
    private func date(minute: Int, hour: Int = 12) -> Date {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 11
        components.hour = hour
        components.minute = minute
        return Calendar.current.date(from: components)!
    }

    /// 默认时段：每小时 58 分到下小时 01 分
    func testQuietPeriodCovers58To01() {
        let config = AppConfig()
        // 58、59、00、01 在免打扰时段内
        XCTAssertTrue(config.isInQuietPeriod(at: date(minute: 58)))
        XCTAssertTrue(config.isInQuietPeriod(at: date(minute: 59)))
        XCTAssertTrue(config.isInQuietPeriod(at: date(minute: 0, hour: 13)))
        XCTAssertTrue(config.isInQuietPeriod(at: date(minute: 1, hour: 13)))
        // 其他时间不在
        XCTAssertFalse(config.isInQuietPeriod(at: date(minute: 2, hour: 13)))
        XCTAssertFalse(config.isInQuietPeriod(at: date(minute: 57)))
        XCTAssertFalse(config.isInQuietPeriod(at: date(minute: 30)))
    }

    func testQuietPeriodCanBeDisabled() {
        var config = AppConfig()
        config.quietPeriodEnabled = false
        XCTAssertFalse(config.isInQuietPeriod(at: date(minute: 58)))
    }

    /// 不跨小时的时段
    func testNonWrappingQuietPeriod() {
        var config = AppConfig()
        config.quietPeriodStartMinute = 10
        config.quietPeriodEndMinute = 20
        XCTAssertTrue(config.isInQuietPeriod(at: date(minute: 10)))
        XCTAssertTrue(config.isInQuietPeriod(at: date(minute: 15)))
        XCTAssertTrue(config.isInQuietPeriod(at: date(minute: 20)))
        XCTAssertFalse(config.isInQuietPeriod(at: date(minute: 9)))
        XCTAssertFalse(config.isInQuietPeriod(at: date(minute: 21)))
        // 跨小时的判断不应误伤
        XCTAssertFalse(config.isInQuietPeriod(at: date(minute: 0)))
    }

    /// 起始 = 结束 → 只在该分钟生效
    func testSingleMinuteQuietPeriod() {
        var config = AppConfig()
        config.quietPeriodStartMinute = 30
        config.quietPeriodEndMinute = 30
        XCTAssertTrue(config.isInQuietPeriod(at: date(minute: 30)))
        XCTAssertFalse(config.isInQuietPeriod(at: date(minute: 31)))
    }
}

/// 房间号解析的单元测试。
final class RoomIdParsingTests: XCTestCase {

    func testPlainRoomId() {
        XCTAssertEqual(RoomMonitor.normalizeRoomId("594307165114"), "594307165114")
    }

    func testFullURL() {
        XCTAssertEqual(
            RoomMonitor.normalizeRoomId("https://live.douyin.com/594307165114"),
            "594307165114"
        )
    }

    func testURLWithQuery() {
        XCTAssertEqual(
            RoomMonitor.normalizeRoomId("https://live.douyin.com/594307165114?enter_from_merge=1"),
            "594307165114"
        )
    }

    func testShortRoomId() {
        XCTAssertEqual(RoomMonitor.normalizeRoomId("123456"), "123456")
    }

    func testInvalidInput() {
        XCTAssertNil(RoomMonitor.normalizeRoomId(""))
        XCTAssertNil(RoomMonitor.normalizeRoomId("   "))
        XCTAssertNil(RoomMonitor.normalizeRoomId("https://example.com/abc"))
    }

    func testRejectsLookalikeDomainsAndNonWebSchemes() {
        XCTAssertNil(RoomMonitor.normalizeRoomId("https://evil-douyin.com/123456"))
        XCTAssertNil(RoomMonitor.normalizeRoomId("https://live.douyin.com.evil.example/123456"))
        XCTAssertNil(RoomMonitor.normalizeRoomId("file://live.douyin.com/123456"))
    }

    func testWhitespaceTrimmed() {
        XCTAssertEqual(RoomMonitor.normalizeRoomId("  594307165114  "), "594307165114")
    }
}

/// 配置向后兼容的单元测试。
final class ConfigCompatibilityTests: XCTestCase {

    /// v1 配置（没有新增字段）必须能正常读出
    func testLegacyConfigDecodesWithDefaults() throws {
        let legacy = """
        {
          "activeRoomId": "594307165114",
          "allowDegradedMode": true,
          "cooldownSeconds": 120,
          "rooms": [
            {
              "enabled": true,
              "roomId": "594307165114",
              "targets": [{ "nickname": "阿岩" }],
              "title": "珑音阁"
            }
          ],
          "version": 1
        }
        """
        let data = Data(legacy.utf8)
        let config = try JSONDecoder().decode(AppConfig.self, from: data)

        XCTAssertEqual(config.activeRoomId, "594307165114")
        XCTAssertEqual(config.rooms.count, 1)
        XCTAssertEqual(config.rooms[0].targets[0].nickname, "阿岩")
        // 新字段应有默认值
        XCTAssertFalse(config.muted)
        XCTAssertFalse(config.autoUnmuteEnabled)
        XCTAssertTrue(config.quietPeriodEnabled)
        XCTAssertEqual(config.quietPeriodStartMinute, 58)
        XCTAssertEqual(config.quietPeriodEndMinute, 1)
        XCTAssertTrue(config.collapsedSections.isEmpty)
    }

    /// 折叠状态可以持久化并恢复
    func testCollapsedSectionsRoundTrip() throws {
        var config = AppConfig()
        config = config.withCollapsed(.seats, collapsed: true)
        config = config.withCollapsed(.events, collapsed: true)

        let data = try JSONEncoder().encode(config)
        let restored = try JSONDecoder().decode(AppConfig.self, from: data)

        XCTAssertTrue(restored.isCollapsed(.seats))
        XCTAssertTrue(restored.isCollapsed(.events))
        XCTAssertFalse(restored.isCollapsed(.subtitles))
    }
}

/// 配置持久化的单元测试。
final class ConfigPersistenceTests: XCTestCase {

    private func makeStore() -> (ConfigStore, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MicWatchTest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (ConfigStore(fileURL: dir.appendingPathComponent("config.json")), dir)
    }

    /// 保存后再读回，新增字段必须都在
    func testSaveAndReloadPreservesAllFields() throws {
        let (store, dir) = makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        var config = AppConfig()
        config.muted = true
        config.quietPeriodEnabled = false
        config.quietPeriodStartMinute = 30
        config.quietPeriodEndMinute = 45
        config = config.withCollapsed(.seats, collapsed: true)
        config.rooms = [RoomConfig(roomId: "123456", title: "测试房")]

        try store.save(config)
        let reloaded = try store.load()

        XCTAssertTrue(reloaded.muted)
        XCTAssertFalse(reloaded.quietPeriodEnabled)
        XCTAssertEqual(reloaded.quietPeriodStartMinute, 30)
        XCTAssertEqual(reloaded.quietPeriodEndMinute, 45)
        XCTAssertTrue(reloaded.isCollapsed(.seats))
        XCTAssertEqual(reloaded.rooms.count, 1)
        XCTAssertEqual(reloaded.rooms[0].title, "测试房")
    }

    /// 折叠状态切换
    func testCollapsedToggle() {
        var config = AppConfig()
        XCTAssertFalse(config.isCollapsed(.seats))
        config = config.withCollapsed(.seats, collapsed: true)
        XCTAssertTrue(config.isCollapsed(.seats))
        config = config.withCollapsed(.seats, collapsed: false)
        XCTAssertFalse(config.isCollapsed(.seats))
    }
}
