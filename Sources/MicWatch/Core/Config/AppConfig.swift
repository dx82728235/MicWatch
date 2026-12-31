import Foundation

/// 房间配置：一个抖音语音房 + 该房间下要盯的目标人群。
struct RoomConfig: Codable, Identifiable, Equatable {
    /// 抖音房间号（live.douyin.com/ 后面的数字）
    var roomId: String
    /// 人类可读的房间名，仅用于菜单栏展示
    var title: String
    /// 该房间内要盯的目标人
    var targets: [TargetConfig]
    /// 是否启用（可临时关闭而不删除配置）
    var enabled: Bool

    var id: String { roomId }

    init(roomId: String, title: String = "", targets: [TargetConfig] = [], enabled: Bool = true) {
        self.roomId = roomId
        self.title = title
        self.targets = targets
        self.enabled = enabled
    }

    /// 页面地址。抖音房间号既可能是长数字串，也可能是短号，统一走 web_rid。
    var pageURL: URL {
        URL(string: "https://live.douyin.com/\(roomId)")!
    }
}

/// 目标人配置。
/// 昵称是主键；抖音 ID 目前在匿名网页 DOM 中拿不到，因此作为可选的手动填写项保留。
struct TargetConfig: Codable, Identifiable, Equatable {
    /// 抖音昵称（主标识）
    var nickname: String
    /// 可选：抖音号 / sec_uid，用户手动填写
    var douyinId: String?
    /// 首次匹配成功后自动记住的头像 hash。
    /// 昵称被改时靠它仍然认出同一个人；昵称相同但头像不同则视为不同人，避免同名误报。
    var avatarHash: String?
    /// 备注，仅本地展示
    var note: String?

    var id: String { nickname }

    init(nickname: String, douyinId: String? = nil, avatarHash: String? = nil, note: String? = nil) {
        self.nickname = nickname
        self.douyinId = douyinId
        self.avatarHash = avatarHash
        self.note = note
    }
}

/// 面板模块的折叠状态。
enum PanelSection: String, Codable, CaseIterable, Equatable {
    /// 实时字幕
    case subtitles
    /// 麦上的人
    case seats
    /// 我的关注
    case targets
    /// 事件
    case events
}

/// 应用配置根对象。
struct AppConfig: Codable, Equatable {
    var version: Int
    /// 当前激活的房间 ID
    var activeRoomId: String?
    /// 所有房间配置
    var rooms: [RoomConfig]
    /// 冷却时长（秒）：目标人持续不出声满此时长后解除冷却
    var cooldownSeconds: Int
    /// 字幕不可用时是否降级为「只报上麦」
    var allowDegradedMode: Bool
    /// 是否关闭直播间播放的声音
    var muted: Bool
    /// 关注的人开始说话时是否自动恢复直播间声音
    var autoUnmuteEnabled: Bool
    /// 免打扰时段：每小时的第 `quietPeriodStartMinute` 分到下个小时的第 `quietPeriodEndMinute` 分之间不通知
    var quietPeriodStartMinute: Int
    var quietPeriodEndMinute: Int
    /// 免打扰时段是否启用
    var quietPeriodEnabled: Bool
    /// 各模块的折叠状态
    var collapsedSections: Set<String>

    static let currentVersion = 2

    init(
        version: Int = AppConfig.currentVersion,
        activeRoomId: String? = nil,
        rooms: [RoomConfig] = [],
        cooldownSeconds: Int = 120,
        allowDegradedMode: Bool = true,
        muted: Bool = false,
        autoUnmuteEnabled: Bool = false,
        quietPeriodStartMinute: Int = 58,
        quietPeriodEndMinute: Int = 1,
        quietPeriodEnabled: Bool = true,
        collapsedSections: Set<String> = []
    ) {
        self.version = version
        self.activeRoomId = activeRoomId
        self.rooms = rooms
        self.cooldownSeconds = cooldownSeconds
        self.allowDegradedMode = allowDegradedMode
        self.muted = muted
        self.autoUnmuteEnabled = autoUnmuteEnabled
        self.quietPeriodStartMinute = quietPeriodStartMinute
        self.quietPeriodEndMinute = quietPeriodEndMinute
        self.quietPeriodEnabled = quietPeriodEnabled
        self.collapsedSections = collapsedSections
    }

