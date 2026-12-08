import SwiftUI

struct AGYChatRootView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var pendingRewrite: RewriteDraft?
    let onJumpToReader: (String) -> Void
    let onOpenProjectDrawer: () -> Void
    let onSwitchToReader: () -> Void

    @State private var selectedEffort = "medium"
    @State private var isSubagentExpanded = false
    @FocusState private var isComposerFocused: Bool

    var body: some View {
        let p = theme.palette
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                MessageListView(
                    onJumpToReader: onJumpToReader,
                    onTapCanvas: {
                        isComposerFocused = false
                    }
                )
                .padding(.top, connection.currentSubagents.isEmpty ? 4 : 42)

                ChatComposerView(
                    selectedEffort: $selectedEffort,
                    pendingRewrite: $pendingRewrite,
                    isInputFocused: $isComposerFocused
                )

                // AGY 页常驻底部四键工具栏（位于输入框下方）：项目与对话 | 日夜模式 | 同步刷新 | 小说阅读
                HStack(spacing: 0) {
                    BottomBarActionButton(
                        icon: "folder",
                        title: "项目与对话",
                        color: p.textPrimary
                    ) {
                        isComposerFocused = false
                        onOpenProjectDrawer()
                    }

                    BottomBarActionButton(
                        icon: theme.mode == .dark ? "sun.max" : "moon.stars",
                        title: theme.mode == .dark ? "白天模式" : "黑夜模式",
                        color: p.textPrimary
                    ) {
                        theme.toggleMode()
                    }

                    BottomBarActionButton(
                        icon: "arrow.clockwise",
                        title: "同步刷新",
                        color: p.textPrimary
                    ) {
                        Task {
                            await connection.connectAndBootstrap()
                            await connection.refreshModels(force: true)
                        }
                    }

                    BottomBarActionButton(
                        icon: "book.pages",
                        title: "小说阅读",
                        color: p.textPrimary
                    ) {
                        isComposerFocused = false
                        onSwitchToReader()
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .background(p.bgSurface)
                .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
            }
            .background(p.bgCanvas)
            // 顶部留出安全区隔离，避免首条消息滚动时撞进 02:42 状态栏区域
            .clipped()

            if !connection.currentSubagents.isEmpty {
                SubagentFloatingCapsule(
                    subagents: connection.currentSubagents,
                    isExpanded: $isSubagentExpanded,
                    palette: p
                )
                .padding(.top, 6)
                .padding(.horizontal, 14)
            }
        }
        .background(p.bgCanvas.ignoresSafeArea())
    }
}

private struct SubagentFloatingCapsule: View {
    let subagents: [SubagentTaskItem]
    @Binding var isExpanded: Bool
    let palette: AntigravityPalette

    private var runningCount: Int {
        subagents.filter { $0.status == "running" }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: runningCount > 0 ? "person.2.wave.2.fill" : "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundColor(runningCount > 0 ? palette.accent : .green)
                    Text(runningCount > 0 ? "子代理 · \(runningCount) 运行中" : "子代理 · \(subagents.count) 项已完成")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(palette.textPrimary)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundColor(palette.textSecondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(palette.bgSurface.opacity(0.96))
                .overlay(Capsule().stroke(palette.borderSubtle, lineWidth: 1))
                .clipShape(Capsule())
                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(subagents) { sub in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: sub.status == "running" ? "circle.dotted" : (sub.status == "completed" ? "checkmark.circle.fill" : "xmark.circle.fill"))
                                .font(.caption)
                                .foregroundColor(sub.status == "running" ? palette.accent : (sub.status == "completed" ? .green : palette.danger))
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sub.role)
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(palette.textPrimary)
                                if !sub.summary.isEmpty {
                                    Text(sub.summary)
                                        .font(.caption2)
                                        .foregroundColor(palette.textSecondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(palette.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(10)
                .background(palette.bgSurface.opacity(0.98))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.borderSubtle, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

struct BottomBarActionButton: View {
    let icon: String
    let title: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .regular))
                    .frame(width: 24, height: 24, alignment: .center)
                Text(title)
                    .font(.system(size: 11, weight: .regular))
                    .lineLimit(1)
                    .frame(height: 14, alignment: .center)
            }
            .foregroundColor(color)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ProjectConversationDrawer: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var isOpen: Bool
    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared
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

            VStack(spacing: 10) {
                Toggle(isOn: Binding(
                    get: { keepAlive.isKeepAliveEnabled },
                    set: { keepAlive.toggleKeepAlive($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("防杀后台保活")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.textPrimary)
                        Text("定位保活并在锁屏同步进度")
                            .font(.caption2)
                            .foregroundColor(p.textSecondary)
                    }
                }
                .tint(p.accent)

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
