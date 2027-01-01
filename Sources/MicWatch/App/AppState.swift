import Foundation
import SwiftUI
import Combine

/// 应用状态中枢：串联配置、监测器、状态机与通知，并向 UI 暴露只读快照。
@MainActor
final class AppState: ObservableObject {
    // MARK: - 对 UI 暴露的观察对象

    /// 房间标题
    @Published private(set) var roomTitle: String = "未选择房间"
    /// 当前房间号
    @Published private(set) var roomId: String = ""
    /// 连接状态
    @Published private(set) var connectionState: ConnectionState = .idle
    /// 麦上人数
    @Published private(set) var micSeatCount: Int = 0
    /// 当前麦位名单（按直播间 DOM 顺序）
    @Published private(set) var seats: [SeatInfo] = []
    /// 字幕是否可用
    @Published private(set) var subtitleAvailable: Bool = true
    /// 实时字幕流（最近 4 条）
    @Published private(set) var subtitleFeed: [FeedEntry] = []
    /// 目标状态列表
    @Published private(set) var targetStates: [TargetStateEntry] = []
    /// 事件记录
    @Published private(set) var events: [TriggerEvent] = []
    /// 面板是否正在显示「添加目标」
    @Published var isAddingTarget: Bool = false
    /// 面板是否正在显示「直播间管理」
    @Published var isManagingRooms: Bool = false
    /// 当前通知通道（系统通知 / 自绘浮层）
    @Published private(set) var notificationChannel: Notifier.Channel = .fallback
    /// 静音状态
    @Published private(set) var muted: Bool = false
    /// 当前是否处于免打扰时段
    @Published private(set) var inQuietPeriod: Bool = false

    /// 麦位信息
    struct SeatInfo: Identifiable, Equatable {
        let id: String
        let nickname: String
        let avatarHash: String
        let avatarURL: String
        /// 在直播间中的顺序
        let index: Int
        /// 是否正在说话
        let isSpeaking: Bool
        /// 是否是我的关注对象
        let isFollowed: Bool
        /// 抖音是否对该麦位做了昵称脱敏（显示为 `**`）
        let isMasked: Bool
    }

    /// 连接状态
    enum ConnectionState {
        case idle
        case loading
        case connected
        case disconnected(reason: String)

        var label: String {
            switch self {
            case .idle: return "未连接"
            case .loading: return "连接中"
            case .connected: return "已连接"
            case .disconnected: return "已断开"
            }
        }

        var isHealthy: Bool { if case .connected = self { return true }; return false }
    }

    /// 字幕流条目
    struct FeedEntry: Identifiable, Equatable {
        let id: Int
        let nickname: String
        let body: String
        let isCurrent: Bool
        /// 是否为被监听目标（决定是否高亮）
        let isTarget: Bool
    }

    /// 目标状态条目
    struct TargetStateEntry: Identifiable, Equatable {
        let id: String
        let nickname: String
        let state: TargetState
        /// 冷却剩余秒数
        let cooldownRemaining: TimeInterval
    }

    /// 触发事件记录
    struct TriggerEvent: Identifiable, Equatable {
        let id: Int
        let nickname: String
        let timestamp: Date
        /// 是否为降级模式下的「仅上麦」事件
        let unverified: Bool
    }

    // MARK: - 内部

    private var configStore: ConfigStore
    /// 应用配置。
    ///
    /// **必须是 `@Published`**：折叠状态、直播间列表、关注列表都是从 `config`
    /// 派生出来的计算属性（`isCollapsed` / `rooms` / `targets` / `activeRoom`）。
    /// 如果它是普通属性，改动它不会触发 `objectWillChange`，
    /// SwiftUI 不会重绘 —— 表现就是「点了折叠没反应」「加了直播间不出现」，
    /// 界面要等下一次别的 `@Published` 变化才顺带刷新，看起来像「偶尔卡住」。
    @Published private var config: AppConfig = AppConfig()
    private let monitor = RoomMonitor()
    private let notifier: SpeakingNotifier
    private let engine = MonitorEngine()
    private let speakerTracker = SpeakerTracker()

    private var tickTimer: Timer?
    private var eventSeq = 0
    private var eventDismissTask: Task<Void, Never>?
    /// 上一次麦位快照，用于在字幕更新时刷新「正在说话」高亮
    private var lastSeatSnapshots: [SeatSnapshot] = []
    private var lastSubtitleSnapshot: SubtitleSnapshot?
    private var targetKeySet: Set<String> = []
    /// 是否已启动，防止重复启动
    private var hasStarted = false
    /// 上一次写心跳日志的时刻。心跳每 5 秒一条，全量落盘会把排查时间线冲掉。
    private var lastHeartbeatLogAt = Date.distantPast

