import SwiftUI

@main
struct NovelAGYApp: App {
    @StateObject private var connection = ConnectionManager()
    @StateObject private var theme = ThemeManager()

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(connection)
                .environmentObject(theme)
                .preferredColorScheme(theme.preferredColorScheme)
        }
    }
}

private struct RootContainerView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @State private var activeScreen: ActiveScreen = .chat
    @State private var showOverlay = false
    @State private var isProjectDrawerOpen = false
    @State private var isChapterDrawerOpen = false
    @State private var isSettingsOpen = false
    @State private var isBookshelfOpen = false

    @State private var pendingRewrite: RewriteDraft?
    @State private var targetChapterHint: String?
    @State private var readerBridge = ReaderControlBridge()
    @State private var requestedPage: Int?
    @State private var requestedChapterIndex: Int?

    enum ActiveScreen {
        case chat
        case reader
    }

    var body: some View {
        let p = theme.palette
        if connection.pairing == nil {
            QRScannerView()
        } else {
            ZStack(alignment: .leading) {
                Group {
                    if activeScreen == .chat {
                        AGYChatRootView(
                            pendingRewrite: $pendingRewrite,
                            onJumpToReader: { chapterHint in
                                targetChapterHint = chapterHint
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showOverlay = false
                                    activeScreen = .reader
                                }
                            },
                            onToggleOverlay: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showOverlay.toggle()
                                }
                            },
                            onShowOverlay: { visible in
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showOverlay = visible
                                }
                            }
                        )
                    } else {
                        NovelReaderView(
                            targetChapterHint: $targetChapterHint,
                            readerBridge: $readerBridge,
                            requestedPage: $requestedPage,
                            requestedChapterIndex: $requestedChapterIndex,
                            onSendRewriteToAGY: { draft in
                                pendingRewrite = draft
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showOverlay = false
                                    activeScreen = .chat
                                }
                            },
                            onSwitchToChat: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showOverlay = false
                                    activeScreen = .chat
                                }
                            },
                            onToggleOverlay: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showOverlay.toggle()
                                }
                            },
                            onOpenBookshelf: {
                                isBookshelfOpen = true
                            }
                        )
                    }
                }

                // 经典阅读器悬浮顶栏 & 悬浮底栏（全屏下点击居中或上下滑呼出）
                if showOverlay {
                    unifiedReaderOverlay(p: p)
                        .transition(.opacity)
                        .zIndex(10)
                }

                // 侧边小说项目与对话抽屉（仅 AGY 对话页使用）
                if isProjectDrawerOpen {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.2)) {
                                isProjectDrawerOpen = false
                            }
                        }
                        .zIndex(20)

                    ProjectConversationDrawer(isOpen: $isProjectDrawerOpen)
                        .frame(width: 295)
                        .transition(.move(edge: .leading))
                        .zIndex(21)
                }

                // 侧边章节目录抽屉（仅小说阅读页使用，与项目抽屉样式与滑出方向完全一致）
                if isChapterDrawerOpen {
                    Color.black.opacity(0.45)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.2)) {
                                isChapterDrawerOpen = false
                            }
                        }
                        .zIndex(20)

                    ChapterSidebarDrawer(
                        isOpen: $isChapterDrawerOpen,
                        projectName: connection.selectedProjectId ?? "小说",
                        chapters: connection.chapters,
                        currentChapterId: readerBridge.currentChapterId
                    ) { ch in
                        if let idx = connection.chapters.firstIndex(where: { $0.id == ch.id }) {
                            requestedChapterIndex = idx
                        } else {
                            targetChapterHint = ch.id
                        }
                        showOverlay = false
                    }
                    .frame(width: 295)
                    .transition(.move(edge: .leading))
                    .zIndex(21)
                }
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .sheet(isPresented: $isSettingsOpen) {
                ReaderSettingsSheet()
            }
            .sheet(isPresented: $isBookshelfOpen) {
                BookshelfSheet { proj in
                    connection.selectedProjectId = proj.id
                    Task {
                        await connection.refreshConversations(projectId: proj.id)
                        await connection.refreshChapters(projectId: proj.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func unifiedReaderOverlay(p: AntigravityPalette) -> some View {
        VStack(spacing: 0) {
            // 悬浮顶栏：左边为 AGY 对话 / 小说阅读切换按钮，中间为小说与当前标题，右边留空
            HStack(spacing: 12) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        activeScreen = (activeScreen == .chat) ? .reader : .chat
                        showOverlay = false
                        isProjectDrawerOpen = false
                        isChapterDrawerOpen = false
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: activeScreen == .chat ? "book.pages" : "sparkles")
                            .font(.subheadline.weight(.semibold))
                        Text(activeScreen == .chat ? "小说阅读" : "AGY 对话")
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundColor(p.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(p.bgElevated)
                    .clipShape(Capsule())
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
                    Text(overlaySubtitle)
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                        .lineLimit(1)
                }

                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(p.bgSurface.opacity(0.96))
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .bottom)
            .gesture(
                DragGesture(minimumDistance: 16)
                    .onEnded { val in
                        if val.translation.height < -24 {
                            withAnimation(.easeOut(duration: 0.2)) { showOverlay = false }
                        }
                    }
            )

            // 中间半透明点击即收起区域
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.2)) { showOverlay = false }
                }

            // 悬浮底栏
            VStack(spacing: 12) {
                if activeScreen == .reader && readerBridge.totalChapters > 0 {
                    HStack(spacing: 12) {
                        Button("上一章") {
                            if readerBridge.currentChapterIndex > 0 {
                                requestedChapterIndex = readerBridge.currentChapterIndex - 1
                            }
                        }
                        .font(.caption)
                        .disabled(readerBridge.currentChapterIndex <= 0)

                        Slider(
                            value: Binding(
                                get: { Double(readerBridge.currentPage) },
                                set: { requestedPage = Int($0) }
                            ),
                            in: 0...Double(max(0, readerBridge.totalPages - 1)),
                            step: 1
                        )
                        .tint(p.accent)

                        Button("下一章") {
                            if readerBridge.currentChapterIndex + 1 < readerBridge.totalChapters {
                                requestedChapterIndex = readerBridge.currentChapterIndex + 1
                            }
                        }
                        .font(.caption)
                        .disabled(readerBridge.currentChapterIndex + 1 >= readerBridge.totalChapters)
                    }
                    .foregroundColor(p.textPrimary)
                }

                if activeScreen == .reader {
                    // 小说阅读页底栏：章节列表（仅小说页显示） | 切换小说 | 排版设置 | 日夜模式
                    HStack {
                        Button {
                            if let pid = connection.selectedProjectId {
                                Task { await connection.refreshChapters(projectId: pid) }
                            }
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                showOverlay = false
                                isChapterDrawerOpen = true
                            }
                        } label: {
                            overlayTabItem(icon: "list.bullet", title: "章节列表")
                        }

                        Spacer()

                        Button {
                            isBookshelfOpen = true
                        } label: {
                            overlayTabItem(icon: "books.vertical", title: "切换小说")
                        }

                        Spacer()

                        Button {
                            isSettingsOpen = true
                        } label: {
                            overlayTabItem(icon: "textformat.size", title: "排版设置")
                        }

                        Spacer()

                        Button {
                            theme.toggleMode()
                        } label: {
                            overlayTabItem(
                                icon: theme.mode == .dark ? "sun.max" : "moon.stars",
                                title: theme.mode == .dark ? "白天模式" : "黑夜模式"
                            )
                        }
                    }
                    .foregroundColor(p.textPrimary)
                    .padding(.horizontal, 12)
                } else {
                    // AGY 对话页底栏：项目与对话（仅AGY页显示，占原章节列表位） | 新建对话 | 同步刷新 | 日夜模式
                    HStack {
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                showOverlay = false
                                isProjectDrawerOpen = true
                            }
                        } label: {
                            overlayTabItem(icon: "folder", title: "项目与对话")
                        }

                        Spacer()

                        Button {
                            if let pid = connection.selectedProjectId {
                                Task {
                                    _ = await connection.createConversation(projectId: pid)
                                    showOverlay = false
                                }
                            }
                        } label: {
                            overlayTabItem(icon: "plus.bubble", title: "新建对话")
                        }

                        Spacer()

                        Button {
                            Task {
                                await connection.connectAndBootstrap()
                                await connection.refreshModels(force: true)
                                showOverlay = false
                            }
                        } label: {
                            overlayTabItem(icon: "arrow.clockwise", title: "同步刷新")
                        }

                        Spacer()

                        Button {
                            theme.toggleMode()
                        } label: {
                            overlayTabItem(
                                icon: theme.mode == .dark ? "sun.max" : "moon.stars",
                                title: theme.mode == .dark ? "白天模式" : "黑夜模式"
                            )
                        }
                    }
                    .foregroundColor(p.textPrimary)
                    .padding(.horizontal, 12)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(p.bgSurface.opacity(0.96))
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
            .gesture(
                DragGesture(minimumDistance: 16)
                    .onEnded { val in
                        if val.translation.height > 24 {
                            withAnimation(.easeOut(duration: 0.2)) { showOverlay = false }
                        }
                    }
            )
        }
    }

    @ViewBuilder
    private func overlayTabItem(icon: String, title: String) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.body)
            Text(title)
                .font(.caption2)
        }
        .frame(minWidth: 56)
    }

    private var overlaySubtitle: String {
        if activeScreen == .reader {
            return readerBridge.currentChapterTitle.isEmpty ? "小说阅读器" : readerBridge.currentChapterTitle
        }
        if let cid = connection.activeConversationId,
           let found = connection.conversations.first(where: { $0.id == cid }) {
            return found.title
        }
        return "AGY 对话"
    }
}
