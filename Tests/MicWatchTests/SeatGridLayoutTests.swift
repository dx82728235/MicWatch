import XCTest
import SwiftUI
@testable import MicWatch

final class SeatGridLayoutTests: XCTestCase {
    private func seat(_ index: Int, _ name: String, masked: Bool = false, url: String = "") -> AppState.SeatInfo {
        AppState.SeatInfo(id: String(index), nickname: name, avatarHash: "", avatarURL: url,
                          index: index, isSpeaking: index == 0, isFollowed: false, isMasked: masked)
    }

    private func entry(_ name: String) -> AppState.FeedEntry {
        AppState.FeedEntry(id: 1, nickname: name, body: "你好", isCurrent: true, isTarget: false)
    }

    func testEverySeatOccursExactlyOnceAndRowsFit() {
        let width = SeatGridView.cellWidth, spacing = SeatGridView.spacing
        XCTAssertGreaterThan(width, 0)
        XCTAssertLessThanOrEqual(4 * width + 3 * spacing, Theme.panelWidth - 28)
        for n in 0...32 {
            let seats = (0..<n).map { seat($0, "麦位\($0)") }
            for index in 0...n {
                let room = RoomConversationView(seats: seats, entries: [entry("麦位\(index)")], available: true)
                let rows = SeatGridView(seats: room.grid, available: true).rows
                XCTAssertEqual(room.mainSeat, seats.first)
                XCTAssertEqual([room.mainSeat].compactMap { $0 } + rows.flatMap { $0 }, seats)
                XCTAssertEqual(rows.count, (room.grid.count + 3) / 4)
                XCTAssertTrue(rows.dropLast().allSatisfy { $0.count == 4 })
                XCTAssertTrue(rows.allSatisfy { (1...4).contains($0.count) })
            }
        }
    }

    func testOnlyRoomOrderCanChangeMainSeat() {
        let seats = [seat(7, "**", masked: true), seat(4, "同名"), seat(2, "同名"), seat(9, "小满")]
        for offset in seats.indices {
            let order = Array(seats[offset...]) + seats.prefix(offset)
            for entries in [[], [entry("同名")], [entry("小满")], [entry("未上麦")]] {
                let room = RoomConversationView(seats: order, entries: entries, available: true)
                XCTAssertEqual(room.mainSeat, order.first)
                XCTAssertEqual(room.grid, Array(order.dropFirst()))
            }
        }
    }

    @MainActor func testSubtitleHeightAtPanelWidthIsStable() {
        let samples = [seat(0, "主麦"), seat(1, "小满")]
        let lines = (0..<4).map { i in
            AppState.FeedEntry(id: i, nickname: "一段很长的昵称🎤", body: String(repeating: "正在逐字修订的字幕", count: 30),
                               isCurrent: i == 3, isTarget: false)
        }
        for available in [true, false] {
            for count in 0...lines.count {
                for n in 0...samples.count {
                    let view = RoomConversationView(seats: Array(samples.prefix(n)), entries: Array(lines.prefix(count)),
                                                    available: available)
                    let host = NSHostingView(rootView: view.frame(width: Theme.panelWidth))
                    let height = host.fittingSize.height
                    if n <= 1 {
                        XCTAssertEqual(height, 114 + 10, accuracy: 0.5, "含卡片底部 10 pt 外边距")
                    } else {
                        let silent = RoomConversationView(seats: samples, entries: [], available: true)
                        let reference = NSHostingView(rootView: silent.frame(width: Theme.panelWidth))
                        XCTAssertEqual(height, reference.fittingSize.height, accuracy: 0.5)
                    }
                }
            }
        }
    }

    @MainActor func testAvatarRequestsCoalesceCacheAndRetry() async throws {
        let url = try XCTUnwrap(URL(string: "https://example.invalid/avatar"))
        var calls = 0
        let loader = AvatarLoader { _ in
            calls += 1
            await Task.yield()
            return calls == 1 ? nil : NSImage(size: NSSize(width: 2, height: 2))
        }
        let first = await loader.image(for: url)
        XCTAssertNil(first)
        let tasks = (1...24).map { _ in Task { await loader.image(for: url) } }
        for task in tasks {
            let image = await task.value
            XCTAssertNotNil(image)
        }
        let cached = await loader.image(for: url)
        XCTAssertNotNil(cached)
        XCTAssertEqual(calls, 2)
    }

    func testSubtitlesAppendBelowAndReviseInPlace() {
        let seats = [seat(0, "主麦"), seat(1, "小满")]
        var feed: [AppState.FeedEntry] = []
        for id in [31, 18, 7, 100, 6, 3] {
            let previous = feed.last?.id
            feed.append(AppState.FeedEntry(id: id, nickname: "小满", body: "新句", isCurrent: true, isTarget: true))
            for revision in 0..<10 {
                feed[feed.count - 1] = AppState.FeedEntry(id: id, nickname: "小满", body: "修订\(revision)",
                                                         isCurrent: true, isTarget: true)
                let room = RoomConversationView(seats: seats, entries: feed, available: true)
                XCTAssertEqual(room.visibleEntries.map(\.id), [previous, id].compactMap { $0 })
                XCTAssertEqual(room.visibleEntries.last?.body, "修订\(revision)")
                XCTAssertEqual(room.mainSeat?.nickname, "主麦")
                XCTAssertEqual(room.grid.first?.nickname, "小满")
            }
        }
    }
}
