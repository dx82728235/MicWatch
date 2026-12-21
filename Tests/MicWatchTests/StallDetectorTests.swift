import XCTest
@testable import MicWatch

/// 卡死判定器的单元测试。
///
/// 这个判定器是「每隔几分钟卡住、没有声音、字幕不动」的自愈入口，
/// 判据必须**既不漏报也不误报**：
/// - 漏报 → 用户还得手动刷新（等于没修）
/// - 误报 → 房间一安静就重载，把抖音刷爆
///
/// 所以每条规则都要同时验证「该报时报」和「不该报时不报」。
final class StallDetectorTests: XCTestCase {

    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// 健康的页面快照：上游有响应、媒体在推进、字幕容器存在。
    private func healthy(upstreamCount: Int = 10, mediaTime: Double = 100, seats: Int = 5,
                         requestCount: Int? = nil) -> PageHealth {
        PageHealth(
            visibilityState: "visible",
            isHidden: false,
            micSeatCount: seats,
            hasSubtitleContainer: true,
            subtitleRowCount: 3,
            mediaCount: 1,
            mediaPaused: false,
            mediaEnded: false,
            mediaCurrentTime: mediaTime,
            mediaReadyState: 4,
            upstreamAgeSeconds: 2,
            upstreamSuccessCount: upstreamCount,
            upstreamFailureCount: 0,
            upstreamRequestCount: requestCount ?? upstreamCount,
            mainThreadBeats: 600,
            workerBeats: 600,
            url: "https://live.douyin.com/594307165114"
        )
    }

    // MARK: - 健康态

    func testHealthyPageNeverReportsStall() {
        var detector = StallDetector()
        for step in 0..<120 {
            let now = t0.addingTimeInterval(Double(step) * 5)
            let reason = detector.ingest(now: now, health: healthy(upstreamCount: 10 + step, mediaTime: 100 + Double(step) * 5))
            XCTAssertNil(reason, "第 \(step) 次采样不应判定卡死")
        }
    }

    // MARK: - 上游消息通道断流

