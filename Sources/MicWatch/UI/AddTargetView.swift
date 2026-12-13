import SwiftUI

/// 添加关注对象面板。
/// 列出当前麦上的人供点选——昵称带 emoji，手打必然出错。
struct AddTargetView: View {
    @EnvironmentObject private var state: AppState
    @State private var manualInput: String = ""
    @State private var selected: Set<String> = []

    /// 当前麦上的人
    private var seats: [AppState.SeatInfo] {
        state.seats
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("添加关注")
                    .font(.system(size: 14, weight: .medium))
                Text("\(state.roomTitle) · 当前 \(state.micSeatCount) 人在麦上")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.top, 13)
            .padding(.bottom, 11)

            VStack(alignment: .leading, spacing: 7) {
                Text("当前在麦上 · 点选即可")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                if seats.isEmpty {
                    Text("麦位名单读取中…")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(seats) { seat in
                                SeatPickRow(
                                    nickname: seat.nickname,
                                    isSelected: selected.contains(seat.nickname)
                                ) {
                                    if selected.contains(seat.nickname) {
                                        selected.remove(seat.nickname)
                                    } else {
                                        selected.insert(seat.nickname)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 210)
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 6) {
                Text("他当前不在麦上？手动输入昵称")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("粘贴抖音昵称", text: $manualInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 13))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)

            Divider().opacity(0.6)

            HStack(spacing: 8) {
                Button("取消") {
                    state.isAddingTarget = false
                    selected.removeAll()
                    manualInput = ""
                }
                .buttonStyle(.borderless)
                .font(.system(size: 12))

                Button("添加") {
                    var added = false
                    for nickname in selected {
                        if state.addTarget(nickname: nickname) { added = true }
                    }
                    let trimmed = manualInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, state.addTarget(nickname: trimmed) { added = true }
                    guard added else { return }
                    state.isAddingTarget = false
                    selected.removeAll()
                    manualInput = ""
                }
                .buttonStyle(.borderedProminent)
                .font(.system(size: 12))
                .disabled(selected.isEmpty && manualInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }
}

struct SeatPickRow: View {
    let nickname: String
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Text(SubtitleParser.initial(for: nickname))
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 24)
                .background(Color.secondary.opacity(0.12))
                .clipShape(Circle())
                .foregroundStyle(.secondary)

            Text(nickname)
                .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                .lineLimit(1)

            Spacer(minLength: 4)

            Button(action: onTap) {
                Image(systemName: isSelected ? "plus.circle.fill" : "plus.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(isSelected ? Theme.Palette.danger : .secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Theme.Palette.danger.opacity(0.12) : .clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }
}
