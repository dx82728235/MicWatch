import Foundation
import WebKit
import AppKit

/// 房间监测器：在一个**不可见**的 WKWebView 里加载抖音语音房页面，
/// 接收注入脚本上报的字幕与麦位事件。
///
/// 关键约束（实测结论）：
/// - 隐藏窗口里 WebKit 会节流定时器，但 MutationObserver 不受影响 → 检测全部靠 observer。
/// - 窗口必须 `orderOut`（不是隐藏属性），否则会被 WebKit 判为不可见而挂起渲染。
/// - 必须用 `.nonPersistent()` 数据存储，避免与用户日常浏览的抖音登录态互相干扰。
final class RoomMonitor: NSObject {
    /// 监测器向外的输出
    enum Event {
        case ready
        /// 字幕快照：当前显示的完整字幕行
        case subtitles(SubtitleSnapshot)
        /// 麦位快照：按直播间 DOM 顺序
        case seats([SeatSnapshot])
        case heartbeat(seq: Int)
        case failed(reason: String)
    }

    /// 事件回调
    var onEvent: ((Event) -> Void)?

    private var webView: WKWebView?
    private var window: NSWindow?
    private var url: URL?
    private var reloadTimer: Timer?
    private var attempt = 0
    private var isStopped = false

    /// 当前是否已加载成功
    private(set) var isReady = false

    /// 最后一次收到心跳的时间。看门狗据此判断页面是否卡死。
    private var lastHeartbeatAt: Date?

    /// 看门狗间隔：多久检查一次页面是否还活着
    private let watchdogInterval: TimeInterval = 20
    /// 看门狗阈值：超过这么久没收到心跳就认为页面卡死，重载。
    ///
    /// 实测隐藏窗口里 Worker 定时器也被节流到约 0.235 次/秒（平均间隔 4.9 秒），
    /// 因此 45 秒 ≈ 9 个心跳周期，既能及时发现卡死，又不会误判。
    private let watchdogTimeout: TimeInterval = 45

    private var watchdogTimer: Timer?

    /// 卡死判定器：页面还活着、但我们要的东西不来了。
    ///
    /// 心跳看门狗看不见这种卡死 —— 实测冻结期间页面心跳每 5 秒一条、完全正常，
    /// 断掉的只有上游消息通道与直播流。
    private var stallDetector = StallDetector()

    /// 自动重载的最小间隔：避免短时间内反复重载（抖音侧同样有频率限制）。
    ///
    /// 连续触发时会指数退避（最长 15 分钟），避免一个坏房间把抖音刷爆。
    private var minAutoReloadInterval: TimeInterval = 120

    /// 上一次自动重载的时刻。
    private var lastAutoReloadAt: Date?

    /// 连续自动重载次数（用于退避）。
    private var consecutiveAutoReloads = 0

    /// 上一次落健康快照的时刻。
    private var lastHealthLogAt: Date?

    override init() {
        super.init()
    }

    deinit {
        stop()
    }

    /// 开始监听某个房间
    func start(url: URL) {
        self.url = url
        self.isStopped = false
        self.attempt = 0
        buildWebView()
        load()
        startWatchdog()
    }

