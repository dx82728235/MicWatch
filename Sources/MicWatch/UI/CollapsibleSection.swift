import SwiftUI

/// 可折叠区块的标题栏。
///
/// 设计：点击标题行折叠/展开。折叠时只留标题与计数。
struct CollapsibleHeader: View {
    let title: String
    /// 右侧计数，例如「9 人」
    var count: String?
    /// 右侧操作区（不参与折叠点击）
    var trailing: AnyView?
    let isCollapsed: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            // 整个标题行都可点击折叠，不只是箭头。
            // 箭头只有 9pt 宽，太难点中；标题行是可预期的点击区域。
            Button(action: onToggle) {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                        .animation(.easeOut(duration: 0.15), value: isCollapsed)
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                    if let count {
                        Text(count)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            if let trailing {
                trailing
            }
        }
    }
}

/// 折叠区块容器。折叠时不渲染内容，省去布局开销。
///
/// 用法：
/// ```swift
/// CollapsibleSection(title: "实时字幕", isCollapsed: c, onToggle: t) {
///     SubtitleFeedView()
/// }
/// ```
struct CollapsibleSection<Content: View>: View {
    let title: String
    var count: String?
    var trailing: AnyView?
    let isCollapsed: Bool
    let onToggle: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CollapsibleHeader(
                title: title,
                count: count,
                trailing: trailing,
                isCollapsed: isCollapsed,
                onToggle: onToggle
            )
            .padding(.horizontal, 14)
            .padding(.top, 9)
            .padding(.bottom, isCollapsed ? 9 : 6)

            if !isCollapsed {
                content()
            }
        }
    }
}
