import SwiftUI
import AppKit

/// 每个 URL 只允许一个下载。视图持有自己的结果，其他头像完成时不会广播刷新。
@MainActor final class AvatarLoader {
    static let shared = AvatarLoader()
    private let cache = NSCache<NSURL, NSImage>()
    private var requests: [URL: Task<NSImage?, Never>] = [:]
    private let fetch: (URL) async -> NSImage?

    init(fetch: @escaping (URL) async -> NSImage? = { url in
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
        return NSImage(data: data)
    }) {
        self.fetch = fetch
        cache.countLimit = 100
    }

    func cachedImage(for url: URL) -> NSImage? { cache.object(forKey: url as NSURL) }

    func image(for url: URL) async -> NSImage? {
        if let image = cachedImage(for: url) { return image }
        if let request = requests[url] { return await request.value }
        let request = Task { await fetch(url) }
        requests[url] = request
        let result = await request.value
        requests[url] = nil
        if let result { cache.setObject(result, forKey: url as NSURL) }
        return result
    }
}

/// 麦位跟随直播间排列。字幕从上向下追加，语音识别修订只更新原行。
struct RoomConversationView: View {
    let mainSeat: AppState.SeatInfo?
    let grid: [AppState.SeatInfo]
    let visibleEntries: ArraySlice<AppState.FeedEntry>
    let available: Bool

    init(seats: [AppState.SeatInfo], entries: [AppState.FeedEntry], available: Bool) {
        mainSeat = seats.first
        grid = Array(seats.dropFirst())
        visibleEntries = entries.suffix(2)
        self.available = available
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let mainSeat {
                    SeatCell(seat: mainSeat, featured: true, available: available)
                }
                subtitles
            }
            .padding(.horizontal, 10)
            .frame(height: 114) // 参考图高 228 px，Retina 2×。
            .background(.white.opacity(0.055))
            if !grid.isEmpty {
                SeatGridView(seats: grid, available: available)
                    .padding(.vertical, 13)
            }
        }
        .background(LinearGradient(colors: [Color(red: 0.05, green: 0.08, blue: 0.19),
                                            Color(red: 0.10, green: 0.14, blue: 0.31),
                                            Color(red: 0.07, green: 0.09, blue: 0.22)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var subtitles: some View {
        if visibleEntries.isEmpty || !available {
            Text(available ? (mainSeat == nil ? "等待麦位和字幕…" : "等待发言…") : "字幕暂停，正在检测麦位")
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.8))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                ForEach(visibleEntries) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.nickname + "：")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(item.isTarget ? Color.cyan : .white.opacity(0.66))
                            .lineLimit(1)
                        Text(verbatim: item.body)
                            .font(.system(size: 11.5, weight: item.isCurrent ? .medium : .regular))
                            .foregroundStyle(.white.opacity(item.isCurrent ? 1 : 0.84))
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: 47, alignment: .topLeading)
                    .help("\(item.nickname)：\(item.body)")
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(height: 99, alignment: .topLeading)
        }
    }
}

/// 固定列宽且末排沿左边对齐。使用非惰性行，展开后立即呈现每个麦位。
struct SeatGridView: View {
    let seats: [AppState.SeatInfo]
    let available: Bool
    static let columns = 4
    static let spacing: CGFloat = 6
    static let cellWidth = floor((Theme.panelWidth - 28 - 3 * spacing) / CGFloat(columns))

    var rows: [ArraySlice<AppState.SeatInfo>] {
        stride(from: 0, to: seats.count, by: Self.columns).map {
            seats[$0..<min($0 + Self.columns, seats.count)]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: Self.spacing) {
                    ForEach(row) { seat in
                        SeatCell(seat: seat, available: available)
                    }
                }
            }
        }
        .frame(width: Self.cellWidth * 4 + Self.spacing * 3, alignment: .leading)
    }
}

private struct SeatCell: View {
    let seat: AppState.SeatInfo
    var featured = false
    let available: Bool
    @State private var loaded: (url: URL, image: NSImage)?

    var body: some View {
        let masked = seat.isMasked
        let name = masked ? "**" : seat.nickname
        let size: CGFloat = featured ? 68 : 46
        let speaking = available && seat.isSpeaking
        let followed = seat.isFollowed
        let url = URL(string: seat.avatarURL).flatMap { ["https", "http"].contains($0.scheme?.lowercased()) ? $0 : nil }
        VStack(spacing: 6) {
            ZStack {
                if let url, let image = loaded?.url == url ? loaded?.image : AvatarLoader.shared.cachedImage(for: url) {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Circle().fill(.white.opacity(0.12))
                        .overlay(Text(SubtitleParser.initial(for: name)).font(.system(size: size * 0.38, weight: .medium)))
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(Circle().stroke(speaking ? Theme.Palette.danger : followed ? .cyan : Color(red: 0.90, green: 0.78, blue: 0.49),
                                     lineWidth: speaking || followed ? 2 : 1))
            .opacity(masked ? 0.48 : 1)
            .task(id: url) {
                guard let url else { loaded = nil; return }
                guard let image = await AvatarLoader.shared.image(for: url), !Task.isCancelled else { return }
                loaded = (url, image)
            }
            Text(verbatim: name)
                .font(.system(size: featured ? 12 : 10.5, weight: featured ? .medium : .regular))
                .foregroundStyle(followed ? Color.cyan : .white)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .foregroundStyle(.white)
        .frame(width: featured ? 84 : SeatGridView.cellWidth)
        .help(masked ? "该麦位昵称已被平台脱敏" : name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name + (speaking ? "，正在说话" : "") + (followed ? "，已关注" : ""))
    }
}