    /// 停止监听并释放资源
    func stop() {
        isStopped = true
        reloadTimer?.invalidate()
        reloadTimer = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: DetectorScript.messageHandlerName)
        webView = nil
        window?.contentView = nil
        window?.orderOut(nil)
        window = nil
        isReady = false
        lastHeartbeatAt = nil
        lastAutoReloadAt = nil
        stallDetector.reset()
    }

    /// 重新加载当前房间（对应 UI 的「刷新」按钮）
    func reload() {
        attempt = 0
        isReady = false
        load()
    }

    /// 设置直播间声音是否静音。
    ///
    /// 隐藏的 WKWebView 依然会外放直播间的音频（实测 `video.muted=false,
    /// volume=0.6`），麦克风检测完全依赖字幕，不需要本地音频，
    /// 因此静音不影响任何检测能力。
    ///
    /// 页面重载后静音状态会丢失，所以这里记住状态，
    /// 在每次 `didFinish` 时重新下发一次。
    func setMuted(_ muted: Bool) {
        isMuted = muted
        applyMuted()
    }

    /// 当前的直播间声音静音状态
    private(set) var isMuted: Bool = false

    /// 把静音状态下发给页面。
    ///
    /// 页面加载未完成时先记在 `isMuted` 上，
    /// 由 `didFinish` 补发，避免「先静音后加载」时状态丢失。
    private func applyMuted() {
        guard isReady, let webView else { return }
        let script = "window.__mwSetMuted && window.__mwSetMuted(\(isMuted ? "true" : "false"))"
        webView.evaluateJavaScript(script) { [weak self] _, error in
            if let error {
                Log.shared.warn("monitor.mute.failed", ["error": error.localizedDescription])
                return
            }
            Log.shared.info("monitor.mute.applied", ["muted": self?.isMuted ?? false])
        }
    }

    /// 查询页面里媒体元素的实际静音状态。
    ///
    /// 用于验证「按钮点了 → 页面真的静音了」这条链路，
    /// 而不只是「状态变量翻了」。
    func queryMediaMutedState(completion: @escaping ([Bool]) -> Void) {
        guard let webView else {
            completion([])
            return
        }
        let script = """
        (function () {
          var out = [];
          var medias = document.querySelectorAll('video, audio');
          for (var i = 0; i < medias.length; i++) {
            out.push(!!medias[i].muted);
          }
          return JSON.stringify(out);
        })()
        """
        webView.evaluateJavaScript(script) { result, _ in
            guard let json = result as? String,
                  let data = json.data(using: .utf8),
                  let parsed = try? JSONDecoder().decode([Bool].self, from: data) else {
                completion([])
                return
            }
            completion(parsed)
        }
    }

    /// 从用户输入解析出抖音房间号。
    ///
    /// 支持三种写法：
    /// - 纯数字房间号：`594307165114`
    /// - 完整链接：`https://live.douyin.com/594307165114`
    /// - 带查询串的分享链接：`https://live.douyin.com/594307165114?xxx`
    static func normalizeRoomId(_ input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // 纯数字
        if trimmed.allSatisfy(\.isNumber) {
            return trimmed
        }

        // 链接：只接受抖音自身域名及其子域名，避免伪造后缀被放行。
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
           let host = url.host?.lowercased(),
           host == "douyin.com" || host.hasSuffix(".douyin.com") {
            let last = url.path
                .split(separator: "/")
                .last
                .map(String.init) ?? ""
            if isValidRoomIdentifier(last) {
                return last
            }
            // 也可能房间号在查询参数里
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let value = components.queryItems?.first(where: { $0.name == "web_rid" || $0.name == "room_id" })?.value,
               isValidRoomIdentifier(value) {
                return value
            }
            return nil
        }

        return nil
    }

    private static func isValidRoomIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    // MARK: - 私有

    private func buildWebView() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.addUserScript(
            WKUserScript(
                source: DetectorScript.source,
                injectionTime: DetectorScript.injectionTime,
                forMainFrameOnly: true
            )
        )
        configuration.userContentController.add(self, name: DetectorScript.messageHandlerName)

        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 1440, height: 900),
            configuration: configuration
        )
        webView.navigationDelegate = self
        self.webView = webView

        // 不可见窗口：orderOut 让窗口不显示，但 WebView 仍在正常布局与渲染。
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = webView
        window.orderOut(nil)
        self.window = window
    }

    private func load() {
        guard let url, let webView else { return }
        Log.shared.info("monitor.load", ["url": url.absoluteString, "attempt": attempt])
        // 新页面的一切都是新的：卡死判定的所有前置证据作废
        stallDetector.reset()
        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        webView.load(request)
    }

    /// 每 60 秒落一条健康快照。
    ///
    /// 这是排查「卡住」的唯一时间线：心跳正常不代表页面正常，
    /// 真正说明问题的是上游计数、媒体位置、字幕容器这几个字段的变化。
    private func logHealth(_ health: PageHealth) {
        let now = Date()
        if let last = lastHealthLogAt, now.timeIntervalSince(last) < 60 { return }
        lastHealthLogAt = now
        Log.shared.debug("monitor.health", [
            "vis": health.visibilityState,
            "hidden": health.isHidden,
            "seats": health.micSeatCount,
            "hasSub": health.hasSubtitleContainer,
            "subRows": health.subtitleRowCount,
            "mCount": health.mediaCount,
            "mPaused": health.mediaPaused,
            "mCt": health.mediaCurrentTime,
            "mReady": health.mediaReadyState,
            "upAge": health.upstreamAgeSeconds,
            "upOk": health.upstreamSuccessCount,
            "upFail": health.upstreamFailureCount,
            "upReq": health.upstreamRequestCount,
            "upLat": health.upstreamLatencyMs,
            "beats": health.mainThreadBeats,
            "wBeats": health.workerBeats
        ])
    }

    /// 断线重连，指数退避，上限 30 秒
    ///
    /// - Parameter delay: 指定延迟；为 nil 时按指数退避计算。
    ///   卡死重载传 2 秒 —— 页面本身加载正常，不需要等退避。
    private func scheduleReload(reason: String, delay: TimeInterval? = nil) {
        guard !isStopped else { return }
        isReady = false
        attempt += 1
        let wait = delay ?? min(pow(2.0, Double(min(attempt, 5))), 30.0)
        Log.shared.warn("monitor.reload.scheduled", ["reason": reason, "delaySec": wait, "attempt": attempt])
        reloadTimer?.invalidate()
        reloadTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
            guard let self, !self.isStopped else { return }
            self.load()
        }
    }

    /// 处理页面健康快照：判定卡死则自动重载。
    ///
    /// 这是「每隔几分钟就卡住、没有声音、字幕不动」的兜底自愈路径：
    /// 页面进程还活着、心跳还正常，断掉的只是上游消息通道与直播流，
    /// 所以心跳看门狗看不到，只能靠内容层信号判定。
    private func handleHealth(_ health: PageHealth) {
        logHealth(health)
        guard let reason = stallDetector.ingest(now: Date(), health: health) else { return }

        let now = Date()

        // 上一次重载把上游救活了吗？救活了说明重载有效，
        // 不该继续退避 —— 否则「越修越慢」，卡住的窗口会越来越长。
        if let activity = stallDetector.lastUpstreamActivityAt,
           let reloadAt = lastAutoReloadAt,
           activity > reloadAt {
            consecutiveAutoReloads = 0
            minAutoReloadInterval = 120
        }

        if let last = lastAutoReloadAt {
            let elapsed = now.timeIntervalSince(last)
            if elapsed < minAutoReloadInterval {
                // 刚自动重载过，别把抖音刷爆
                Log.shared.warn("monitor.stall.suppressed", ["reason": reason.rawValue])
                return
            }
            if elapsed > 600 {
                // 距上次自动重载很久 → 是偶发故障，退避恢复
                consecutiveAutoReloads = 0
                minAutoReloadInterval = 120
            }
            consecutiveAutoReloads += 1
            minAutoReloadInterval = min(minAutoReloadInterval * 2, 480)
        }
        lastAutoReloadAt = now

        Log.shared.error("monitor.stall", [
            "reason": reason.rawValue,
            "vis": health.visibilityState,
            "hidden": health.isHidden,
            "seats": health.micSeatCount,
            "hasSub": health.hasSubtitleContainer,
            "subRows": health.subtitleRowCount,
            "mCount": health.mediaCount,
            "mPaused": health.mediaPaused,
            "mCt": health.mediaCurrentTime,
            "mReady": health.mediaReadyState,
            "upAge": health.upstreamAgeSeconds,
            "upOk": health.upstreamSuccessCount,
            "upFail": health.upstreamFailureCount,
            "beats": health.mainThreadBeats,
            "wBeats": health.workerBeats
        ])
        onEvent?(.failed(reason: "页面无响应，正在自动重载"))
        scheduleReload(reason: "stall:\(reason.rawValue)", delay: 2)
    }

    /// 看门狗：检测页面是否卡死。
    ///
    /// ## 为什么需要
    ///
    /// 用户反馈「偶尔直播间会卡住，没有声音」。实测排除了两个常见猜测：
    /// - 不是网络断流：`webcast/im/fetch` 稳定在 10 次/10 秒，无空窗
    /// - 不是隐藏窗口渲染被节流：隐藏窗口字幕吞吐 326 条/120s，可见窗口 334 条，几乎相同
    ///
    /// 真正的风险是 **WebKit 在内存压力下会终止后台页面的内容进程**
    /// （`webViewWebContentProcessDidTerminate`）。一旦发生，
    /// 页面变成一片空白但**不会触发任何导航错误回调**，
    /// 于是表现为「卡住了、没有声音」且没有任何报错。
    ///
    /// 因此做两层防护：
    /// 1. 显式处理 `webViewWebContentProcessDidTerminate` → 立即重载
    /// 2. 心跳看门狗：注入脚本的 Worker 心跳若超时未到 → 判定页面卡死 → 重载
    private func startWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: watchdogInterval, repeats: true) { [weak self] _ in
            guard let self, !self.isStopped else { return }
            guard self.isReady else { return }
            guard let last = self.lastHeartbeatAt else { return }
            let silence = Date().timeIntervalSince(last)
            guard silence > self.watchdogTimeout else { return }
            Log.shared.warn("monitor.watchdog.timeout", [
                "silenceSec": Int(silence),
                "timeoutSec": Int(self.watchdogTimeout)
            ])
            self.onEvent?(.failed(reason: "页面无响应"))
            self.scheduleReload(reason: "watchdogTimeout")
        }
    }
}

