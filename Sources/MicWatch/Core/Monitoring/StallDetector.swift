import Foundation

/// 页面健康快照。
///
/// 由注入脚本在每次心跳时上报（`beat` 消息的 `h` 字段）。
/// 这里只放**事实**，不做任何判定 —— 判定全部在 `StallDetector` 里，
/// 这样判定逻辑可以脱离浏览器单测。
struct PageHealth: Equatable {
    /// `document.visibilityState`：`visible` / `hidden`
    var visibilityState: String = ""
    /// `document.hidden`
    var isHidden: Bool = false
    /// 麦位元素数量
    var micSeatCount: Int = 0
    /// 字幕容器是否还在 DOM 里
    var hasSubtitleContainer: Bool = false
    /// 字幕容器当前的行数
    var subtitleRowCount: Int = 0
    /// 媒体元素（video/audio）数量
    var mediaCount: Int = 0
    /// 媒体是否处于暂停态
    var mediaPaused: Bool = true
    /// 媒体是否已播放结束
    var mediaEnded: Bool = false
    /// 媒体播放位置
    var mediaCurrentTime: Double = -1
    /// 媒体就绪状态
    var mediaReadyState: Int = -1
    /// 距上一次上游消息通道成功响应的秒数；-1 表示从未成功过
    var upstreamAgeSeconds: Int = -1
    /// 上游消息通道累计成功响应次数
    var upstreamSuccessCount: Int = 0
    /// 上游消息通道累计失败次数
    var upstreamFailureCount: Int = 0
    /// 上游消息通道累计请求次数
    var upstreamRequestCount: Int = 0
    /// 最近一次上游请求的耗时（毫秒）：长轮询的服务端挂起时长
    var upstreamLatencyMs: Int = 0
    /// 页面主线程定时器累计触发次数
    var mainThreadBeats: Int = 0
    /// Worker 定时器累计触发次数
    var workerBeats: Int = 0
    /// 页面当前地址
    var url: String = ""
}

// MARK: - 快照解析

extension PageHealth {
    /// 从注入脚本上报的字典构造。
    ///
    /// 放在扩展里是为了保留结构体的成员初始化器（测试要用）。
    init(dictionary: [String: Any]) {
        self.init()
        visibilityState = dictionary["vis"] as? String ?? ""
        isHidden = (dictionary["hid"] as? Int ?? 0) != 0
        micSeatCount = dictionary["seats"] as? Int ?? 0
        hasSubtitleContainer = (dictionary["hasSub"] as? Int ?? 0) != 0
        subtitleRowCount = dictionary["subRows"] as? Int ?? 0
        mediaCount = dictionary["mCount"] as? Int ?? 0
        mediaPaused = (dictionary["mPaused"] as? Int ?? 1) != 0
        mediaEnded = (dictionary["mEnded"] as? Int ?? 0) != 0
        mediaCurrentTime = PageHealth.doubleValue(dictionary["mCt"]) ?? -1
        mediaReadyState = dictionary["mReady"] as? Int ?? -1
        upstreamAgeSeconds = dictionary["upAge"] as? Int ?? -1
        upstreamSuccessCount = dictionary["upOk"] as? Int ?? 0
        upstreamFailureCount = dictionary["upFail"] as? Int ?? 0
        upstreamRequestCount = dictionary["upReq"] as? Int ?? 0
        upstreamLatencyMs = dictionary["upLat"] as? Int ?? 0
        mainThreadBeats = dictionary["beats"] as? Int ?? 0
        workerBeats = dictionary["wBeats"] as? Int ?? 0
        url = dictionary["href"] as? String ?? ""
    }

    /// JS 的数字会被解成 Int 或 Double，两种都要认。
    private static func doubleValue(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        return nil
    }
}

/// 判定出的卡死类型。
enum StallReason: String {
    /// 上游消息通道断流：`webcast/im/fetch` 长时间没有成功响应。
    /// 字幕、麦位、礼物全靠这条通道，它断了页面就是死的。
    case upstreamStalled = "upstreamStalled"
    /// 媒体卡死：元素还在播，但播放位置不推进（没有声音）。
    case mediaStalled = "mediaStalled"
    /// 媒体被暂停：直播流断掉后音频元素会被暂停而不是卡住。
    /// 实测冻结现场就是这一种 —— 只看「位置不动」会漏掉。
    case mediaPaused = "mediaPaused"
    /// 媒体消失：原本在播的媒体元素从 DOM 里没了。
    case mediaGone = "mediaGone"
    /// 字幕管道失效：上游仍然有数据、麦上有人，却长时间没有任何字幕。
    case subtitleSilent = "subtitleSilent"
}

