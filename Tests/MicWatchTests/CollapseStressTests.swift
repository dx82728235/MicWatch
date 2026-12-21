import XCTest
@testable import MicWatch

/// 反复切换折叠的压力测试。
///
/// 用户反馈「反复点击麦上的人折叠，偶尔会卡住」。
/// 这里模拟高频点击：连续切换 200 次，
/// 断言 (1) 每次都触发重绘通知、(2) 主线程没有明显阻塞、
/// (3) 最终状态与切换次数一致。
final class CollapseStressTests: XCTestCase {

    @MainActor
    private func makeState() -> (AppState, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("MicWatchStress-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = ConfigStore(fileURL: dir.appendingPathComponent("config.json"))
        return (AppState(configStore: store), dir)
    }

    /// 连续 200 次切换：每次都要触发通知，最终状态要正确
    @MainActor
    func testRapidTogglingStaysResponsive() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        var changeCount = 0
        let cancellable = state.objectWillChange.sink { changeCount += 1 }

        let start = Date()
        let iterations = 200
        for _ in 0..<iterations {
            state.toggleCollapsed(.seats)
        }
        let elapsed = Date().timeIntervalSince(start)

        // 每次切换都要触发重绘 —— 否则界面不会更新，用户感觉就是「卡住」
        XCTAssertGreaterThanOrEqual(changeCount, iterations,
                                    "每次切换都必须触发重绘通知")

        // 200 次切换不应该耗时超过 2 秒（单次约 10ms 以内）
        XCTAssertLessThan(elapsed, 2.0,
                          "200 次切换耗时 \(elapsed)s，主线程被阻塞了")

        // 偶数次切换后回到初始状态
        XCTAssertFalse(state.isCollapsed(.seats))

        cancellable.cancel()
    }

    /// 四个区块交替切换也要保持一致
    @MainActor
    func testAlternatingSectionsStayConsistent() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        for _ in 0..<50 {
            for section in PanelSection.allCases {
                state.toggleCollapsed(section)
            }
        }

        // 50 轮 × 4 个区块 = 200 次切换，每个区块都是偶数次 → 全部展开
        for section in PanelSection.allCases {
            XCTAssertFalse(state.isCollapsed(section),
                           "\(section.rawValue) 切换偶数次后应恢复展开")
        }
    }

    /// 切换过程中的中间状态必须可读且一致
    @MainActor
    func testCollapsedStateIsConsistentDuringToggling() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        for i in 0..<50 {
            state.toggleCollapsed(.seats)
            // 每次读到的状态必须与切换次数一致（奇数次=折叠，偶数次=展开）
            let expected = (i + 1) % 2 == 1
            XCTAssertEqual(state.isCollapsed(.seats), expected,
                           "第 \(i + 1) 次切换后的状态不一致")
        }
    }

    @MainActor
    func testMergedRoomSectionKeepsLegacyCollapseKeysInSync() {
        let (state, dir) = makeState()
        defer { try? FileManager.default.removeItem(at: dir) }

        for _ in 0..<257 {
            state.toggleRoomConversationCollapsed()
            XCTAssertEqual(state.isCollapsed(.subtitles), state.isCollapsed(.seats))
            XCTAssertEqual(state.isRoomConversationCollapsed, state.isCollapsed(.seats))
        }
    }
}
