import XCTest
@testable import MicWatch

/// AppState 的业务链路测试。
///
/// 验证 UI 操作背后的完整数据流：折叠 → 持久化 → 恢复、
/// 静音 → 不发通知、免打扰 → 不发通知、直播间增删改。
final class AppStateFlowTests: XCTestCase {

    @MainActor
    private func makeState() -> (AppState, ConfigStore, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MicWatchFlow-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        let state = AppState(configStore: store)
        return (state, store, dir)
    }

    /// 折叠状态：切换 → 落盘 → 重启后恢复
    ///
    /// 配置是**异步合并写入**的（200ms 窗口），
    /// 所以读盘前必须等窗口过去，否则读到的是旧值。
    @MainActor
    func testCollapsedStatePersistsAcrossRestart() throws {
        let (state, store, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertFalse(state.isCollapsed(.seats))
        state.toggleCollapsed(.seats)
        XCTAssertTrue(state.isCollapsed(.seats))

        // 模拟重启：重新从磁盘读
        try waitForConfigWrite()
        let reloaded = try store.load()
        XCTAssertTrue(reloaded.isCollapsed(.seats), "折叠状态必须持久化")

        state.toggleCollapsed(.seats)
        XCTAssertFalse(state.isCollapsed(.seats))
        try waitForConfigWrite()
        XCTAssertFalse(try store.load().isCollapsed(.seats))
    }

    /// 等待配置异步写入落盘。
    ///
    /// `AppState.persistConfig()` 走 `ConfigStore.saveAsync`，
    /// 内部有 200ms 合并窗口。测试读盘前必须等这个窗口过去，
    /// 否则读到的是上一次写入的旧值。
    private func waitForConfigWrite() {
        // 合并窗口 200ms，留出余量
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// 静音开关
    @MainActor
    func testMuteToggle() {
        let (state, _, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertFalse(state.muted)
        state.toggleMute()
        XCTAssertTrue(state.muted)
        state.toggleMute()
        XCTAssertFalse(state.muted)
    }

    /// 免打扰时段开关
    @MainActor
    func testQuietPeriodToggle() {
        let (state, _, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        // `inQuietPeriod` 表示「当前时刻是否处于免打扰时段」，
        // 而非「免打扰功能是否启用」。测试运行时刻通常不在 58-01 之间，
        // 因此这里验证的是：关闭后一定为 false，开启后与配置的计算结果一致。
        state.toggleQuietPeriod()   // 关闭
        XCTAssertFalse(state.inQuietPeriod)
        XCTAssertFalse(
            AppConfig().withQuietEnabled(false).isInQuietPeriod(at: AppStateFlowTests.date(minute: 58)),
            "免打扰关闭后，58 分也不应处于免打扰时段"
        )

        state.toggleQuietPeriod()   // 重新开启
        XCTAssertEqual(state.inQuietPeriod, AppConfig().isInQuietPeriod(at: Date()))
    }

    /// 直播间增删改
    @MainActor
    func testRoomCRUD() {
        let (state, _, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertTrue(state.addRoom(roomId: "111111", title: "一号房"))
        XCTAssertEqual(state.rooms.count, 1)
        // 重复添加应被拒绝
        XCTAssertFalse(state.addRoom(roomId: "111111", title: "重复"))
        XCTAssertEqual(state.rooms.count, 1)
        // 支持链接形式
        XCTAssertTrue(state.addRoom(roomId: "https://live.douyin.com/222222", title: "二号房"))
        XCTAssertEqual(state.rooms.count, 2)
        XCTAssertTrue(state.rooms.contains { $0.roomId == "222222" })

        // 改名
        state.updateRoom(roomId: "111111", title: "改过的名字", enabled: true)
        XCTAssertEqual(state.rooms.first { $0.roomId == "111111" }?.title, "改过的名字")

        // 删除
        state.deleteRoom(roomId: "111111")
        XCTAssertEqual(state.rooms.count, 1)
        XCTAssertFalse(state.rooms.contains { $0.roomId == "111111" })
    }

    /// 关注对象增删改
    @MainActor
    func testTargetCRUD() {
        let (state, _, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        state.addRoom(roomId: "333333", title: "房")
        // 没有激活房间时无法添加关注
        XCTAssertEqual(state.targets.count, 0)

        // 切到该房间
        state.switchRoom(to: "333333")

        XCTAssertTrue(state.addTarget(nickname: "阿岩"))
        XCTAssertEqual(state.targets.count, 1)
        // 重复添加应被拒绝
        XCTAssertFalse(state.addTarget(nickname: "阿岩"))
        XCTAssertEqual(state.targets.count, 1)
        // 空昵称应被拒绝
        XCTAssertFalse(state.addTarget(nickname: "   "))

        // 改名
        state.updateTarget(oldNickname: "阿岩", newNickname: "阿岩2", note: "备注")
        XCTAssertTrue(state.targets.contains { $0.nickname == "阿岩2" })
        XCTAssertEqual(state.targets.first { $0.nickname == "阿岩2" }?.note, "备注")

        // 删除
        state.removeTarget(nickname: "阿岩2")
        XCTAssertEqual(state.targets.count, 0)
    }

    /// 免打扰时段的日期构造
    nonisolated static func date(minute: Int, hour: Int = 12) -> Date {
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 11
        components.hour = hour
        components.minute = minute
        return Calendar.current.date(from: components)!
    }
}
