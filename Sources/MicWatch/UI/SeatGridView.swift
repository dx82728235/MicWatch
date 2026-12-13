import SwiftUI
import AppKit

/// 头像图片加载器（带内存缓存 + 按 URL 精确通知）。
///
/// 麦位头像来自抖音 CDN，直接用 `AsyncImage` 会有两个问题：
/// 1. 每次视图刷新都会重新发起请求（麦位快照是高频的）
/// 2. 没有占位态，图片加载期间是空白方块
///
/// 这里做一层简单缓存：同一个 URL 只下载一次，下载中显示昵称首字占位。
///
/// 关键：下载完成后必须**通知界面刷新**，否则图片永远停留在占位符。
///
/// ## 为什么用「按 URL 的版本号」而不是全局版本号
///
/// 早期实现用一个全局 `revision` 计数，任一头像下载完成就让**所有**头像视图重算。
/// 麦位有 9 个时，一次下载引发 9 次无谓重算；
/// 反复展开/折叠麦位区块时会被放大，界面明显卡顿。
/// 改成按 URL 记录版本号后，只重算真正受影响的那一个头像。
final class AvatarLoader: ObservableObject {
    static let shared = AvatarLoader()

    /// 每个 URL 的版本号。下载完成后对应 URL 的版本号 +1。
    @Published private var revisions: [String: Int] = [:]

    private let cache = NSCache<NSURL, NSImage>()
    private var inFlight: Set<String> = []
    private let lock = NSLock()

    private init() {
        cache.countLimit = 100
    }

    /// 取缓存里的头像。没有则返回 nil 并触发下载。
    func cachedImage(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    /// 取指定 URL 的版本号（视图用它建立订阅关系）
    func revision(for url: URL) -> Int {
        revisions[url.absoluteString] ?? 0
    }

    /// 下载头像
    func load(_ url: URL) {
        lock.lock()
        if inFlight.contains(url.absoluteString) {
            lock.unlock()
            return
        }
        inFlight.insert(url.absoluteString)
        lock.unlock()

        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            var image: NSImage?
            if let data {
                image = NSImage(data: data)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.lock.lock()
                self.inFlight.remove(url.absoluteString)
                self.lock.unlock()
                if let image {
                    self.cache.setObject(image, forKey: url as NSURL)
                }
                // 只通知这一个 URL 的订阅者（失败也要通知，否则占位符不会重试）
                self.revisions[url.absoluteString, default: 0] += 1
            }
        }.resume()
    }
}

/// 头像视图。有缓存显示图片，无缓存显示首字占位并后台加载。
struct AvatarView: View {
    let nickname: String
    let urlString: String
    var size: CGFloat = 30
    /// 说话高亮的描边颜色
    var ringColor: Color?
    /// 关注对象的标记色
    var isFollowed: Bool = false
    /// 昵称被平台脱敏的麦位：头像弱化显示
    var isDimmed: Bool = false

    /// 订阅加载器的版本号，下载完成后自动刷新
    @ObservedObject private var loader = AvatarLoader.shared