    init(configStore: ConfigStore = ConfigStore(), notifier: SpeakingNotifier = Notifier()) {
        self.configStore = configStore
        self.notifier = notifier

        monitor.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }

        // 监听启动时机由 AppDelegate 在 applicationDidFinishLaunching 时广播，
        // 不能在 init 里做：那时 SwiftUI 场景还在构建，同步启动 WebView 会阻塞它，
        // 导致 MenuBarExtra 的状态栏项永远不被创建。
        NotificationCenter.default.addObserver(
            forName: .micWatchDidLaunch,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.start()
            }
        }
    }

    // MARK: - 生命周期

    /// 启动监听。
    ///
    /// 必须在 `NSApplication` 完成 launch **之后**调用：
    /// `AppState` 是 `@StateObject`，会在 SwiftUI 场景构建期被创建，
    /// 若此时同步启动 WebView 与定时器，会阻塞场景建立，
    /// 导致 `MenuBarExtra` 的状态栏项永远不被创建（进程在跑但菜单栏无图标）。
    func start() {
        guard !hasStarted else { return }
        hasStarted = true

        do {
            config = try configStore.load()
            if config.activeRoomId != config.normalizedActiveRoomId {
                config.activeRoomId = config.normalizedActiveRoomId
                persistConfig()
            }
            Log.shared.info("app.config.loaded", ["rooms": config.rooms.count])
        } catch {
            Log.shared.error("app.config.loadFailed", ["error": "\(error)"])
            connectionState = .disconnected(reason: "配置读取失败")
            return
        }

        Task {
            await notifier.requestAuthorization()
            notificationChannel = notifier.channel
        }

        muted = config.muted
        inQuietPeriod = config.isInQuietPeriod()
        // 静音要在 WebView 建好之前就记下状态，
        // 否则页面加载期间外放的声音无法关闭。
        monitor.setMuted(muted)

        engine.cooldownSeconds = TimeInterval(config.cooldownSeconds)
        engine.allowDegradedMode = config.allowDegradedMode

        startTicking()
        connectActiveRoom()
    }

    func shutdown() {
        tickTimer?.invalidate()
        tickTimer = nil
        monitor.stop()
    }

    // MARK: - 房间

    /// 所有房间（供切换菜单）
    var rooms: [RoomConfig] { config.rooms }

    /// 冷却总时长（秒）
    var cooldownSeconds: Double { Double(config.cooldownSeconds) }

    /// 当前房间的目标配置
    private var currentTargets: [TargetConfig] {
        config.activeRoom?.targets ?? []
    }

    /// 当前房间的目标配置（供 UI 使用）
    var targets: [TargetConfig] { currentTargets }

    /// 当前房间的配置
    var activeRoom: RoomConfig? { config.activeRoom }

    private func connectActiveRoom() {
        guard let room = config.activeRoom else {
            monitor.stop()
            roomTitle = "未选择房间"
            roomId = ""
            connectionState = .idle
            micSeatCount = 0
            subtitleFeed = []
            seats = []
            lastSeatSnapshots = []
            lastSubtitleSnapshot = nil
            targetKeySet = []
            targetStates = []
            engine.reset(targets: [])
            speakerTracker.reset()
            return
        }

        roomId = room.roomId
        roomTitle = room.title.isEmpty ? room.roomId : room.title
        connectionState = .loading

        engine.reset(targets: room.targets)
        targetKeySet = Set(room.targets.map { TargetMatcher.normalize($0.nickname) })
        speakerTracker.reset()
        lastSubtitleSnapshot = nil
        micSeatCount = 0
        subtitleFeed.removeAll()
        seats.removeAll()
        lastSeatSnapshots.removeAll()
        targetStates = room.targets.map {
            TargetStateEntry(id: $0.nickname, nickname: $0.nickname, state: .offMic, cooldownRemaining: 0)
        }
        subtitleAvailable = true

        // 未启动的状态对象供测试和编辑界面使用，不应创建 WebView 或发起网络请求。
        if hasStarted {
            monitor.stop()
            monitor.start(url: room.pageURL)
        }
        Log.shared.info("app.room.connect", ["roomId": room.roomId])
    }

    /// 刷新当前房间（重新加载页面）。
    ///
    /// 对应 UI 上的「刷新」按钮。用于页面卡住、字幕停更时手动恢复。
    func refreshRoom() {
        Log.shared.info("app.refreshRoom", ["roomId": roomId])
        subtitleAvailable = true
        connectionState = .loading
        monitor.reload()
    }

    // MARK: - 目标管理

    private func persistConfig() {
        // 异步 + 合并写入：高频操作（如连续点击折叠）不会反复阻塞主线程
        configStore.saveAsync(config)
    }

    // MARK: - 事件处理

    func handle(_ event: RoomMonitor.Event, at date: Date = Date()) {
        switch event {
        case .ready:
            connectionState = .connected
            // 注入脚本的行 ID 只在当前页面内唯一；WKWebView 重载后会重新从 1 开始。
            speakerTracker.reset()
            lastSubtitleSnapshot = nil
            subtitleFeed = []
            refreshSeats(at: date)

        case .failed(let reason):
            connectionState = .disconnected(reason: reason)

        case .heartbeat(let seq):
            // 心跳每 5 秒一条，全量落盘会让日志涨一个数量级。
            // 这里按 30 秒聚合一次，保住时间线又不淹没排查信息。
            let now = date
            if now.timeIntervalSince(lastHeartbeatLogAt) >= 30 {
                lastHeartbeatLogAt = now
                Log.shared.debug("app.heartbeat", ["rawSeq": seq, "feedCount": subtitleFeed.count])
            }

        case .seats(let seatSnapshots):
            if micSeatCount != seatSnapshots.count { micSeatCount = seatSnapshots.count }
            var hashes: [String: String] = [:]
            for seat in seatSnapshots where !seat.avatarHash.isEmpty {
                hashes[seat.nickname] = seat.avatarHash
            }
            let outputs = engine.handleSeats(
                nicknames: seatSnapshots.map(\.nickname),
                avatarHashes: hashes,
                at: date
            )
            apply(outputs, at: date)
            refreshSeats(seatSnapshots, at: date)
            // 只记计数与匹配结果，不记昵称内容
            let seatKeys = Set(seatSnapshots.lazy.map { TargetMatcher.normalize($0.nickname) })
            Log.shared.debug("app.seats", [
                "count": seatSnapshots.count,
                "targetOnMic": targetKeySet.intersection(seatKeys).count
            ])

        case .subtitles(let snapshot):
            guard !speakerTracker.isDuplicate(snapshot) else { return }
            let isFirstSnapshot = lastSubtitleSnapshot == nil
            lastSubtitleSnapshot = snapshot
            // 实时字幕流：直接用容器里的完整行，与直播间显示一致
            refreshFeed(from: snapshot)

            // 判定谁「开始说话了」
            let speeches = speakerTracker.process(snapshot, at: date)
            for speech in speeches {
                // 第一批字幕会带上历史行。只将最新一行视为可能的实时发言。
                let isLive = !isFirstSnapshot || speech.lineID == snapshot.currentSpeaker?.id
                apply(engine.handleSubtitle(nickname: speech.nickname, isLive: isLive, at: date), at: date)
            }
            // 字幕变化即证明 ASR 通道仍工作，即使这只是已有行的增长或修订。
            apply(engine.observeSubtitleSnapshot(at: date), at: date)
            let newSpeechKeys = Set(speeches.map { TargetMatcher.normalize($0.nickname) })
            for nickname in speakerTracker.lastActivitySpeakers
            where !newSpeechKeys.contains(TargetMatcher.normalize(nickname)) {
                apply(engine.observeSpeechActivity(nickname: nickname, at: date), at: date)
            }
            if !speeches.isEmpty {
                let hit = targetKeySet.contains(TargetMatcher.normalize(speeches[0].nickname))
                Log.shared.debug("app.speech", [
                    "matched": hit,
                    "count": speeches.count,
                    "lines": snapshot.lines.count
                ])
            }
            // 字幕原文默认**不落盘**：
            // 1. 文件头约定「严禁记录字幕原文」
            // 2. 每次快照一行全文会让日志量涨一个数量级，排查时反而找不到关键时间点
            // 端到端验证需要逐行比对时，由验证脚本临时打开 Log.contentLoggingEnabled。
            if Log.contentLoggingEnabled {
                Log.shared.debug("app.subtitleLines", [
                    "lines": snapshot.lines.map { line -> [String: String] in
                        ["nick": line.nickname, "body": line.body]
                    }
                ])
            }
            if speakerTracker.lastSnapshotChanged { refreshSeats(at: date) }
        }
    }

    /// 用字幕快照刷新实时字幕流。
    ///
    /// 展示的是**容器里的完整行**，与直播间所见一致。
    func refreshFeed(from snapshot: SubtitleSnapshot) {
        let lines = snapshot.lines
        let currentLineID = snapshot.currentSpeaker?.id

        var entries: [FeedEntry] = []
        // 保留最近 4 行的原始顺序，最新一行在末尾。
        for line in lines.suffix(4) {
            let isTarget = targetKeySet.contains(TargetMatcher.normalize(line.nickname))
            entries.append(FeedEntry(
                // DOM 行 ID 在正文增长和 ASR 修订时保持稳定。
                id: line.id,
                nickname: line.nickname,
                body: line.body,
                isCurrent: line.id == currentLineID,
                isTarget: isTarget
            ))
        }
        guard entries != subtitleFeed else { return }
        subtitleFeed = entries
    }

    /// 刷新麦位网格数据。
    func refreshSeats(_ snapshots: [SeatSnapshot]? = nil, at date: Date = Date()) {
        let source = snapshots ?? lastSeatSnapshots
        if let snapshots { lastSeatSnapshots = snapshots }

        // 正在说话的人可能有多个（多人可同时开口），用集合而不是单个人。
        let speakingKeys = Set(speakerTracker.recentSpeakers(at: date).map(TargetMatcher.normalize))
        let updatedSeats = source.map { seat in
            let key = TargetMatcher.normalize(seat.nickname)
            return SeatInfo(
                // ID 必须全局唯一：ForEach 的 ID 重复会导致 SwiftUI 视图错乱
                // （表现为展开/折叠区块时偶尔卡住）。
                // 昵称可能重复，同一房间也允许重名，所以用「序号 + 头像 hash」。
                id: "\(seat.index)-\(seat.avatarHash)",
                nickname: seat.nickname,
                avatarHash: seat.avatarHash,
                avatarURL: seat.avatarURL,
                index: seat.index,
                isSpeaking: !seat.isMasked && speakingKeys.contains(key),
                isFollowed: !seat.isMasked && targetKeySet.contains(key),
                isMasked: seat.isMasked
            )
        }
        guard updatedSeats != seats else { return }
        seats = updatedSeats
    }

    private func apply(_ outputs: [MonitorEngine.Output], at date: Date) {
        guard !outputs.isEmpty else { return }
        // 跨分钟时，发言或上麦事件可能先于下一次定时刷新到达。
        refreshQuietPeriod(at: date)
        for output in outputs {
            switch output {
            case .targetStartedSpeaking:
                if autoUnmuteEnabled && muted && !inQuietPeriod { setMuted(false) }

            case .notify(let targetNickname):
                sendNotification(for: targetNickname, unverified: false)
                appendEvent(nickname: targetNickname, unverified: false, at: date)
                refreshTargetStates(at: date)

            case .onMicOnly(let targetNickname):
                sendNotification(for: targetNickname, unverified: true)
                appendEvent(nickname: targetNickname, unverified: true, at: date)
                refreshTargetStates(at: date)

            case .stateChanged:
                refreshTargetStates(at: date)

            case .subtitleAvailabilityChanged(let available):
                subtitleAvailable = available
                refreshTargetStates(at: date)

            case .avatarLearned(let targetNickname, _):
                // 不自动写入配置。
                // 抖音对部分麦位显示 `**` 占位符，自动学到的是错误头像；
                // 一旦持久化，它就变成「用户配置」而用于拒绝匹配，会导致目标永远匹配不上。
                // 头像 hash 只在内存里用于确认，不用于否定。
                Log.shared.debug("app.avatar.learned", ["hasConfig": currentTargets.contains { $0.nickname == targetNickname && $0.avatarHash != nil }])
            }
        }
    }

    private func sendNotification(for nickname: String, unverified: Bool) {
        // 静音只关声音，不影响通知。
        // 免打扰时段：不通知（仍继续监测，事件仍记录）
        if inQuietPeriod {
            Log.shared.info("notify.suppressed.quietPeriod")
            return
        }
        notifier.notifySpeaking(
            nickname: nickname,
            roomTitle: roomTitle,
            roomId: roomId,
            unverified: unverified
        )
    }

    private func appendEvent(nickname: String, unverified: Bool, at date: Date) {
        eventSeq += 1
        events.insert(
            TriggerEvent(id: eventSeq, nickname: nickname, timestamp: date, unverified: unverified),
            at: 0
        )
        if events.count > 5 {
            events.removeLast(events.count - 5)
        }
    }

    private func refreshTargetStates(at date: Date = Date()) {
        let updated = currentTargets.map { target in
            TargetStateEntry(
                id: target.nickname,
                nickname: target.nickname,
                state: engine.state(for: target.nickname),
                cooldownRemaining: engine.cooldownRemaining(for: target.nickname, at: date)
            )
        }
        guard updated != targetStates else { return }
        targetStates = updated
    }

    private func updateCurrentTargets(_ targets: [TargetConfig]) {
        targetKeySet = Set(targets.map { TargetMatcher.normalize($0.nickname) })
        engine.updateTargets(targets)
        refreshTargetStates()
        if let lastSubtitleSnapshot { refreshFeed(from: lastSubtitleSnapshot) }
        refreshSeats()
    }

    // MARK: - 定时推进

    private func startTicking() {
        tickTimer?.invalidate()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tick()
            }
        }
    }

    private func refreshQuietPeriod(at date: Date) {
        let quiet = config.isInQuietPeriod(at: date)
        if quiet != inQuietPeriod {
            inQuietPeriod = quiet
        }
    }

    func tick(at date: Date = Date()) {
        let outputs = engine.tick(at: date)
        if outputs.isEmpty {
            refreshQuietPeriod(at: date)
        } else {
            apply(outputs, at: date)
        }
        // 冷却倒计时需要秒级刷新 UI
        if engine.targets.contains(where: { engine.cooldownRemaining(for: $0.nickname) > 0 }) {
            refreshTargetStates(at: date)
        }
        // 没有新字幕时也要在 3 秒窗口结束后撤销麦位高亮。
        if seats.contains(where: \.isSpeaking) {
            refreshSeats(at: date)
        }
    }

    // MARK: - 静音与免打扰

    /// 切换静音。
    ///
    /// 静音的含义是**关闭直播间播放的声音**（WebView 里的 `<video>` 默认
    /// `muted=false, volume=0.6`，会实打实地从扬声器外放直播间的说话声）。
    ///
    /// 麦克风检测完全依赖抖音服务端下发的 ASR 字幕，与本地音频无关，
    /// 所以关掉声音不会影响任何检测与通知能力（实测静音后视频仍在推进）。
    ///
    /// 免打扰暂停通知与自动取消静音，用户仍可随时手动切换。
    func toggleMute() {
        setMuted(!muted)
    }

    private func setMuted(_ muted: Bool) {
        config.muted = muted
        self.muted = muted
        monitor.setMuted(muted)
        persistConfig()
        Log.shared.info("app.mute", ["muted": muted])
    }

    var autoUnmuteEnabled: Bool { config.autoUnmuteEnabled }

    func setAutoUnmuteEnabled(_ enabled: Bool) {
        guard autoUnmuteEnabled != enabled else { return }
        config.autoUnmuteEnabled = enabled
        persistConfig()
    }

    /// 切换免打扰时段
    func toggleQuietPeriod() {
        config.quietPeriodEnabled.toggle()
        inQuietPeriod = config.isInQuietPeriod()
        persistConfig()
    }

    /// 查询页面里媒体元素的实际静音状态（用于验证静音链路真的生效）。
    func queryMediaMutedState(completion: @escaping ([Bool]) -> Void) {
        monitor.queryMediaMutedState(completion: completion)
    }

    // MARK: - 折叠

    /// 模块是否折叠
    func isCollapsed(_ section: PanelSection) -> Bool {
        config.isCollapsed(section)
    }

    /// 切换模块折叠状态
    func toggleCollapsed(_ section: PanelSection) {
        config = config.withCollapsed(section, collapsed: !config.isCollapsed(section))
        persistConfig()
    }

    /// 合并「实时字幕」与「麦上的人」后的共同折叠状态。
    var isRoomConversationCollapsed: Bool {
        config.isRoomConversationCollapsed
    }

    func toggleRoomConversationCollapsed() {
        let collapsed = !isRoomConversationCollapsed
        config = config.withRoomConversationCollapsed(collapsed)
        persistConfig()
    }

    // MARK: - 直播间增删改

    /// 添加直播间。roomId 支持房间号或完整链接。
    @discardableResult
    func addRoom(roomId rawInput: String, title: String) -> Bool {
        guard let roomId = RoomMonitor.normalizeRoomId(rawInput) else { return false }
        guard !config.rooms.contains(where: { $0.roomId == roomId }) else { return false }
        let hadActiveRoom = config.activeRoom != nil
        let previousActiveRoomId = config.activeRoom?.roomId
        let room = RoomConfig(roomId: roomId, title: title.isEmpty ? roomId : title, targets: [])
        config.rooms.append(room)
        if config.activeRoomId == nil || !config.rooms.contains(where: {
            $0.roomId == config.activeRoomId && $0.enabled
        }) {
            config.activeRoomId = previousActiveRoomId ?? roomId
        }
        persistConfig()
        if !hadActiveRoom && hasStarted {
            connectActiveRoom()
        }
        return true
    }

    /// 修改直播间
    func updateRoom(roomId: String, title: String, enabled: Bool) {
        let previousActiveRoomId = config.activeRoom?.roomId
        config.rooms = config.rooms.map { room in
            guard room.roomId == roomId else { return room }
            var updated = room
            updated.title = title.isEmpty ? room.roomId : title
            updated.enabled = enabled
            return updated
        }
        config.activeRoomId = config.normalizedActiveRoomId
        persistConfig()
        let updatedActiveRoomId = config.activeRoom?.roomId
        if updatedActiveRoomId != previousActiveRoomId || self.roomId == roomId && !enabled {
            connectActiveRoom()
        } else if updatedActiveRoomId == roomId {
            roomTitle = config.activeRoom?.title ?? roomTitle
            refreshTargetStates()
        }
    }

    /// 删除直播间。删除当前房间时自动切到下一个。
    func deleteRoom(roomId: String) {
        let wasActive = config.activeRoom?.roomId == roomId || self.roomId == roomId
        config.rooms.removeAll { $0.roomId == roomId }
        config.activeRoomId = config.normalizedActiveRoomId
        persistConfig()
        if wasActive {
            connectActiveRoom()
        }
    }

    /// 切换直播间
    func switchRoom(to roomId: String) {
        guard roomId != self.roomId,
              config.rooms.contains(where: { $0.roomId == roomId && $0.enabled }) else { return }
        config.activeRoomId = roomId
        persistConfig()
        connectActiveRoom()
    }

    // MARK: - 关注对象增删改

    /// 添加关注对象
    @discardableResult
    func addTarget(nickname: String, note: String? = nil) -> Bool {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard var room = config.activeRoom else { return false }
        let key = TargetMatcher.normalize(trimmed)
        guard !room.targets.contains(where: { TargetMatcher.normalize($0.nickname) == key }) else { return false }

        room.targets.append(TargetConfig(nickname: trimmed, note: note))
        config.rooms = config.rooms.map { $0.roomId == room.roomId ? room : $0 }
        persistConfig()

        updateCurrentTargets(room.targets)
        Log.shared.info("app.target.added")
        return true
    }

    /// 修改关注对象（昵称或备注）
    func updateTarget(oldNickname: String, newNickname: String, note: String?) {
        guard var room = config.activeRoom else { return }
        let trimmed = newNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard room.targets.contains(where: { $0.nickname == oldNickname }) else { return }
        let newKey = TargetMatcher.normalize(trimmed)
        guard !room.targets.contains(where: {
            $0.nickname != oldNickname && TargetMatcher.normalize($0.nickname) == newKey
        }) else { return }
        room.targets = room.targets.map { target in
            guard target.nickname == oldNickname else { return target }
            var updated = target
            updated.nickname = trimmed
            updated.note = note
            if TargetMatcher.normalize(oldNickname) != newKey {
                updated.avatarHash = nil
            }
            return updated
        }
        config.rooms = config.rooms.map { $0.roomId == room.roomId ? room : $0 }
        persistConfig()

        updateCurrentTargets(room.targets)
    }

    /// 删除关注对象
    func removeTarget(nickname: String) {
        guard var room = config.activeRoom else { return }
        room.targets.removeAll { $0.nickname == nickname }
        config.rooms = config.rooms.map { $0.roomId == room.roomId ? room : $0 }
        persistConfig()

        updateCurrentTargets(room.targets)
        Log.shared.info("app.target.removed")
    }

    // MARK: - 菜单栏图标状态

    var menuBarIconState: MenuBarIconState {
        // 静音时图标转灰，一眼可辨
        if muted {
            return .muted
        }
        if !subtitleAvailable {
            return .degraded
        }
        if targetStates.contains(where: { $0.state.isSpeaking }) {
            return .triggered
        }
        if connectionState.isHealthy {
            return .listening
        }
        return .disconnected
    }
}
