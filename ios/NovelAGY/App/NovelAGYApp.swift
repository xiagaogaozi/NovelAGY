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
    @Environment(\.scenePhase) private var scenePhase

    @State private var activeScreen: ActiveScreen = {
        let saved = UserDefaults.standard.string(forKey: "novelagy.lastActiveScreen") ?? ActiveScreen.chat.rawValue
        return ActiveScreen(rawValue: saved) ?? .chat
    }()
    @State private var showReaderOverlay = false
    @State private var isProjectDrawerOpen = false
    @State private var isChapterDrawerOpen = false
    @State private var isSettingsOpen = false
    @State private var isBookshelfOpen = false
    @State private var isSearchOpen = false

    @State private var pendingRewrite: RewriteDraft?
    @State private var targetChapterHint: String?
    @State private var readerBridge = ReaderControlBridge()
    @State private var requestedPage: Int?
    @State private var requestedChapterIndex: Int?
    @State private var bookmarks: [BookmarkItem] = []
    @State private var requestedJumpLocation: SavedReadingPosition?
    @State private var activeSearchHits: [SearchResultItem] = []
    @State private var activeSearchIndex: Int = 0
    @State private var searchOriginPosition: SavedReadingPosition?

    enum ActiveScreen: String {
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
                                    showReaderOverlay = false
                                    activeScreen = .reader
                                }
                            },
                            onOpenProjectDrawer: {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                    isProjectDrawerOpen = true
                                }
                            },
                            onSwitchToReader: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showReaderOverlay = false
                                    activeScreen = .reader
                                }
                            }
                        )
                    } else {
                        NovelReaderView(
                            targetChapterHint: $targetChapterHint,
                            readerBridge: $readerBridge,
                            requestedPage: $requestedPage,
                            requestedChapterIndex: $requestedChapterIndex,
                            bookmarks: $bookmarks,
                            requestedJumpLocation: $requestedJumpLocation,
                            activeSearchHits: $activeSearchHits,
                            activeSearchIndex: $activeSearchIndex,
                            searchOriginPosition: $searchOriginPosition,
                            onSendRewriteToAGY: { draft in
                                pendingRewrite = draft
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showReaderOverlay = false
                                    activeScreen = .chat
                                }
                                Task {
                                    await connection.ensureLatestNonEmptyConversation(projectId: draft.projectId)
                                }
                            },
                            onSwitchToChat: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showReaderOverlay = false
                                    activeScreen = .chat
                                }
                            },
                            onToggleOverlay: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showReaderOverlay.toggle()
                                }
                            },
                            onOpenBookshelf: {
                                isBookshelfOpen = true
                            }
                        )
                    }
                }

                // 仅小说阅读页使用经典阅读器悬浮顶栏 & 悬浮底栏
                if activeScreen == .reader && showReaderOverlay {
                    readerOverlayView(p: p)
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

                // 侧边章节目录 & 书签抽屉（仅小说阅读页使用）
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
                        currentChapterId: readerBridge.currentChapterId,
                        bookmarks: bookmarks,
                        onSelectChapter: { ch in
                            if let idx = connection.chapters.firstIndex(where: { $0.id == ch.id }) {
                                requestedChapterIndex = idx
                            } else {
                                targetChapterHint = ch.id
                            }
                            showReaderOverlay = false
                        },
                        onSelectBookmark: { bm in
                            requestedJumpLocation = SavedReadingPosition(chapterId: bm.chapterId, charOffset: bm.charOffset)
                            showReaderOverlay = false
                        },
                        onDeleteBookmark: { bm in
                            bookmarks.removeAll { $0.id == bm.id }
                            if let pid = connection.selectedProjectId {
                                connection.saveBookmarks(bookmarks, projectId: pid)
                            }
                        }
                    )
                    .frame(width: 295)
                    .transition(.move(edge: .leading))
                    .zIndex(21)
                }
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .onChange(of: activeScreen) { newScreen in
                UserDefaults.standard.set(newScreen.rawValue, forKey: "novelagy.lastActiveScreen")
            }
            .onChange(of: scenePhase) { newPhase in
                if newPhase == .active && connection.pairing != nil {
                    Task {
                        await connection.resumeOnForeground()
                    }
                }
            }
            .sheet(isPresented: $isSettingsOpen) {
                ReaderSettingsSheet()
            }
            .sheet(isPresented: $isBookshelfOpen) {
                BookshelfSheet { proj in
                    connection.selectedProjectId = proj.id
                    activeSearchHits = []
                    searchOriginPosition = nil
                    Task {
                        await connection.refreshConversations(projectId: proj.id)
                        await connection.refreshChapters(projectId: proj.id)
                    }
                }
            }
            .sheet(isPresented: $isSearchOpen) {
                if let pid = connection.selectedProjectId {
                    FullTextSearchSheet(
                        projectId: pid,
                        onSelectHit: { hits, idx in
                            if searchOriginPosition == nil, let curCid = readerBridge.currentChapterId {
                                searchOriginPosition = SavedReadingPosition(chapterId: curCid, charOffset: readerBridge.currentCharOffset)
                            }
                            activeSearchHits = hits
                            activeSearchIndex = idx
                            let target = hits[idx]
                            requestedJumpLocation = SavedReadingPosition(chapterId: target.chapterId, charOffset: target.offset)
                            showReaderOverlay = false
                        },
                        onDidGlobalReplace: {
                            Task { await connection.refreshChapters(projectId: pid) }
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func readerOverlayView(p: AntigravityPalette) -> some View {
        VStack(spacing: 0) {
            // 小说页悬浮顶栏：左边显示书名与章节，右上角为「日夜模式」+「搜全文」
            HStack(spacing: 10) {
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
                    Text(readerBridge.currentChapterTitle.isEmpty ? "小说阅读器" : readerBridge.currentChapterTitle)
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                        .lineLimit(1)
                }

                Spacer()

                Button {
                    theme.toggleMode()
                } label: {
                    Image(systemName: theme.mode == .dark ? "sun.max" : "moon.stars")
                        .font(.system(size: 19, weight: .regular))
                        .foregroundColor(p.textPrimary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    showReaderOverlay = false
                    isSearchOpen = true
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundColor(p.textPrimary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(p.bgSurface.opacity(0.96))
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .bottom)
            .gesture(
                DragGesture(minimumDistance: 16)
                    .onEnded { val in
                        if val.translation.height < -24 {
                            withAnimation(.easeOut(duration: 0.2)) { showReaderOverlay = false }
                        }
                    }
            )

            // 中间点击即收起悬浮栏
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.2)) { showReaderOverlay = false }
                }

            // 小说页悬浮底栏：进度条 + 4 个风格统一、基线对齐的按钮
            VStack(spacing: 12) {
                if readerBridge.totalChapters > 0 {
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

                // 小说页底栏四键：章节列表 | 切换小说 | 排版设置 | AGY 对话（右下角）
                HStack(spacing: 0) {
                    BottomBarActionButton(icon: "list.bullet", title: "章节列表", color: p.textPrimary) {
                        if let pid = connection.selectedProjectId {
                            bookmarks = connection.loadBookmarks(projectId: pid)
                            Task { await connection.refreshChapters(projectId: pid) }
                        }
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            showReaderOverlay = false
                            isChapterDrawerOpen = true
                        }
                    }

                    BottomBarActionButton(icon: "books.vertical", title: "切换小说", color: p.textPrimary) {
                        isBookshelfOpen = true
                    }

                    BottomBarActionButton(icon: "textformat.size", title: "排版设置", color: p.textPrimary) {
                        isSettingsOpen = true
                    }

                    BottomBarActionButton(icon: "sparkles", title: "AGY 对话", color: p.textPrimary) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showReaderOverlay = false
                            activeScreen = .chat
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 14)
            .background(p.bgSurface.opacity(0.96))
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
            .gesture(
                DragGesture(minimumDistance: 16)
                    .onEnded { val in
                        if val.translation.height > 24 {
                            withAnimation(.easeOut(duration: 0.2)) { showReaderOverlay = false }
                        }
                    }
            )
        }
    }
}
