import SwiftUI
import AppKit

/// 主面板（DESIGN-UI.md §3）。
///
/// 结构：房间头 → 状态横幅 → 四个可折叠区块（实时字幕 / 麦上的人 / 我的关注 / 事件）→ 底部按钮行。
struct MenuPanelView: View {
    @EnvironmentObject private var state: AppState

    /// 面板最大高度。
    ///
    /// 面板高度应该**跟着内容走**：内容少就贴着内容显示，内容多才滚动。
    /// 上限取「屏幕可见高度减去菜单栏与少量余量」，
    /// 否则内容过多时 `MenuBarExtra` 的 window 面板会被顶到屏幕外
    /// （实测面板顶部被裁到 Y=-61，房间头看不见）。
    private var maxHeight: CGFloat {
        let screenHeight = NSScreen.main?.visibleFrame.height ?? 800
        // 减去菜单栏（约 24 pt）与底部余量
        return max(screenHeight - 60, 320)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if state.isManagingRooms {
                RoomManagerView()
            } else if state.isAddingTarget {
                AddTargetView()
            } else {
                mainContent
            }
        }
        .frame(width: Theme.panelWidth)
        .frame(maxHeight: maxHeight)
        .background(.regularMaterial)
    }

    /// 条件横幅。
    ///
    /// 注意：这些 `if` 必须放在独立的 `@ViewBuilder` 属性里，不能直接写进
    /// `mainContent` 的 VStack。在 macOS 13 SDK 上，VStack 里连续两个条件分支
    /// 会让 ViewBuilder 的嵌套 `_ConditionalContent` 推断链断裂，
    /// 报错却指向 VStack 的最后一个表达式（"extra argument in call"），极具误导性。
    @ViewBuilder
    private var conditionalBanners: some View {
        if state.muted {
            MutedBannerView()
        }
        if !state.subtitleAvailable {
            DegradedBannerView()
        }
        if state.inQuietPeriod {
            QuietPeriodBannerView()
        }
        if state.notificationChannel == Notifier.Channel.fallback {
            NotificationChannelNotice()
        }
    }

    private var mainContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            RoomHeaderView()
            Divider().opacity(0.6)
            conditionalBanners
            // 折叠区是唯一可伸缩的部分。
            // ScrollView 在 macOS 上的理想高度为 0，必须显式 `fixedSize`
            // 才会按内容高度收缩；再叠加上限，
            // 高度 = min(内容高, maxHeight)：内容少时贴合，超过上限才滚动。
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    contentSections
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxHeight: maxHeight)
            Divider().opacity(0.6)
            PanelFooterView()
        }
        // 整个面板不超过屏幕可用高度，
        // 否则 MenuBarExtra 的 window 会被顶到屏幕外（实测顶部裁到 Y=-61）。
        .frame(maxHeight: maxHeight)
    }

    /// 四个折叠区块。
    ///
    /// 单独抽出来是因为 SwiftUI 的 `ViewBuilder.buildBlock` 最多只支持 10 个子视图，
    /// 全部平铺在 `mainContent` 的 VStack 里会超出上限而编译失败。
    @ViewBuilder
    private var contentSections: some View {
        CollapsibleSection(
            title: "实时字幕",
            count: state.subtitleFeed.isEmpty ? nil : "\(state.subtitleFeed.count)",
            isCollapsed: state.isCollapsed(.subtitles),
            onToggle: { state.toggleCollapsed(.subtitles) }
        ) {
            SubtitleFeedView()
        }
        Divider().opacity(0.6)

        CollapsibleSection(
            title: "麦上的人",
            count: "\(state.micSeatCount)",
            isCollapsed: state.isCollapsed(.seats),
            onToggle: { state.toggleCollapsed(.seats) }
        ) {
            SeatGridView(seats: state.seats)
        }
        Divider().opacity(0.6)

        CollapsibleSection(
            title: "我的关注",
            count: "\(state.targets.count)",
            trailing: AnyView(
                Button {
                    state.isAddingTarget = true
                } label: {
                    Text("添加")
                        .font(.system(size: 12))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.Palette.info)
            ),
            isCollapsed: state.isCollapsed(.targets),
            onToggle: { state.toggleCollapsed(.targets) }
        ) {
            TargetListView()
        }
        Divider().opacity(0.6)

        CollapsibleSection(
            title: "事件",
            count: state.events.isEmpty ? nil : "\(state.events.count)",
            isCollapsed: state.isCollapsed(.events),
            onToggle: { state.toggleCollapsed(.events) }
        ) {
            EventListView()
        }
    }
}

