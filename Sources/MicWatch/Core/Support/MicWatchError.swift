import Foundation

/// 应用内部错误类型。所有对外暴露的错误信息都经过 `userDescription` 规范化，
/// 不会把堆栈或内部细节泄露给菜单栏 UI。
enum MicWatchError: Error, CustomStringConvertible {
    /// 配置文件无法解析
    case configCorrupted(path: String, underlying: String)
    /// 配置文件缺失
    case configMissing(path: String)
    /// 配置校验失败（启动时快速失败）
    case configInvalid(reasons: [String])
    /// 房间链接无法解析出房间号
    case invalidRoomReference(String)
    /// 目标昵称为空或格式非法
    case invalidTargetName(String)
    /// WebView 加载失败
    case pageLoadFailed(url: String, reason: String)
    /// 通知权限被拒
    case notificationPermissionDenied

    var description: String {
        switch self {
        case .configCorrupted(let path, let underlying):
            return "配置文件解析失败（\(path)）：\(underlying)"
        case .configMissing(let path):
            return "找不到配置文件：\(path)"
        case .configInvalid(let reasons):
            return "配置校验失败：\(reasons.joined(separator: "；"))"
        case .invalidRoomReference(let raw):
            return "无法从「\(raw)」解析出抖音房间号"
        case .invalidTargetName(let raw):
            return "目标昵称非法：\(raw)"
        case .pageLoadFailed(let url, let reason):
            return "房间页面加载失败（\(url)）：\(reason)"
        case .notificationPermissionDenied:
            return "系统通知权限被拒绝，请在「系统设置 → 通知」中开启"
        }
    }
}