    func testUpstreamStallDetectedAfterTimeout() {
        var detector = StallDetector()
        detector.thresholds.upstreamTimeout = 45
        // 先建立「上游正常」的前置证据
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10))
        // 之后上游计数不再增长
        var reason: StallReason?
        for step in 1...20 {
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: healthy(upstreamCount: 10))
        }
        XCTAssertEqual(reason, .upstreamStalled)
    }

    func testUpstreamStallNotReportedBeforeTimeout() {
        var detector = StallDetector()
        detector.thresholds.upstreamTimeout = 45
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10))
        let reason = detector.ingest(now: t0.addingTimeInterval(20), health: healthy(upstreamCount: 10))
        XCTAssertNil(reason, "20 秒还没到 45 秒阈值，不应判定")
    }

    /// 实测抖音的 im/fetch 是 60 秒长轮询。
    /// 阈值必须大于一个轮询周期，否则正常房间也会被判成断流。
    func testUpstreamLongPollCadenceDoesNotFalseAlarm() {
        var detector = StallDetector()
        var reason: StallReason?
        // 连续 8 分钟，每 60 秒才来一次成功响应
        for step in 0...8 {
            reason = detector.ingest(
                now: t0.addingTimeInterval(Double(step) * 60),
                health: healthy(upstreamCount: 10 + step, mediaTime: 100 + Double(step) * 60)
            )
            XCTAssertNil(reason, "第 \(step) 分钟：长轮询正常返回，不应判定断流")
        }
    }

    /// 阈值要跟着实测轮询周期自适应：周期变长时判定阈值同步放宽。
    func testUpstreamTimeoutAdaptsToObservedInterval() {
        var detector = StallDetector()
        detector.thresholds.upstreamTimeout = 60
        // 观测到 60 秒一次的请求节奏
        for step in 0...3 {
            _ = detector.ingest(
                now: t0.addingTimeInterval(Double(step) * 60),
                health: healthy(upstreamCount: 10 + step, mediaTime: 100 + Double(step) * 60)
            )
        }
        // 之后上游既不请求也不响应：阈值 = max(60, 60 × 2) = 120 秒
        var reason: StallReason?
        for step in 4...30 {
            reason = detector.ingest(
                now: t0.addingTimeInterval(Double(step) * 60),
                health: healthy(upstreamCount: 13, mediaTime: 100 + Double(step) * 60, requestCount: 13)
            )
            if reason != nil { break }
        }
        XCTAssertEqual(reason, .upstreamStalled)
    }

    /// 冻结现场的实测特征：页面连请求都不发了，但自身定时器还正常跑着。
    func testUpstreamSilenceDetectedWhenNoRequestsNorResponses() {
        var detector = StallDetector()
        detector.thresholds.upstreamTimeout = 60
        // 正常期：请求与响应都在涨
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 4, mediaTime: 100, requestCount: 4))
        // 冻结期：upReq / upOk 都不再变化
        var reason: StallReason?
        for step in 1...30 {
            reason = detector.ingest(
                now: t0.addingTimeInterval(Double(step) * 10),
                health: healthy(upstreamCount: 4, mediaTime: 100 + Double(step) * 10, requestCount: 4)
            )
            if reason != nil { break }
        }
        XCTAssertEqual(reason, .upstreamStalled)
    }

    /// 上游钩子可能失效（页面换了实现），此时不能据此判定断流。
    func testUpstreamStallRequiresPriorSuccess() {
        var detector = StallDetector()
        var reason: StallReason?
        for step in 0..<30 {
            var health = healthy()
            health.upstreamSuccessCount = 0
            health.upstreamAgeSeconds = -1
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
        }
        XCTAssertNil(reason, "从未成功响应过 → 不判定上游断流")
    }

    /// 上游恢复后判定要撤销，不能一直报。
    func testUpstreamRecoveryClearsStall() {
        var detector = StallDetector()
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10))
        _ = detector.ingest(now: t0.addingTimeInterval(20), health: healthy(upstreamCount: 10))
        // 上游恢复
        let reason = detector.ingest(now: t0.addingTimeInterval(25), health: healthy(upstreamCount: 20))
        XCTAssertNil(reason)
    }

    // MARK: - 媒体停滞

    func testMediaStallDetectedWhenPositionFrozen() {
        var detector = StallDetector()
        // 先看到它在推进
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        _ = detector.ingest(now: t0.addingTimeInterval(5), health: healthy(upstreamCount: 11, mediaTime: 105))
        // 之后位置不再动
        var reason: StallReason?
        for step in 2...12 {
            reason = detector.ingest(
                now: t0.addingTimeInterval(Double(step) * 5),
                health: healthy(upstreamCount: 10 + step, mediaTime: 105)
            )
        }
        XCTAssertEqual(reason, .mediaStalled)
    }

    /// 页面刚起来、媒体还没起播时不能误报。
    func testMediaStallRequiresPriorAdvance() {
        var detector = StallDetector()
        var reason: StallReason?
        for step in 0..<30 {
            reason = detector.ingest(
                now: t0.addingTimeInterval(Double(step) * 5),
                health: healthy(upstreamCount: 10 + step, mediaTime: 0)
            )
        }
        XCTAssertNil(reason, "从未推进过 → 不判定媒体停滞")
    }

    /// 直播流断掉后音频元素会被「暂停」—— 这正是实测冻结现场的特征。
    func testPausedMediaIsStallAfterTimeout() {
        var detector = StallDetector()
        detector.thresholds.mediaPausedTimeout = 30
        // 先看到它在推进
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        _ = detector.ingest(now: t0.addingTimeInterval(5), health: healthy(upstreamCount: 11, mediaTime: 105))
        // 之后被暂停且位置不动
        var reason: StallReason?
        for step in 2...12 {
            var health = healthy(upstreamCount: 10 + step, mediaTime: 105)
            health.mediaPaused = true
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
            if reason != nil { break }
        }
        XCTAssertEqual(reason, .mediaPaused)
    }

    /// 页面刚起来、媒体还没起播时不能误报（从未推进过）。
    func testPausedMediaBeforeFirstAdvanceIsNotStall() {
        var detector = StallDetector()
        detector.thresholds.mediaPausedTimeout = 30
        var reason: StallReason?
        for step in 0..<30 {
            var health = healthy(upstreamCount: 10 + step, mediaTime: 0)
            health.mediaPaused = true
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
            if reason != nil { break }
        }
        XCTAssertNil(reason, "从未推进过 → 不判定媒体暂停")
    }

    /// 直播流播完（主播下播 / 断流）同样按媒体异常处理。
    ///
    /// 两者在 DOM 上无法区分。代价可控：重载后新页面的媒体从未推进过，
    /// 不会反复触发。
    func testEndedMediaIsStallAfterTimeout() {
        var detector = StallDetector()
        detector.thresholds.mediaPausedTimeout = 30
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        _ = detector.ingest(now: t0.addingTimeInterval(5), health: healthy(upstreamCount: 11, mediaTime: 105))
        var reason: StallReason?
        for step in 2...12 {
            var health = healthy(upstreamCount: 10 + step, mediaTime: 105)
            health.mediaEnded = true
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
            if reason != nil { break }
        }
        XCTAssertEqual(reason, .mediaPaused)
    }

    /// 媒体元素整个消失 = 播放器被卸了。
    func testMediaGoneDetectedAfterTimeout() {
        var detector = StallDetector()
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        _ = detector.ingest(now: t0.addingTimeInterval(5), health: healthy(upstreamCount: 11, mediaTime: 105))
        var reason: StallReason?
        for step in 2...12 {
            var health = healthy(upstreamCount: 10 + step, mediaTime: 105)
            health.mediaCount = 0
            health.mediaCurrentTime = -1
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
        }
        XCTAssertEqual(reason, .mediaGone)
    }

    // MARK: - 字幕静默

    /// 上游还在有数据、麦上有人，却长时间没有字幕 → 字幕管道废了。
    func testSubtitleSilentDetected() {
        var detector = StallDetector()
        detector.thresholds.subtitleMissingTimeout = 60
        // 先出现字幕容器
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        // 之后字幕容器消失，但上游仍在增长、麦上有人
        var reason: StallReason?
        for step in 1...20 {
            var health = healthy(upstreamCount: 10 + step, mediaTime: 100 + Double(step) * 5)
            health.hasSubtitleContainer = false
            health.subtitleRowCount = 0
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
        }
        XCTAssertEqual(reason, .subtitleSilent)
    }

    /// 麦上没人时字幕容器本就不该存在，不能误报。
    func testSubtitleSilentNotReportedWhenNobodyOnMic() {
        var detector = StallDetector()
        detector.thresholds.subtitleMissingTimeout = 60
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100, seats: 0))
        var reason: StallReason?
        for step in 1...20 {
            var health = healthy(upstreamCount: 10 + step, mediaTime: 100 + Double(step) * 5, seats: 0)
            health.hasSubtitleContainer = false
            health.subtitleRowCount = 0
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
        }
        XCTAssertNil(reason, "麦上没人 → 字幕容器消失是正常状态")
    }

    /// 字幕容器消失超过阈值即判定管道失效。
    ///
    /// 注意：房间长时间安静时容器也会消失，这个场景同样会触发重载 ——
    /// 无法只靠 DOM 区分「管道断了」与「没人说话」。
    /// 代价由自动重载的指数退避兜住（最坏 15 分钟一次）。
    func testSubtitleSilentFiresAfterContainerMissingTimeout() {
        var detector = StallDetector()
        detector.thresholds.subtitleMissingTimeout = 60
        detector.thresholds.subtitleRecentWindow = 120
        // 容器出现过一次（房间刚有人说过话）
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        var reason: StallReason?
        for step in 1...120 {
            var health = healthy(upstreamCount: 10 + step, mediaTime: 100 + Double(step) * 5)
            health.hasSubtitleContainer = false
            health.subtitleRowCount = 0
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
            if reason != nil { break }
        }
        XCTAssertEqual(reason, .subtitleSilent)
    }

    /// 容器消失的判定必须等够时间，不能一消失就报。
    func testSubtitleSilentNotReportedImmediatelyAfterContainerDisappears() {
        var detector = StallDetector()
        detector.thresholds.subtitleMissingTimeout = 60
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        var health = healthy(upstreamCount: 11, mediaTime: 105)
        health.hasSubtitleContainer = false
        health.subtitleRowCount = 0
        let reason = detector.ingest(now: t0.addingTimeInterval(10), health: health)
        XCTAssertNil(reason, "容器才消失 10 秒，不应判定")
    }

    /// 上游都断了就不用再报字幕静默（上游断流更准确）。
    func testSubtitleSilentSuppressedWhenUpstreamDead() {
        var detector = StallDetector()
        detector.thresholds.upstreamTimeout = 45
        detector.thresholds.subtitleMissingTimeout = 60
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        var reason: StallReason?
        for step in 1...20 {
            var health = healthy(upstreamCount: 10, mediaTime: 100 + Double(step) * 5)
            health.hasSubtitleContainer = false
            health.subtitleRowCount = 0
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
        }
        XCTAssertEqual(reason, .upstreamStalled, "上游断流应优先于字幕静默")
    }

    // MARK: - 重置

    /// 页面重载后所有前置证据必须清空，否则新页面的预热期会被误判。
    func testResetClearsEvidence() {
        var detector = StallDetector()
        _ = detector.ingest(now: t0, health: healthy(upstreamCount: 10, mediaTime: 100))
        detector.reset()
        var reason: StallReason?
        for step in 0..<30 {
            var health = healthy(upstreamCount: 0)
            health.upstreamAgeSeconds = -1
            reason = detector.ingest(now: t0.addingTimeInterval(Double(step) * 5), health: health)
        }
        XCTAssertNil(reason, "重置后不应残留任何判定依据")
    }

    // MARK: - 快照解析

    func testHealthParsesFromDictionary() {
        let health = PageHealth(dictionary: [
            "vis": "hidden",
            "hid": 1,
            "seats": 9,
            "hasSub": 1,
            "subRows": 4,
            "mCount": 2,
            "mPaused": 0,
            "mEnded": 0,
            "mCt": 12.5,
            "mReady": 3,
            "upAge": 7,
            "upOk": 42,
            "upFail": 1,
            "beats": 120,
            "wBeats": 300,
            "href": "https://live.douyin.com/1"
        ])
        XCTAssertEqual(health.visibilityState, "hidden")
        XCTAssertTrue(health.isHidden)
        XCTAssertEqual(health.micSeatCount, 9)
        XCTAssertTrue(health.hasSubtitleContainer)
        XCTAssertEqual(health.subtitleRowCount, 4)
        XCTAssertEqual(health.mediaCount, 2)
        XCTAssertFalse(health.mediaPaused)
        XCTAssertEqual(health.mediaCurrentTime, 12.5)
        XCTAssertEqual(health.upstreamAgeSeconds, 7)
        XCTAssertEqual(health.upstreamSuccessCount, 42)
        XCTAssertEqual(health.mainThreadBeats, 120)
        XCTAssertEqual(health.workerBeats, 300)
    }

    /// JS 的数字可能被解成 Int 而不是 Double，两种都要认。
    func testHealthParsesIntegerMediaTime() {
        let health = PageHealth(dictionary: ["mCt": 7])
        XCTAssertEqual(health.mediaCurrentTime, 7.0)
    }
}