    var body: some View {
        ZStack {
            // 读取当前 URL 的版本号建立订阅关系：
            // 该头像下载完成后版本号变化，触发这个视图重算，显示真实头像。
            if cachedImage != nil {
                Image(nsImage: cachedImage!)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Circle()
                    .fill(Color.secondary.opacity(0.14))
                    .overlay {
                        Text(SubtitleParser.initial(for: nickname))
                            .font(.system(size: size * 0.4, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .opacity(isDimmed ? 0.45 : 1.0)
        .overlay {
            if let ringColor {
                Circle().stroke(ringColor, lineWidth: 2)
            } else if isFollowed {
                Circle().stroke(Theme.Palette.info.opacity(0.7), lineWidth: 1.5)
            }
        }
        .onAppear(perform: loadIfNeeded)
        .onChange(of: urlString) { _ in loadIfNeeded() }
    }

    private var cachedImage: NSImage? {
        guard let url = URL(string: urlString), !urlString.isEmpty else { return nil }
        // 读取版本号建立订阅：这个 URL 的图片下载完成后才会触发重算。
        _ = loader.revision(for: url)
        return AvatarLoader.shared.cachedImage(for: url)
    }

    private func loadIfNeeded() {
        guard let url = URL(string: urlString), !urlString.isEmpty else { return }
        if AvatarLoader.shared.cachedImage(for: url) == nil {
            AvatarLoader.shared.load(url)
        }
    }
}

/// 麦位网格：按直播间顺序展示当前在麦上的人。
///
/// ## 排布规则
///
/// 与直播间的实际布局一致（实测麦位坐标）：
/// ```
/// 第 1 排（y=110）：1 个大麦位（107×170）—— 主播
/// 第 2 排（y=280）：4 个（74×163）
/// 第 3 排（y=443）：4 个（74×163）
/// ```
/// 即**第一个（主播位）独自占一排**，其余每排 4 个。
/// 主播的麦位在直播间里更大更显眼，这里保持同样的层级。
///
/// - 头像在上、名字在下
/// - 正在说话的人高亮（红色描边 + 轻微放大）
/// - 我关注的人有蓝色描边
/// - 昵称被平台脱敏的麦位显示 `**`，与直播间所见一致
///
/// 用固定行结构的 `HStack` 而不是 `LazyVGrid`：
/// `LazyVGrid` 在非滚动容器里只会渲染可见部分（实测 9 个麦位只画出 2 个）。
struct SeatGridView: View {
    let seats: [AppState.SeatInfo]

    /// 主播位（第一个）独占一行
    private var hostSeat: AppState.SeatInfo? {
        seats.first
    }

    /// 其余麦位，每排 4 个（与直播间实测布局一致）
    private let perRow = 4
    /// 单元格间距
    private let spacing: CGFloat = 6

    /// 单元格宽度：面板 344pt 减去左右各 14pt 内边距 = 316pt 可用，
    /// 4 个格子 + 3 个 6pt 间距 = 316pt，正好铺满。
    ///
    /// 之前用 76pt：4×76 + 3×6 = 322pt，**超出 6pt**。
    /// 超出的部分让外层 ScrollView 出现横向滚动条，
    /// 面板随之被撑宽，展开时整个版式错位。
    static let cellWidth: CGFloat = 74
    /// 主播格宽度：与普通格同宽，保证列对齐。
    /// 头像更大（38 vs 30）来体现层级，不靠格子宽度。
    static let hostCellWidth: CGFloat = 74

    var body: some View {
        if seats.isEmpty {
            Text("麦位名单读取中…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(.vertical, 4)
        } else {
            VStack(spacing: 8) {
                // 第 1 排：主播位独自占一排
                if let hostSeat {
                    HStack(spacing: spacing) {
                        SeatCell(seat: hostSeat, isHost: true)
                        // 用固定宽度的占位块补齐，让主播位与下面各行的列对齐
                        ForEach(0..<(perRow - 1), id: \.self) { _ in
                            Color.clear.frame(width: Self.cellWidth)
                        }
                    }
                }
                // 第 2 排起：其余麦位每排 4 个
                ForEach(Array(otherRows.enumerated()), id: \.offset) { _, row in
                    HStack(spacing: spacing) {
                        ForEach(row) { seat in
                            SeatCell(seat: seat)
                        }
                        // 补齐空位，保证每行严格对齐（用固定宽度而非 Spacer）
                        if row.count < perRow {
                            ForEach(0..<(perRow - row.count), id: \.self) { _ in
                                Color.clear.frame(width: Self.cellWidth)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 4)
        }
    }

    /// 除主播位外的麦位，按每排人数切分
    private var otherRows: [[AppState.SeatInfo]] {
        let others = Array(seats.dropFirst())
        return stride(from: 0, to: others.count, by: perRow).map {
            Array(others[$0..<min($0 + perRow, others.count)])
        }
    }
}

/// 单个麦位单元格。
struct SeatCell: View {
    let seat: AppState.SeatInfo
    /// 是否是主播位（第一个麦位，直播间里更大更显眼）
    var isHost: Bool = false

    /// 头像尺寸：主播位比其他人略大，与直播间的层级一致
    private var avatarSize: CGFloat { isHost ? 38 : 30 }

    var body: some View {
        VStack(spacing: 3) {
            AvatarView(
                nickname: seat.isMasked ? "*" : seat.nickname,
                urlString: seat.avatarURL,
                size: avatarSize,
                ringColor: seat.isSpeaking ? Theme.Palette.danger : nil,
                isFollowed: seat.isFollowed,
                isDimmed: seat.isMasked
            )
            .scaleEffect(seat.isSpeaking ? 1.12 : 1.0)
            .animation(.easeOut(duration: 0.15), value: seat.isSpeaking)

            Text(seat.isMasked ? "**" : seat.nickname)
                .font(.system(size: 9, weight: isHost ? .medium : .regular))
                .foregroundStyle(seat.isSpeaking ? Theme.Palette.danger : .secondary)
                // 顺序很关键：**先限宽，再截断**。
                // 反过来写（先 lineLimit 后 frame）时 lineLimit 拿不到宽度限制，
                // 不会真的截断，长昵称就会溢出格子、盖到面板外面。
                .frame(maxWidth: .infinity)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(width: isHost ? SeatGridView.hostCellWidth : SeatGridView.cellWidth)
        .help(seat.isMasked ? "该麦位昵称已被平台脱敏" : seat.nickname)
    }
}