// MARK: - WKNavigationDelegate

extension RoomMonitor: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        attempt = 0
        lastHeartbeatAt = Date()
        isReady = true
        // 页面重载会重置 JS 侧状态，静音需要在这里补发一次
        applyMuted()
        Log.shared.info("monitor.nav.didFinish")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Log.shared.error("monitor.nav.didFail", ["error": error.localizedDescription])
        onEvent?(.failed(reason: error.localizedDescription))
        scheduleReload(reason: "didFail")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Log.shared.error("monitor.nav.didFailProvisional", ["error": error.localizedDescription])
        onEvent?(.failed(reason: error.localizedDescription))
        scheduleReload(reason: "didFailProvisional")
    }

    /// WebKit 在内存压力下会终止后台页面的内容进程。
    /// 触发后页面变成空白，但**不会**触发任何导航错误回调，
    /// 表现就是「卡住了、没有声音」且无任何报错。
    /// 必须显式处理并立即重载。
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Log.shared.error("monitor.contentProcessTerminated")
        onEvent?(.failed(reason: "页面进程已终止"))
        scheduleReload(reason: "contentProcessTerminated")
    }
}

// MARK: - WKScriptMessageHandler

extension RoomMonitor: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "ready":
            isReady = true
            lastHeartbeatAt = Date()
            Log.shared.info("monitor.page.ready", ["title": body["title"] as? String ?? ""])
            // 页面 ready 时立刻下发静音。
            //
            // 时序很关键：抖音是在页面自己的 JS 里创建 `<video>` 的，
            // `ready` 消息说明它已经跑起来了；等到 `didFinish` 再静音就晚了，
            // 那一小段时间里声音已经漏出去了。
            applyMuted()
            // 下发后稍等一拍再验证，确认真的静音了
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.queryMediaMutedState { states in
                    guard !states.isEmpty else { return }
                    Log.shared.info("monitor.mute.verify", [
                        "muted": self?.isMuted ?? false,
                        "mediaCount": states.count,
                        "allMuted": states.allSatisfy { $0 }
                    ])
                }
            }
            onEvent?(.ready)

        case "subtitles":
            var lines: [SubtitleLine] = []
            if let raw = body["lines"] as? [[String: Any]] {
                for item in raw {
                    guard let nick = item["nick"] as? String,
                          let text = item["body"] as? String else { continue }
                    lines.append(SubtitleLine(
                        id: item["id"] as? Int ?? 0,
                        nickname: nick,
                        body: text,
                        isLatest: item["isLatest"] as? Bool ?? false
                    ))
                }
            }
            lastHeartbeatAt = Date()
            onEvent?(.subtitles(SubtitleSnapshot(lines: lines)))

        case "seats":
            var seats: [SeatSnapshot] = []
            if let raw = body["seats"] as? [[String: Any]] {
                for item in raw {
                    let nick = item["nick"] as? String ?? ""
                    let masked = item["masked"] as? Bool ?? false
                    // 脱敏麦位昵称为空，但仍要保留 ——
                    // 房间头显示的「N 人麦上」必须等于直播间的真实人数。
                    guard !nick.isEmpty || masked else { continue }
                    seats.append(SeatSnapshot(
                        nickname: nick,
                        avatarHash: item["avatarHash"] as? String ?? "",
                        avatarURL: item["avatarUrl"] as? String ?? "",
                        index: item["index"] as? Int ?? seats.count,
                        isMasked: masked
                    ))
                }
            }
            lastHeartbeatAt = Date()
            onEvent?(.seats(seats))

        case "beat":
            lastHeartbeatAt = Date()
            let seq = body["seq"] as? Int ?? 0
            // 健康快照：判定「页面活着但内容不来了」
            if let raw = body["h"] as? [String: Any] {
                handleHealth(PageHealth(dictionary: raw))
            }
            onEvent?(.heartbeat(seq: seq))

        default:
            break
        }
    }
}

/// 麦位快照项。
struct SeatSnapshot: Equatable {
    /// 麦位上的昵称。脱敏麦位为空字符串。
    let nickname: String
    /// 头像 hash（用于同名校验）
    let avatarHash: String
    /// 头像图片地址（用于界面展示真实头像）
    let avatarURL: String
    /// 在直播间 DOM 中的顺序
    let index: Int
    /// 抖音是否对该麦位做了昵称脱敏（显示为 `**`）
    let isMasked: Bool
}
