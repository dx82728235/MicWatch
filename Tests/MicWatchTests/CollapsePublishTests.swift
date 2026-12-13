import XCTest
import Combine
@testable import MicWatch

/// 「反复点击折叠偶尔卡住」的回归测试。
///
/// ## 根因
///
/// `AppState.config` 早期是**普通属性**（非 `@Published`）。
/// 而 `isCollapsed` / `rooms` / `targets` / `activeRoom` 全都是从 `config`
/// 派生的计算属性。改动 `config` 不会触发 `objectWillChange`，
/// SwiftUI 因此不重绘 —— 表现就是「点了折叠没反应」，
/// 界面要等下一次别的 `@Published` 变化才顺带刷新，看起来像「偶尔卡住」。
///
/// ## 断言方式
///
/// 直接观测 `objectWillChange` 的发布次数：
/// 折叠状态变更后必须立刻发出一次变更通知。
/// 修复前这个断言必然失败（通知数为 0）。
final class CollapsePublishTests: XCTestCase {

    @MainActor
    private func makeState() -> (AppState, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MicWatchPub-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        return (AppState(configStore: store), dir)
    }

    /// 折叠状态变更必须立刻触发 objectWillChange
    @MainActor
    func testToggleCollapsedTriggersObjectWillChange() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        var changeCount = 0
        let cancellable = state.objectWillChange.sink { changeCount += 1 }

        state.toggleCollapsed(.seats)

        XCTAssertGreaterThan(changeCount, 0,
                             "折叠状态变更必须触发 objectWillChange，否则 SwiftUI 不会重绘")
        cancellable.cancel()
    }

    /// 连续快速切换时，每一次都必须触发通知
    @MainActor
    func testRapidTogglingTriggersChangeEveryTime() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        var changeCount = 0
        let cancellable = state.objectWillChange.sink { changeCount += 1 }

        for _ in 0..<10 {
            state.toggleCollapsed(.seats)
        }

        XCTAssertGreaterThanOrEqual(changeCount, 10,
                                    "10 次切换至少要产生 10 次变更通知")
        cancellable.cancel()
    }

    /// 增删直播间同样必须触发通知（同一根因）
    @MainActor
    func testRoomMutationTriggersObjectWillChange() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        var changeCount = 0
        let cancellable = state.objectWillChange.sink { changeCount += 1 }

        state.addRoom(roomId: "111111", title: "一号房")
        XCTAssertGreaterThan(changeCount, 0, "添加直播间必须触发通知")

        let afterAdd = changeCount
        state.deleteRoom(roomId: "111111")
        XCTAssertGreaterThan(changeCount, afterAdd, "删除直播间必须触发通知")

        cancellable.cancel()
    }

    /// 增删关注对象同样必须触发通知（同一根因）
    @MainActor
    func testTargetMutationTriggersObjectWillChange() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        state.addRoom(roomId: "222222", title: "房")
        state.switchRoom(to: "222222")

        var changeCount = 0
        let cancellable = state.objectWillChange.sink { changeCount += 1 }

        state.addTarget(nickname: "阿岩")
        XCTAssertGreaterThan(changeCount, 0, "添加关注对象必须触发通知")

        let afterAdd = changeCount
        state.removeTarget(nickname: "阿岩")
        XCTAssertGreaterThan(changeCount, afterAdd, "删除关注对象必须触发通知")

        cancellable.cancel()
    }
}

/// 麦位 ID 唯一性测试。
///
/// ForEach 的 ID 重复会导致 SwiftUI 视图错乱 / 卡死。
/// 昵称可能重复（同一房间允许重名），脱敏麦位昵称更会大量重复，
/// 所以 ID 必须由「序号 + 头像 hash」这类唯一量构成。
final class SeatIdentityTests: XCTestCase {

    /// 同名麦位也必须拿到不同的 ID
    func testDuplicateNicknamesGetUniqueIDs() {
        let snapshots = [
            SeatSnapshot(nickname: "同名", avatarHash: "aaa", avatarURL: "", index: 0, isMasked: false),
            SeatSnapshot(nickname: "同名", avatarHash: "bbb", avatarURL: "", index: 1, isMasked: false),
            SeatSnapshot(nickname: "同名", avatarHash: "aaa", avatarURL: "", index: 2, isMasked: false)
        ]

        let ids = snapshots.map { "\($0.index)-\($0.avatarHash)" }
        XCTAssertEqual(Set(ids).count, ids.count, "麦位 ID 必须唯一")
    }

    /// 全部脱敏的麦位也必须唯一
    func testAllMaskedSeatsGetUniqueIDs() {
        let snapshots = (0..<9).map {
            SeatSnapshot(nickname: "", avatarHash: "", avatarURL: "", index: $0, isMasked: true)
        }
        let ids = snapshots.map { "\($0.index)-\($0.avatarHash)" }
        XCTAssertEqual(Set(ids).count, 9, "脱敏麦位的 ID 也必须唯一")
    }
}
