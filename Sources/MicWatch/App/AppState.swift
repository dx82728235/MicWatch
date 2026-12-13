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
        /// 是否为被监听目标（决定是否高亮）
        let isTarget: Bool
        let timestamp: Date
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
    private let notifier = Notifier()
    private let engine = MonitorEngine()
    private let speakerTracker = SpeakerTracker()

    private var tickTimer: Timer?
    private var eventSeq = 0
    private var eventDismissTask: Task<Void, Never>?
    /// 上一次麦位快照，用于在字幕更新时刷新「正在说话」高亮
    private var lastSeatSnapshots: [SeatSnapshot] = []
    /// 是否已启动，防止重复启动
    private var hasStarted = false
    /// 上一次写心跳日志的时刻。心跳每 5 秒一条，全量落盘会把排查时间线冲掉。
    private var lastHeartbeatLogAt = Date.distantPast

    init(configStore: ConfigStore = ConfigStore()) {
        self.configStore = configStore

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
            roomTitle = "未选择房间"
            connectionState = .idle
            return
        }

        roomId = room.roomId
        roomTitle = room.title.isEmpty ? room.roomId : room.title
        connectionState = .loading

        engine.reset(targets: room.targets)
        speakerTracker.reset()
        subtitleFeed.removeAll()
        seats.removeAll()
        lastSeatSnapshots.removeAll()
        targetStates = room.targets.map {
            TargetStateEntry(id: $0.nickname, nickname: $0.nickname, state: .offMic, cooldownRemaining: 0)
        }
        subtitleAvailable = true

        monitor.start(url: room.pageURL)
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

    private func handle(_ event: RoomMonitor.Event) {
        switch event {
        case .ready:
            connectionState = .connected

        case .failed(let reason):
            connectionState = .disconnected(reason: reason)

        case .heartbeat(let seq):
            // 心跳每 5 秒一条，全量落盘会让日志涨一个数量级。
            // 这里按 30 秒聚合一次，保住时间线又不淹没排查信息。
            let now = Date()
            if now.timeIntervalSince(lastHeartbeatLogAt) >= 30 {
                lastHeartbeatLogAt = now
                Log.shared.debug("app.heartbeat", ["rawSeq": seq, "feedCount": subtitleFeed.count])
            }

        case .seats(let seatSnapshots):
            micSeatCount = seatSnapshots.count
            var hashes: [String: String] = [:]
            for seat in seatSnapshots where !seat.avatarHash.isEmpty {
                hashes[seat.nickname] = seat.avatarHash
            }
            let outputs = engine.handleSeats(
                nicknames: seatSnapshots.map(\.nickname),
                avatarHashes: hashes
            )
            apply(outputs)
            refreshSeats(seatSnapshots)
            // 只记计数与匹配结果，不记昵称内容
            Log.shared.debug("app.seats", [
                "count": seatSnapshots.count,
                "targetOnMic": currentTargets.filter { target in
                    seatSnapshots.contains { SubtitleDeduplicator.normalizeKey($0.nickname) == SubtitleDeduplicator.normalizeKey(target.nickname) }
                }.count
            ])

        case .subtitles(let snapshot):
            // 实时字幕流：直接用容器里的完整行，与直播间显示一致
            refreshFeed(from: snapshot)

            // 判定谁「开始说话了」
            let speeches = speakerTracker.process(snapshot)
            for speech in speeches {
                apply(engine.handleSubtitle(nickname: speech.nickname))
            }
            if !speeches.isEmpty {
                let hit = currentTargets.contains {
                    SubtitleDeduplicator.normalizeKey($0.nickname) == SubtitleDeduplicator.normalizeKey(speeches[0].nickname)
                }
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
            refreshSeats()
        }
    }

    /// 用字幕快照刷新实时字幕流。
    ///
    /// 展示的是**容器里的完整行**，与直播间所见一致。
    private func refreshFeed(from snapshot: SubtitleSnapshot) {
        let lines = snapshot.lines
        guard !lines.isEmpty else { return }

        var entries: [FeedEntry] = []
        // 取最后 4 行，新的在上
        for line in lines.suffix(4) {
            let isTarget = currentTargets.contains {
                SubtitleDeduplicator.normalizeKey($0.nickname) == SubtitleDeduplicator.normalizeKey(line.nickname)
            }
            entries.append(FeedEntry(
                // ID 用「昵称 + 正文」的内容哈希，保证同一行在多次刷新间 ID 稳定，
                // 否则 SwiftUI 会认为是新条目，导致列表闪烁与滚动跳动。
                id: line.identity.hashValue,
                nickname: line.nickname,
                body: line.body,
                isTarget: isTarget,
                timestamp: Date()
            ))
        }
        subtitleFeed = entries
    }

    /// 刷新麦位网格数据。
    private func refreshSeats(_ snapshots: [SeatSnapshot]? = nil) {
        let source = snapshots ?? lastSeatSnapshots
        guard !source.isEmpty else { return }
        lastSeatSnapshots = source

        // 正在说话的人可能有多个（多人可同时开口），用集合而不是单个人。
        let speakingKeys = Set(speakerTracker.recentSpeakers(at: Date()).map {
            SubtitleDeduplicator.normalizeKey($0)
        })
        seats = source.map { seat in
            let key = SubtitleDeduplicator.normalizeKey(seat.nickname)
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
                isFollowed: !seat.isMasked && currentTargets.contains {
                    SubtitleDeduplicator.normalizeKey($0.nickname) == key
                },
                isMasked: seat.isMasked
            )
        }
    }

    private func apply(_ outputs: [MonitorEngine.Output]) {
        for output in outputs {
            switch output {
            case .notify(let targetNickname):
                sendNotification(for: targetNickname, unverified: false)
                appendEvent(nickname: targetNickname, unverified: false)
                refreshTargetStates()

            case .onMicOnly(let targetNickname):
                sendNotification(for: targetNickname, unverified: true)
                appendEvent(nickname: targetNickname, unverified: true)
                refreshTargetStates()

            case .stateChanged:
                refreshTargetStates()

            case .subtitleAvailabilityChanged(let available):
                subtitleAvailable = available
                refreshTargetStates()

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

    private func appendEvent(nickname: String, unverified: Bool) {
        eventSeq += 1
        events.insert(
            TriggerEvent(id: eventSeq, nickname: nickname, timestamp: Date(), unverified: unverified),
            at: 0
        )
        if events.count > 5 {
            events.removeLast(events.count - 5)
        }
    }

    private func refreshTargetStates() {
        targetStates = currentTargets.map { target in
            TargetStateEntry(
                id: target.nickname,
                nickname: target.nickname,
                state: engine.state(for: target.nickname),
                cooldownRemaining: engine.cooldownRemaining(for: target.nickname)
            )
        }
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

    private func tick() {
        let outputs = engine.tick()
        if !outputs.isEmpty {
            apply(outputs)
        }
        // 免打扰时段是按分钟变化的，需要定时刷新状态
        let quiet = config.isInQuietPeriod()
        if quiet != inQuietPeriod {
            inQuietPeriod = quiet
        }
        // 冷却倒计时需要秒级刷新 UI
        if engine.targets.contains(where: { engine.cooldownRemaining(for: $0.nickname) > 0 }) {
            refreshTargetStates()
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
    /// 「不发送通知」是另一件事，由免打扰时段负责，两者互不干扰。
    func toggleMute() {
        config.muted.toggle()
        muted = config.muted
        monitor.setMuted(muted)
        persistConfig()
        Log.shared.info("app.mute", ["muted": muted])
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

    // MARK: - 直播间增删改

    /// 添加直播间。roomId 支持房间号或完整链接。
    @discardableResult
    func addRoom(roomId rawInput: String, title: String) -> Bool {
        guard let roomId = RoomMonitor.normalizeRoomId(rawInput) else { return false }
        guard !config.rooms.contains(where: { $0.roomId == roomId }) else { return false }
        let room = RoomConfig(roomId: roomId, title: title.isEmpty ? roomId : title, targets: [])
        config.rooms.append(room)
        if config.activeRoomId == nil {
            config.activeRoomId = roomId
        }
        persistConfig()
        return true
    }

    /// 修改直播间
    func updateRoom(roomId: String, title: String, enabled: Bool) {
        config.rooms = config.rooms.map { room in
            guard room.roomId == roomId else { return room }
            var updated = room
            updated.title = title.isEmpty ? room.roomId : title
            updated.enabled = enabled
            return updated
        }
        persistConfig()
        if roomId == config.activeRoomId {
            refreshTargetStates()
        }
    }

    /// 删除直播间。删除当前房间时自动切到下一个。
    func deleteRoom(roomId: String) {
        config.rooms.removeAll { $0.roomId == roomId }
        if config.activeRoomId == roomId {
            config.activeRoomId = config.rooms.first?.roomId
        }
        persistConfig()
        if config.activeRoomId == roomId || config.activeRoom == nil {
            connectActiveRoom()
        } else {
            // 切换到新房间
            connectActiveRoom()
        }
    }

    /// 切换直播间
    func switchRoom(to roomId: String) {
        guard roomId != self.roomId else { return }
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
        guard !room.targets.contains(where: { $0.nickname == trimmed }) else { return false }

        room.targets.append(TargetConfig(nickname: trimmed, note: note))
        config.rooms = config.rooms.map { $0.roomId == room.roomId ? room : $0 }
        persistConfig()

        engine.updateTargets(room.targets)
        refreshTargetStates()
        refreshSeats()
        Log.shared.info("app.target.added")
        return true
    }

    /// 修改关注对象（昵称或备注）
    func updateTarget(oldNickname: String, newNickname: String, note: String?) {
        guard var room = config.activeRoom else { return }
        let trimmed = newNickname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        room.targets = room.targets.map { target in
            guard target.nickname == oldNickname else { return target }
            var updated = target
            updated.nickname = trimmed
            updated.note = note
            // 改名后原头像 hash 已不可靠，清掉重新学
            updated.avatarHash = nil
            return updated
        }
        config.rooms = config.rooms.map { $0.roomId == room.roomId ? room : $0 }
        persistConfig()

        engine.updateTargets(room.targets)
        refreshTargetStates()
    }

    /// 删除关注对象
    func removeTarget(nickname: String) {
        guard var room = config.activeRoom else { return }
        room.targets.removeAll { $0.nickname == nickname }
        config.rooms = config.rooms.map { $0.roomId == room.roomId ? room : $0 }
        persistConfig()

        engine.updateTargets(room.targets)
        refreshTargetStates()
        refreshSeats()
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