// MARK: - ① 房间头

struct RoomHeaderView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(state.roomTitle)
                    .font(.system(size: 14, weight: .medium))
                Text(subtitleText)
                    .font(.system(size: 12))
                    .foregroundStyle(subtitleColor)
            }
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
                Text(state.connectionState.label)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 11)
        .padding(.bottom, 10)
    }

    private var subtitleText: String {
        if !state.subtitleAvailable {
            return "仅检测上麦 · 无法判断出声"
        }
        return "\(state.roomId) · \(state.micSeatCount) 人麦上"
    }

    private var subtitleColor: Color {
        state.subtitleAvailable ? .secondary : Theme.Palette.warning
    }

    private var statusColor: Color {
        switch state.connectionState {
        case .connected: return Theme.Palette.success
        case .loading: return Theme.Palette.info
        case .disconnected: return Theme.Palette.warning
        case .idle: return .secondary
        }
    }
}

// MARK: - ② 实时字幕流

struct SubtitleFeedView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("正在发生的对话")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                HStack(spacing: 5) {
                    Circle()
                        .fill(Theme.Palette.danger)
                        .frame(width: 5, height: 5)
                    Text("实时")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if state.subtitleFeed.isEmpty {
                Text(state.subtitleAvailable ? "暂无对话" : "字幕暂时没有内容")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(state.subtitleFeed) { entry in
                        HStack(alignment: .top, spacing: 0) {
                            Text("\(entry.nickname)：")
                                .font(.system(size: 13, weight: entry.isTarget ? .medium : .regular))
                                .foregroundStyle(entry.isTarget ? Theme.Palette.danger : .secondary)
                            Text(entry.body)
                                .font(.system(size: 13, weight: entry.isTarget ? .medium : .regular))
                                .foregroundStyle(entry.isTarget ? .primary : .secondary)
                                .lineLimit(3)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.25))
                        .frame(width: 2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 9)
    }
}

// MARK: - ③ 我的关注

struct TargetListView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if state.targets.isEmpty {
                emptyHint
            } else {
                ForEach(state.targetStates) { entry in
                    TargetRowView(entry: entry, cooldownTotal: state.cooldownSeconds)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    /// 还没有关注任何人时的提示。
    ///
    /// 不做成整页空状态：即使一个目标都没配，
    /// 用户仍然需要看麦位和实时字幕来确认房间配对了没有。
    ///
    /// 保持**单行**紧凑：这里原本是大图标 + 三行文案 + 按钮，
    /// 会把面板撑高近 200pt，把上面的麦位网格和字幕挤出视野。
    private var emptyHint: some View {
        HStack(spacing: 6) {
            Image(systemName: "person.badge.plus")
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.info)
            Text("填上对方昵称，他一开口就通知你")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 3)
    }
}