/// 卡死判定器。
///
/// ## 为什么需要它
///
/// 页面自己的心跳在「卡住」时**依然是正常的**（实测冻结期间心跳每 5 秒一条），
/// 所以靠心跳判断页面死活的看门狗永远看不到这个问题 ——
/// 表现为「没有声音、字幕不动」，但没有任何报错。
///
/// 真正的判据是「页面还活着，但我们要的东西不来了」：
/// - 上游消息通道没有数据 → 字幕不可能更新
/// - 媒体在播但不推进 → 直播流死了，没有声音
/// - 媒体元素整个消失 → 播放器被卸了
/// - 上游有数据、麦上有人，却一直没有字幕 → 字幕管道废了
///
/// ## 设计约束
///
/// - **纯逻辑**：不读时钟、不碰 WebKit，时间由调用方注入 → 可单测
/// - **必须有前置证据**：没有见过上游成功响应、没见媒体推进过，就不判定，
///   否则页面刚加载的预热期会误报
/// - **不因「房间没人说话」误报**：字幕静默规则要求上游仍在有数据
struct StallDetector {
    /// 判定阈值。
    struct Thresholds {
        /// 上游消息通道多久既没有新请求、也没有新响应即判定断流。
        ///
        /// 实测抖音的 `webcast/im/fetch` 是**长轮询**：服务端把请求挂住，
        /// 成功响应间隔在 20～120 秒之间波动（房间越安静挂得越久）。
        /// 所以这个阈值只能当兜底，不能当主判据 —— 实测 45 秒与 180 秒都会误报。
        var upstreamTimeout: TimeInterval = 240
        /// 媒体在播放态下多久不推进即判定卡死
        var mediaStallTimeout: TimeInterval = 25
        /// 媒体从「在播」变成「暂停」多久即判定卡死
        ///
        /// 实测冻结现场就是这一种：直播流断掉后音频元素被暂停，
        /// 位置不再推进但 `paused` 变成 true —— 只查「位置不动」会漏掉它。
        var mediaPausedTimeout: TimeInterval = 30
        /// 字幕容器消失多久即判定字幕管道失效
        var subtitleMissingTimeout: TimeInterval = 120
        /// 字幕容器消失前，多久之内必须还在显示字幕。
        var subtitleRecentWindow: TimeInterval = 300
    }

    var thresholds = Thresholds()

    /// 最近一次健康快照，供日志与排查使用。
    private(set) var lastHealth: PageHealth?

    /// 上游最后一次有活动（发起请求或收到响应）的时刻。
    ///
    /// 外部用它判断「上一次重载到底有没有把上游救活」——
    /// 救活了就说明重载有效，不该继续退避。
    private(set) var lastUpstreamActivityAt: Date?

    // 上游通道
    private var lastUpstreamRequestCount = 0
    private var lastUpstreamSuccessCount = 0
    private var upstreamEverSucceeded = false
    /// 上游发起请求的间隔（取历史最大值）
    private var observedUpstreamRequestInterval: TimeInterval = 0
    private var lastUpstreamRequestAt: Date?

    // 媒体
    private var lastMediaTime: Double = -1
    private var mediaEverAdvanced = false
    private var mediaStalledSince: Date?
    private var mediaGoneSince: Date?
    /// 媒体从「在播」变成「暂停」的起始时刻
    private var mediaPausedSince: Date?

    // 字幕
    private var subtitleEverSeen = false
    private var lastSubtitleSeenAt: Date?
    /// 字幕容器从「有」变成「无」的时刻
    private var subtitleMissingSince: Date?

    /// 页面重载后调用，清空所有前置证据。
    mutating func reset() {
        lastHealth = nil
        lastUpstreamRequestCount = 0
        lastUpstreamSuccessCount = 0
        upstreamEverSucceeded = false
        lastUpstreamActivityAt = nil
        observedUpstreamRequestInterval = 0
        lastUpstreamRequestAt = nil
        lastMediaTime = -1
        mediaEverAdvanced = false
        mediaStalledSince = nil
        mediaGoneSince = nil
        mediaPausedSince = nil
        subtitleEverSeen = false
        lastSubtitleSeenAt = nil
        subtitleMissingSince = nil
    }