    var activeRoom: RoomConfig? {
        if let id = activeRoomId, let room = rooms.first(where: { $0.roomId == id && $0.enabled }) {
            return room
        }
        return rooms.first(where: \.enabled)
    }

    /// 选择一个仍启用的房间 ID；无可用房间时返回 nil。
    var normalizedActiveRoomId: String? {
        activeRoom?.roomId
    }

    /// 模块是否处于折叠状态
    func isCollapsed(_ section: PanelSection) -> Bool {
        collapsedSections.contains(section.rawValue)
    }

    /// 设置模块折叠状态，返回新配置
    func withCollapsed(_ section: PanelSection, collapsed: Bool) -> AppConfig {
        var copy = self
        if collapsed {
            copy.collapsedSections.insert(section.rawValue)
        } else {
            copy.collapsedSections.remove(section.rawValue)
        }
        return copy
    }

    /// 合并实时字幕与麦位后的共同折叠状态。
    var isRoomConversationCollapsed: Bool {
        isCollapsed(.subtitles) || isCollapsed(.seats)
    }

    /// 同步写入两个旧配置键，保证升级后旧版本仍能读到一致状态。
    func withRoomConversationCollapsed(_ collapsed: Bool) -> AppConfig {
        withCollapsed(.subtitles, collapsed: collapsed)
            .withCollapsed(.seats, collapsed: collapsed)
    }

    /// 当前是否处于免打扰时段。
    ///
    /// 规则：每小时的第 `quietPeriodStartMinute` 分（含）到下个小时的第
    /// `quietPeriodEndMinute` 分（含）之间为免打扰时段。
    /// 默认 58 → 1，即每小时 58、59、00、01 这四分钟不通知。
    ///
    /// 跨小时的判断：起始分 > 结束分时，时段跨越了小时边界。
    func isInQuietPeriod(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard quietPeriodEnabled else { return false }
        let minute = calendar.component(.minute, from: date)
        let start = quietPeriodStartMinute
        let end = quietPeriodEndMinute
        if start == end { return minute == start }
        if start < end {
            return minute >= start && minute <= end
        }
        // 跨小时：例如 58 → 1
        return minute >= start || minute <= end
    }
}

// MARK: - 向后兼容

extension AppConfig {
    /// 从磁盘解码。旧版本配置缺少新增字段时用默认值补齐，不报错。
    ///
    /// 不能依赖 `Codable` 的合成实现：它在缺字段时会直接抛 `keyNotFound`，
    /// 导致用户升级后整个配置读不出来、App 变成空白。
    enum CodingKeys: String, CodingKey {
        case version
        case activeRoomId
        case rooms
        case cooldownSeconds
        case allowDegradedMode
        case muted
        case autoUnmuteEnabled
        case quietPeriodStartMinute
        case quietPeriodEndMinute
        case quietPeriodEnabled
        case collapsedSections
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? AppConfig.currentVersion
        activeRoomId = try container.decodeIfPresent(String.self, forKey: .activeRoomId)
        rooms = try container.decodeIfPresent([RoomConfig].self, forKey: .rooms) ?? []
        cooldownSeconds = try container.decodeIfPresent(Int.self, forKey: .cooldownSeconds) ?? 120
        allowDegradedMode = try container.decodeIfPresent(Bool.self, forKey: .allowDegradedMode) ?? true
        muted = try container.decodeIfPresent(Bool.self, forKey: .muted) ?? false
        autoUnmuteEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoUnmuteEnabled) ?? false
        quietPeriodStartMinute = try container.decodeIfPresent(Int.self, forKey: .quietPeriodStartMinute) ?? 58
        quietPeriodEndMinute = try container.decodeIfPresent(Int.self, forKey: .quietPeriodEndMinute) ?? 1
        quietPeriodEnabled = try container.decodeIfPresent(Bool.self, forKey: .quietPeriodEnabled) ?? true
        collapsedSections = try container.decodeIfPresent(Set<String>.self, forKey: .collapsedSections) ?? []
    }
}