struct TargetRowView: View {
    @EnvironmentObject private var state: AppState
    let entry: AppState.TargetStateEntry
    /// 冷却总时长（秒），用于画进度条
    let cooldownTotal: Double
    /// 是否展开编辑操作
    @State private var isEditing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 9) {
                avatar
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.nickname)
                        .font(.system(size: 13, weight: entry.state.isSpeaking ? .medium : .regular))
                        .lineLimit(1)
                    Text(statusText)
                        .font(.system(size: 11))
                        .foregroundStyle(statusColor)
                }
                Spacer(minLength: 4)
                if entry.state.isCoolingDown {
                    Text(formattedRemaining)
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Button {
                    isEditing.toggle()
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("编辑")
            }
            if entry.state.isCoolingDown {
                cooldownBar
            }
            if isEditing {
                TargetEditRow(
                    nickname: entry.nickname,
                    onRename: { newName in
                        state.updateTarget(oldNickname: entry.nickname, newNickname: newName, note: nil)
                        isEditing = false
                    },
                    onDelete: {
                        state.removeTarget(nickname: entry.nickname)
                        isEditing = false
                    }
                )
            }
        }
        .padding(.vertical, 6)
    }

    private var avatar: some View {
        Text(initial)
            .font(.system(size: 11, weight: .medium))
            .frame(width: 26, height: 26)
            .background(avatarBackground)
            .clipShape(Circle())
            .overlay {
                if case .onMicUnverified = entry.state {
                    Circle().stroke(Theme.Palette.warning, lineWidth: 1.5)
                } else if entry.state.isSpeaking {
                    Circle().stroke(Theme.Palette.danger, lineWidth: 1.5)
                } else if entry.state.isCoolingDown {
                    Circle().stroke(Theme.Palette.info, lineWidth: 1.5)
                }
            }
            .foregroundStyle(avatarForeground)
    }

    private var initial: String {
        SubtitleParser.initial(for: entry.nickname)
    }

    private var avatarBackground: Color {
        switch entry.state {
        case .speaking: return Theme.Palette.danger.opacity(0.15)
        case .coolingDown: return Theme.Palette.info.opacity(0.15)
        case .onMicUnverified: return Theme.Palette.warning.opacity(0.15)
        default: return Color.secondary.opacity(0.12)
        }
    }

    private var avatarForeground: Color {
        switch entry.state {
        case .speaking: return Theme.Palette.danger
        case .coolingDown: return Theme.Palette.info
        case .onMicUnverified: return Theme.Palette.warning
        default: return .secondary
        }
    }

    private var statusText: String {
        switch entry.state {
        case .offMic: return "不在麦上"
        case .onMicSilent: return "在麦上"
        case .speaking: return "正在说话"
        case .coolingDown: return "冷却中"
        case .onMicUnverified: return "在麦上 · 未确认出声"
        }
    }

    private var statusColor: Color {
        switch entry.state {
        case .speaking: return Theme.Palette.danger
        case .coolingDown: return Theme.Palette.info
        case .onMicUnverified: return Theme.Palette.warning
        default: return .secondary
        }
    }

    private var formattedRemaining: String {
        let total = Int(entry.cooldownRemaining.rounded())
        return String(format: "剩 %d:%02d", total / 60, total % 60)
    }

    private var cooldownBar: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.secondary.opacity(0.15))
                    .frame(height: 2)
                Rectangle()
                    .fill(Theme.Palette.info)
                    .frame(width: geo.size.width * progressRatio, height: 2)
            }
        }
        .frame(height: 2)
        .padding(.leading, 35)
    }

    private var progressRatio: CGFloat {
        let total = max(cooldownTotal, 1)
        return CGFloat(max(0, min(1, 1 - entry.cooldownRemaining / total)))
    }
}

// MARK: - ④ 事件列表

struct EventListView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if state.events.isEmpty {
                Text("还没有触发记录")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(state.events) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                        Text(Self.timeFormatter.string(from: event.timestamp))
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Text(event.unverified ? "\(event.nickname) 已上麦" : "\(event.nickname) 开始说话")
                            .font(.system(size: 12))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 9)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
}

// MARK: - 底部按钮行

struct PanelFooterView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        HStack(spacing: 7) {
            Button {
                state.isManagingRooms = true
            } label: {
                Text("直播间")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity)

            Button {
                state.refreshRoom()
            } label: {
                Text("刷新")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity)

            Button {
                state.toggleMute()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: state.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10))
                    Text(state.muted ? "已静音" : "静音")
                        .font(.system(size: 12))
                }
            }
            .buttonStyle(.borderless)
            .foregroundStyle(state.muted ? Theme.Palette.warning : .primary)
            .frame(maxWidth: .infinity)
            .help(state.muted ? "点击恢复直播间声音" : "关闭直播间声音（不影响通知）")

            Button {
                NSApplication.shared.terminate(nil)
            } label: {
                Text("退出")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

// MARK: - 静音横幅

/// 静音状态提示。
struct MutedBannerView: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "speaker.slash.fill")
                .font(.system(size: 11))
            Text("已静音 · 直播间声音已关闭，通知照常")
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(Theme.Palette.warning)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Theme.Palette.warning.opacity(0.12))
    }
}

// MARK: - 免打扰横幅

/// 免打扰时段提示。
struct QuietPeriodBannerView: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "moon.zzz.fill")
                .font(.system(size: 11))
            Text("免打扰时段 · 暂不发送通知")
                .font(.system(size: 12))
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }
}

// MARK: - 通知通道提示

/// 通知通道提示：当前用自绘浮层而不是系统通知，必须让用户知道。
struct NotificationChannelNotice: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "bell.badge")
                .font(.system(size: 11))
            Text("系统通知不可用（需开发者签名），已改用应用内浮层提醒")
                .font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }
}

// MARK: - 降级横幅

struct DegradedBannerView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("主播可能关闭了房间字幕")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.Palette.warning)
            Text("现在只能确认谁在麦上，无法确认他是否开口。所有通知都会标注「未确认出声」。")
                .font(.system(size: 12))
                .foregroundStyle(Theme.Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.Palette.warning.opacity(0.12))
        .overlay(alignment: .top) { Divider().opacity(0.6) }
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
    }
}
