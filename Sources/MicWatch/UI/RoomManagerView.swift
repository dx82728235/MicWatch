import SwiftUI

/// 关注对象的编辑行：重命名 + 删除。
struct TargetEditRow: View {
    let nickname: String
    let onRename: (String) -> Void
    let onDelete: () -> Void

    @State private var newName: String = ""
    @State private var isConfirmingDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("昵称", text: $newName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onAppear { newName = nickname }

                Button("保存") {
                    let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed != nickname else { return }
                    onRename(trimmed)
                }
                .buttonStyle(.bordered)
                .font(.system(size: 11))
                .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || newName == nickname)
            }

            if isConfirmingDelete {
                HStack(spacing: 6) {
                    Text("确认删除「\(nickname)」？")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.Palette.danger)
                    Spacer(minLength: 4)
                    Button("取消") { isConfirmingDelete = false }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                    Button("删除") { onDelete() }
                        .buttonStyle(.bordered)
                        .font(.system(size: 11))
                }
            } else {
                Button {
                    isConfirmingDelete = true
                } label: {
                    Text("删除")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.Palette.danger)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.leading, 35)
        .padding(.bottom, 4)
    }
}

/// 直播间管理：增删改 + 切换。
struct RoomManagerView: View {
    @EnvironmentObject private var state: AppState

    @State private var newRoomId: String = ""
    @State private var newRoomTitle: String = ""
    @State private var editingRoomId: String?
    @State private var editingTitle: String = ""
    @State private var deletingRoomId: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button {
                    state.isManagingRooms = false
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.Palette.info)

                Text("直播间")
                    .font(.system(size: 14, weight: .medium))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(state.rooms) { room in
                        roomRow(room)
                    }
                }
                .padding(.horizontal, 14)
            }
            .frame(maxHeight: 210)

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 6) {
                Text("添加直播间")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                TextField("房间号或直播间链接", text: $newRoomId)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                TextField("备注名（可选）", text: $newRoomTitle)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                HStack {
                    Spacer()
                    Button("添加") {
                        guard state.addRoom(roomId: newRoomId, title: newRoomTitle) else { return }
                        newRoomId = ""
                        newRoomTitle = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .font(.system(size: 12))
                    .disabled(newRoomId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
    }

    @ViewBuilder
    private func roomRow(_ room: RoomConfig) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    state.switchRoom(to: room.roomId)
                } label: {
                    Image(systemName: state.roomId == room.roomId ? "largecircle.fill.circle" : "circle")
                        .font(.system(size: 12))
                        .foregroundStyle(state.roomId == room.roomId ? Theme.Palette.info : .secondary)
                }
                .buttonStyle(.plain)
                .help("切换到该直播间")

                VStack(alignment: .leading, spacing: 1) {
                    Text(room.title.isEmpty ? room.roomId : room.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(room.roomId)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                Button {
                    editingRoomId = room.roomId
                    editingTitle = room.title
                } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("编辑")

                Button {
                    deletingRoomId = room.roomId
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.Palette.danger)
                }
                .buttonStyle(.plain)
                .help("删除")
            }

            if editingRoomId == room.roomId {
                HStack(spacing: 6) {
                    TextField("房间名", text: $editingTitle)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    Button("保存") {
                        state.updateRoom(roomId: room.roomId, title: editingTitle, enabled: room.enabled)
                        editingRoomId = nil
                    }
                    .buttonStyle(.bordered)
                    .font(.system(size: 11))
                    Button("取消") { editingRoomId = nil }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                }
                .padding(.leading, 20)
            }

            if deletingRoomId == room.roomId {
                HStack(spacing: 6) {
                    Text("确认删除该直播间？其下的关注对象也会一并删除。")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.Palette.danger)
                    Spacer(minLength: 4)
                    Button("取消") { deletingRoomId = nil }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11))
                    Button("删除") {
                        state.deleteRoom(roomId: room.roomId)
                        deletingRoomId = nil
                    }
                    .buttonStyle(.bordered)
                    .font(.system(size: 11))
                }
                .padding(.leading, 20)
            }
        }
        .padding(.vertical, 4)
    }
}