    /// 吃进一份健康快照，返回是否判定为卡死。
    ///
    /// - Parameters:
    ///   - now: 当前时间（注入以便测试）
    ///   - health: 页面健康快照
    /// - Returns: 卡死原因；未判定卡死时返回 nil
    mutating func ingest(now: Date, health: PageHealth) -> StallReason? {
        lastHealth = health
        updateUpstream(now: now, health: health)
        updateMedia(now: now, health: health)
        updateSubtitle(now: now, health: health)

        // 上游既没有新请求、也没有新响应 → 长轮询被挂死。
        // 实测冻结现场就是这样：页面连请求都不发了，但自身定时器还正常跑着。
        if let last = lastUpstreamActivityAt,
           upstreamEverSucceeded,
           now.timeIntervalSince(last) >= effectiveUpstreamTimeout {
            return .upstreamStalled
        }
        if let since = mediaGoneSince,
           now.timeIntervalSince(since) >= thresholds.mediaStallTimeout {
            return .mediaGone
        }
        if let since = mediaPausedSince,
           now.timeIntervalSince(since) >= thresholds.mediaPausedTimeout {
            return .mediaPaused
        }
        if let since = mediaStalledSince,
           now.timeIntervalSince(since) >= thresholds.mediaStallTimeout {
            return .mediaStalled
        }
        // 字幕容器「刚刚还在，突然没了」→ 字幕管道断了。
        // 要求上游仍在有数据（说明页面活着，是字幕这一层坏了）、麦上有人，
        // 且容器消失前不久还在显示字幕（区分「管道断了」与「房间安静」）。
        if let missing = subtitleMissingSince,
           let lastSeen = lastSubtitleSeenAt,
           now.timeIntervalSince(missing) >= thresholds.subtitleMissingTimeout,
           now.timeIntervalSince(lastSeen) <= thresholds.subtitleRecentWindow,
           health.micSeatCount > 0,
           upstreamEverSucceeded,
           lastUpstreamActivityAt != nil,
           now.timeIntervalSince(lastUpstreamActivityAt!) < effectiveUpstreamTimeout {
            return .subtitleSilent
        }
        return nil
    }

    // MARK: - 私有

    /// 上游断流判定的实际阈值。
    ///
    /// 取「配置阈值」与「实测请求间隔的 2 倍」中的较大者：
    /// 抖音调整长轮询周期时不会误报，同时真断流仍能被抓住。
    private var effectiveUpstreamTimeout: TimeInterval {
        max(thresholds.upstreamTimeout, observedUpstreamRequestInterval * 2)
    }

    /// 上游消息通道：跟踪「最后一次有活动」的时刻。
    ///
    /// 「有活动」= 发起了一次请求，或收到了一次成功响应。
    /// 两者都没有 → 长轮询被挂死（冻结现场的实测特征）。
    private mutating func updateUpstream(now: Date, health: PageHealth) {
        if health.upstreamRequestCount > lastUpstreamRequestCount {
            if let last = lastUpstreamRequestAt {
                observedUpstreamRequestInterval = max(
                    observedUpstreamRequestInterval,
                    now.timeIntervalSince(last)
                )
            }
            lastUpstreamRequestCount = health.upstreamRequestCount
            lastUpstreamRequestAt = now
            lastUpstreamActivityAt = now
        }
        if health.upstreamSuccessCount > 0 {
            upstreamEverSucceeded = true
            if health.upstreamSuccessCount > lastUpstreamSuccessCount {
                lastUpstreamSuccessCount = health.upstreamSuccessCount
                lastUpstreamActivityAt = now
            }
        }
    }

    /// 媒体：只有在「确实推进过」之后才可能判定卡死。
    private mutating func updateMedia(now: Date, health: PageHealth) {
        guard health.mediaCount > 0 else {
            // 媒体元素整个没了 —— 但必须先见过它在播，否则是页面还没起播
            if mediaEverAdvanced, mediaGoneSince == nil {
                mediaGoneSince = now
            }
            mediaStalledSince = nil
            mediaPausedSince = nil
            lastMediaTime = -1
            return
        }
        mediaGoneSince = nil

        // 直播流断掉后，音频元素会被「暂停」而不是卡住不动 ——
        // 实测冻结现场就是 paused=true 且 currentTime 不再推进。
        // 只查「位置不动」会漏掉这一种，必须单独判。
        if health.mediaPaused || health.mediaEnded {
            if mediaEverAdvanced, mediaPausedSince == nil {
                mediaPausedSince = now
            }
            mediaStalledSince = nil
            lastMediaTime = health.mediaCurrentTime
            return
        }
        mediaPausedSince = nil

        let time = health.mediaCurrentTime
        guard time >= 0 else { return }
        if lastMediaTime < 0 {
            lastMediaTime = time
            return
        }
        if abs(time - lastMediaTime) > 0.4 {
            // 位置在推进 → 直播流是活的
            lastMediaTime = time
            mediaEverAdvanced = true
            mediaStalledSince = nil
            return
        }
        guard mediaEverAdvanced else { return }
        if mediaStalledSince == nil {
            mediaStalledSince = now
        }
    }

    /// 字幕容器：记录「有 → 无」的时刻。
    ///
    /// 字幕容器是「抖音还在渲染字幕」的直接证据。
    /// 它会消失：一种是管道断了（要重载），一种是房间安静没人说话（不该重载）。
    /// 区分办法是看它**消失前是不是刚还在显示字幕**。
    private mutating func updateSubtitle(now: Date, health: PageHealth) {
        if health.hasSubtitleContainer {
            subtitleEverSeen = true
            lastSubtitleSeenAt = now
            subtitleMissingSince = nil
            return
        }
        // 容器不在了：如果是「刚刚还在」就开始计时
        if subtitleMissingSince == nil, subtitleEverSeen, lastSubtitleSeenAt != nil {
            subtitleMissingSince = now
        }
    }
}
