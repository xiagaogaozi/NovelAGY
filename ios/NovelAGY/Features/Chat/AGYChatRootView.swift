import SwiftUI

struct AGYChatRootView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var pendingRewrite: RewriteDraft?
    let onJumpToReader: (String) -> Void
    let onToggleOverlay: () -> Void
    let onShowOverlay: (Bool) -> Void

    @State private var selectedEffort = "medium"
    @FocusState private var isComposerFocused: Bool

    var body: some View {
        let p = theme.palette
        VStack(spacing: 0) {
            // 顶部极简隐藏式拉手区（下拉呼出顶底栏，不占常规视觉空间）
            ZStack {
                Capsule()
                    .fill(p.textSecondary.opacity(0.28))
                    .frame(width: 36, height: 4)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 16)
            .background(p.bgCanvas)
            .contentShape(Rectangle())
            .onTapGesture {
                if isComposerFocused {
                    isComposerFocused = false
                } else {
                    onToggleOverlay()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { val in
                        if val.translation.height > 20 {
                            isComposerFocused = false
                            onShowOverlay(true)
                        } else if val.translation.height < -20 {
                            onShowOverlay(false)
                        }
                    }
            )

            MessageListView(
                onJumpToReader: onJumpToReader,
                onTapCanvas: {
                    if isComposerFocused {
                        isComposerFocused = false
                    } else {
                        onToggleOverlay()
                    }
                }
            )

            ChatComposerView(
                selectedEffort: $selectedEffort,
                pendingRewrite: $pendingRewrite,
                isInputFocused: $isComposerFocused
            )
        }
        .background(p.bgCanvas)
    }
}

struct ProjectConversationDrawer: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var isOpen: Bool
    @State private var isNewProjectSheetOpen = false
    @State private var newProjectName = ""
    @State private var projectPendingDelete: NovelProject?
    @State private var convPendingDelete: ConversationSummary?

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("小说项目与对话")
                    .font(.headline)
                    .foregroundColor(p.textPrimary)
                Spacer()
                Button {
                    isNewProjectSheetOpen = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                        .foregroundColor(p.accent)
                }
            }
            .padding(16)
            .background(p.bgSurface)

            Divider().background(p.borderSubtle)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("小说项目（一本一项目）")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.textSecondary)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)

                    ForEach(connection.projects) { proj in
                        HStack(spacing: 4) {
                            Button {
                                connection.selectedProjectId = proj.id
                                Task {
                                    await connection.refreshConversations(projectId: proj.id)
                                    await connection.refreshChapters(projectId: proj.id)
                                }
                            } label: {
                                HStack {
                                    Image(systemName: connection.selectedProjectId == proj.id ? "folder.fill" : "folder")
                                        .foregroundColor(connection.selectedProjectId == proj.id ? p.accent : p.textSecondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(proj.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundColor(p.textPrimary)
                                            .lineLimit(1)
                                        Text("\(proj.chapterCount) 章")
                                            .font(.caption2)
                                            .foregroundColor(p.textSecondary)
                                    }
                                    Spacer()
                                }
                            }
                            Button {
                                projectPendingDelete = proj
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundColor(p.textSecondary.opacity(0.75))
                                    .padding(6)
                            }
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 6)
                        .padding(.vertical, 6)
                        .background(connection.selectedProjectId == proj.id ? p.bgElevated : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .contextMenu {
                            Button(role: .destructive) {
                                projectPendingDelete = proj
                            } label: {
                                Label("删除小说项目", systemImage: "trash")
                            }
                        }
                        .padding(.horizontal, 8)
                    }

                    Divider().background(p.borderSubtle).padding(.vertical, 4)

                    HStack {
                        Text("历史对话")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.textSecondary)
                        Spacer()
                        if let pid = connection.selectedProjectId {
                            Button("+ 新建") {
                                Task {
                                    _ = await connection.createConversation(projectId: pid)
                                    withAnimation { isOpen = false }
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.accent)
                        }
                    }
                    .padding(.horizontal, 16)

                    ForEach(connection.conversations) { conv in
                        HStack(spacing: 4) {
                            Button {
                                connection.activeConversationId = conv.id
                                if let pid = connection.selectedProjectId {
                                    Task { await connection.loadConversationHistory(projectId: pid, convId: conv.id) }
                                }
                                withAnimation { isOpen = false }
                            } label: {
                                HStack {
                                    Image(systemName: "bubble.left")
                                        .font(.caption)
                                        .foregroundColor(connection.activeConversationId == conv.id ? p.accent : p.textSecondary)
                                    Text(conv.title)
                                        .font(.subheadline)
                                        .foregroundColor(p.textPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                            }
                            Button {
                                convPendingDelete = conv
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundColor(p.textSecondary.opacity(0.75))
                                    .padding(6)
                            }
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 6)
                        .padding(.vertical, 6)
                        .background(connection.activeConversationId == conv.id ? p.bgElevated : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .contextMenu {
                            Button(role: .destructive) {
                                convPendingDelete = conv
                            } label: {
                                Label("删除对话", systemImage: "trash")
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                }
            }

            Divider().background(p.borderSubtle)

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(connection.serverHostName.isEmpty ? "已连接电脑" : connection.serverHostName)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.textPrimary)
                    Text(connection.pairing?.host ?? "")
                        .font(.caption2)
                        .foregroundColor(p.textSecondary)
                }
                Spacer()
                Button("断开") {
                    connection.disconnectAndClear()
                    isOpen = false
                }
                .font(.caption)
                .foregroundColor(p.danger)
            }
            .padding(14)
            .background(p.bgSurface)
        }
        .background(p.bgCanvas)
        .sheet(isPresented: $isNewProjectSheetOpen) {
            NavigationStack {
                Form {
                    Section("小说名称（将自动创建正文、设定、文风文件夹）") {
                        TextField("例如：我的新书", text: $newProjectName)
                    }
                }
                .navigationTitle("新建小说项目")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { isNewProjectSheetOpen = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("创建") {
                            let name = newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                            newProjectName = ""
                            isNewProjectSheetOpen = false
                            Task {
                                _ = try? await connection.createProject(name: name)
                            }
                        }
                        .disabled(newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .alert("删除小说项目", isPresented: Binding(
            get: { projectPendingDelete != nil },
            set: { if !$0 { projectPendingDelete = nil } }
        ), presenting: projectPendingDelete) { proj in
            Button("取消", role: .cancel) { projectPendingDelete = nil }
            Button("确认删除", role: .destructive) {
                let targetId = proj.id
                projectPendingDelete = nil
                Task { try? await connection.deleteProject(projectId: targetId) }
            }
        } message: { proj in
            Text("确定永久删除《\(proj.name)》及其本地目录中的所有章节、设定与历史对话吗？此操作不可撤销。")
        }
        .alert("删除历史对话", isPresented: Binding(
            get: { convPendingDelete != nil },
            set: { if !$0 { convPendingDelete = nil } }
        ), presenting: convPendingDelete) { conv in
            Button("取消", role: .cancel) { convPendingDelete = nil }
            Button("删除", role: .destructive) {
                let targetConvId = conv.id
                convPendingDelete = nil
                if let pid = connection.selectedProjectId {
                    Task { try? await connection.deleteConversation(projectId: pid, convId: targetConvId) }
                }
            }
        } message: { conv in
            Text("确定删除对话“\(conv.title)”吗？")
        }
    }
}
