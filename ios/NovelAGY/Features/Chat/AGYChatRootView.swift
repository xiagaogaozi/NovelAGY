import SwiftUI

struct AGYChatRootView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var pendingRewrite: RewriteDraft?
    let onSwitchToReader: (String?) -> Void

    @State private var isDrawerOpen = false
    @State private var selectedModel = "flash"
    @State private var selectedEffort = "medium"
    @State private var isNewProjectSheetOpen = false
    @State private var newProjectName = ""

    var body: some View {
        let p = theme.palette
        ZStack(alignment: .leading) {
            VStack(spacing: 0) {
                // 顶部 Antigravity 风格导航栏
                HStack(spacing: 12) {
                    Button {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            isDrawerOpen.toggle()
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal")
                            .font(.title3)
                            .foregroundColor(p.textPrimary)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(connection.selectedProjectId ?? "未选择小说")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(p.textPrimary)
                                .lineLimit(1)
                            Circle()
                                .fill(connection.isConnected ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                        }
                        Text(currentConvTitle)
                            .font(.caption)
                            .foregroundColor(p.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button {
                        theme.toggleMode()
                    } label: {
                        Image(systemName: theme.mode == .dark ? "sun.max" : "moon.stars")
                            .font(.body)
                            .foregroundColor(p.textSecondary)
                    }

                    Button {
                        if let pid = connection.selectedProjectId {
                            Task { _ = await connection.createConversation(projectId: pid) }
                        }
                    } label: {
                        Image(systemName: "square.and.pencil")
                            .font(.body)
                            .foregroundColor(p.accent)
                    }

                    Button {
                        onSwitchToReader(nil)
                    } label: {
                        Image(systemName: "book.closed")
                            .font(.body)
                            .foregroundColor(p.textPrimary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(p.bgSurface)
                .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .bottom)

                MessageListView { chapterPath in
                    onSwitchToReader(chapterPath)
                }

                ChatComposerView(
                    selectedModel: $selectedModel,
                    selectedEffort: $selectedEffort,
                    pendingRewrite: $pendingRewrite
                )
            }
            .background(p.bgCanvas)

            if isDrawerOpen {
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.easeOut(duration: 0.2)) {
                            isDrawerOpen = false
                        }
                    }

                drawerView(p: p)
                    .frame(width: 290)
                    .transition(.move(edge: .leading))
            }
        }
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
    }

    private var currentConvTitle: String {
        if let cid = connection.activeConversationId,
           let found = connection.conversations.first(where: { $0.id == cid }) {
            return found.title
        }
        return "新对话"
    }

    @ViewBuilder
    private func drawerView(p: AntigravityPalette) -> some View {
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
                        Button {
                            connection.selectedProjectId = proj.id
                            Task { await connection.refreshConversations(projectId: proj.id) }
                        } label: {
                            HStack {
                                Image(systemName: connection.selectedProjectId == proj.id ? "folder.fill" : "folder")
                                    .foregroundColor(connection.selectedProjectId == proj.id ? p.accent : p.textSecondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(proj.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundColor(p.textPrimary)
                                    Text("\(proj.chapterCount) 章")
                                        .font(.caption2)
                                        .foregroundColor(p.textSecondary)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(connection.selectedProjectId == proj.id ? p.bgElevated : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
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
                                    withAnimation { isDrawerOpen = false }
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.accent)
                        }
                    }
                    .padding(.horizontal, 16)

                    ForEach(connection.conversations) { conv in
                        Button {
                            connection.activeConversationId = conv.id
                            if let pid = connection.selectedProjectId {
                                Task { await connection.loadConversationHistory(projectId: pid, convId: conv.id) }
                            }
                            withAnimation { isDrawerOpen = false }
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
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(connection.activeConversationId == conv.id ? p.bgElevated : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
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
                }
                .font(.caption)
                .foregroundColor(p.danger)
            }
            .padding(14)
            .background(p.bgSurface)
        }
        .background(p.bgCanvas)
    }
}
