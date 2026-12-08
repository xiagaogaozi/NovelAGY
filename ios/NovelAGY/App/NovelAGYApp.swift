import SwiftUI
import UIKit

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
    @State private var chatHorizontalDrag: CGFloat = 0
    @State private var isChatHorizontalDragging = false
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
                        chatWithGestureDrawerView(p: p)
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
                                    isProjectDrawerOpen = false
                                    activeScreen = .chat
                                }
                                Task {
                                    await connection.ensureLatestNonEmptyConversation(projectId: draft.projectId)
                                }
                            },
                            onSwitchToChat: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showReaderOverlay = false
                                    isProjectDrawerOpen = false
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

    /// 图 4 同款推拉式 AGY 页面：右滑拉出左侧「项目与对话」抽屉，左滑丝滑进入「小说阅读」页面。
    @ViewBuilder
    private func chatWithGestureDrawerView(p: AntigravityPalette) -> some View {
        GeometryReader { geo in
            let drawerWidth = min(geo.size.width * 0.80, 315)
            let rawOffset = (isProjectDrawerOpen ? drawerWidth : 0) + chatHorizontalDrag
            // 打开抽屉方向 [0, drawerWidth]；关闭状态向左滑切小说给轻微阻尼跟手反馈 [-72, 0]
            let visualOffset: CGFloat = {
                if rawOffset >= 0 {
                    return min(rawOffset, drawerWidth)
                } else {
                    return max(rawOffset * 0.35, -72)
                }
            }()
            let drawerProgress = max(0, min(1, visualOffset / drawerWidth))

            ZStack(alignment: .leading) {
                // 底层左侧：项目与对话抽屉（类似图 4 ChatGPT 侧边栏，抽屉露出时可见）
                ProjectConversationDrawer(isOpen: $isProjectDrawerOpen)
                    .frame(width: drawerWidth)
                    .opacity(drawerProgress > 0.01 ? 1 : 0)
                    .allowsHitTesting(isProjectDrawerOpen)

                // 上层主体：AGY 对话页，向右推开时呈现柔和圆角并露出右侧边缘
                ZStack {
                    AGYChatRootView(
                        pendingRewrite: $pendingRewrite,
                        onJumpToReader: { chapterHint in
                            targetChapterHint = chapterHint
                            withAnimation(.easeInOut(duration: 0.22)) {
                                isProjectDrawerOpen = false
                                showReaderOverlay = false
                                activeScreen = .reader
                            }
                        }
                    )

                    if drawerProgress > 0.02 {
                        Color.black.opacity(Double(drawerProgress) * (p.isDark ? 0.35 : 0.14))
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                                    isProjectDrawerOpen = false
                                    chatHorizontalDrag = 0
                                }
                            }
                    }
                }
                .background(p.bgCanvas.ignoresSafeArea())
                .clipShape(RoundedRectangle(cornerRadius: drawerProgress * 26, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: drawerProgress * 26, style: .continuous)
                        .stroke(p.borderSubtle.opacity(Double(drawerProgress)), lineWidth: drawerProgress > 0.01 ? 1 : 0)
                )
                .shadow(
                    color: Color.black.opacity(Double(drawerProgress) * (p.isDark ? 0.45 : 0.16)),
                    radius: drawerProgress > 0.01 ? 18 : 0,
                    x: -6,
                    y: 0
                )
                .offset(x: visualOffset)
            }
            .background((drawerProgress > 0.01 ? p.bgSurface : p.bgCanvas).ignoresSafeArea())
            .simultaneousGesture(
                DragGesture(minimumDistance: 18, coordinateSpace: .global)
                    .onChanged { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if !isChatHorizontalDragging {
                            // 仅在明显水平滑动时激活，绝不干扰消息列表上下滚动
                            guard abs(dx) > abs(dy) * 1.35 else { return }
                            isChatHorizontalDragging = true
                            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        }
                        chatHorizontalDrag = dx
                    }
                    .onEnded { value in
                        guard isChatHorizontalDragging else { return }
                        let dx = value.translation.width
                        let predictedDx = value.predictedEndTranslation.width
                        isChatHorizontalDragging = false

                        if isProjectDrawerOpen {
                            // 抽屉已打开：向左滑足够距离则关闭抽屉
                            let shouldClose = dx < -55 || predictedDx < -110
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                                isProjectDrawerOpen = !shouldClose
                                chatHorizontalDrag = 0
                            }
                        } else {
                            if dx > 65 || predictedDx > 140 {
                                // 从左向右滑：展开项目与对话抽屉
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.9)) {
                                    isProjectDrawerOpen = true
                                    chatHorizontalDrag = 0
                                }
                            } else if dx < -65 || predictedDx < -140 {
                                // 从右向左滑：进入小说阅读界面
                                chatHorizontalDrag = 0
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    showReaderOverlay = false
                                    activeScreen = .reader
                                }
                            } else {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.9)) {
                                    chatHorizontalDrag = 0
                                }
                            }
                        }
                    }
            )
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
            .background(p.bgSurface.ignoresSafeArea(edges: .top))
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
            .background(p.bgSurface.ignoresSafeArea(edges: .bottom))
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
