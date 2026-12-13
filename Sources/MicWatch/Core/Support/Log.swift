import Foundation
import os

/// 统一结构化日志。日志只写文件（滚动），不打印到 stdout 干扰菜单栏进程。
/// 严禁记录：字幕原文、目标昵称全量清单、任何用户身份标识。
/// 这里只记录事件类型与计数，需要排查时靠时间戳与房间号定位。
final class Log {
    enum Level: String {
        case debug = "DEBUG"
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    static let shared = Log()

    /// 是否允许把**内容原文**写进日志（字幕全文等）。
    ///
    /// 默认关闭。原因有两个：
    /// 1. 内容原文属于不该落盘的数据（见文件头约定）
    /// 2. 开着会让日志量涨一个数量级，把排查用的时间线冲掉
    ///
    /// 端到端验证需要比对字幕时，临时置 true 即可。
    static var contentLoggingEnabled = false

    private let queue = DispatchQueue(label: "com.micwatch.log", qos: .utility)
    private var fileURL: URL?
    private let maxBytes: Int = 4 * 1024 * 1024
    private let subsystem = "com.micwatch"

    /// 常驻文件句柄。
    ///
    /// 每写一行都 `open → write → close` 会产生三条系统调用，
    /// 在字幕快照这种高频路径上完全没必要。
    private var handle: FileHandle?

    /// 已写入字节数（内存记账）。
    ///
    /// 用它代替「每行 stat 一次磁盘」来触发轮转。
    private var writtenBytes: Int = 0

    /// ISO8601 格式化器缓存。
    ///
    /// `ISO8601DateFormatter()` 每次构造都要走一遍 ICU 的 locale 与时区表初始化，
    /// 是 Foundation 里初始化代价最高的对象之一。
    /// 实测采样火焰图里，日志热路径的绝大部分都耗在它身上。
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// 各级别的 OSLog 实例缓存。
    private static let osLogs: [Level: OSLog] = {
        var map: [Level: OSLog] = [:]
        for level in [Level.debug, .info, .warn, .error] {
            map[level] = OSLog(subsystem: "com.micwatch", category: level.rawValue)
        }
        return map
    }()

    private init() {
        fileURL = Log.defaultLogURL()
        // 启动即滚动一次，保证磁盘占用有上界
        queue.async { [weak self] in
            guard let self, let url = self.fileURL else { return }
            self.rotateIfNeeded()
            self.openHandle(at: url)
        }
    }

    static func defaultLogURL() -> URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base.appendingPathComponent("MicWatch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("micwatch.log")
    }

    func debug(_ message: String, _ fields: [String: Any] = [:]) { write(.debug, message, fields) }
    func info(_ message: String, _ fields: [String: Any] = [:]) { write(.info, message, fields) }
    func warn(_ message: String, _ fields: [String: Any] = [:]) { write(.warn, message, fields) }
    func error(_ message: String, _ fields: [String: Any] = [:]) { write(.error, message, fields) }

    private func write(_ level: Level, _ message: String, _ fields: [String: Any]) {
        var payload: [String: Any] = ["ts": Log.isoFormatter.string(from: Date()), "level": level.rawValue, "msg": message]
        for (k, v) in fields { payload[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")

        let log = Log.osLogs[level] ?? OSLog(subsystem: subsystem, category: level.rawValue)
        os_log("%{public}@", log: log, type: level == .error ? .error : .info, message)

        guard let lineData = line.data(using: .utf8) else { return }
        queue.async { [weak self] in
            self?.append(lineData)
        }
    }

    // MARK: - 写盘

    /// 追加一行。**只在写队列内调用。**
    private func append(_ data: Data) {
        guard let url = fileURL else { return }
        if handle == nil {
            openHandle(at: url)
        }
        guard let handle else {
            // 句柄拿不到时的兜底：直接写文件
            try? data.write(to: url, options: .atomic)
            return
        }
        handle.write(data)
        writtenBytes += data.count
        if writtenBytes > maxBytes {
            rotate()
        }
    }

    /// 打开（必要时创建）日志文件并定位到末尾。**只在写队列内调用。**
    private func openHandle(at url: URL) {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
        writtenBytes = fileSize(at: url)
    }

    private func fileSize(at url: URL) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? Int) ?? 0
    }

    /// 日志轮转：超过上限时把旧文件改名为 .1，只保留一代。**只在写队列内调用。**
    private func rotate() {
        guard let url = fileURL else { return }
        handle?.closeFile()
        handle = nil
        let old = url.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
        openHandle(at: url)
    }

    /// 启动时按磁盘实际大小轮转一次。**只在写队列内调用。**
    private func rotateIfNeeded() {
        guard let url = fileURL else { return }
        guard fileSize(at: url) > maxBytes else { return }
        let old = url.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: url, to: old)
    }
}
