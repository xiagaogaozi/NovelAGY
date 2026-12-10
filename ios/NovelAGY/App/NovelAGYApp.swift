import SwiftUI
import UIKit

@main
struct NovelAGYApp: App {
    @StateObject private var connection = ConnectionManager()
    @StateObject private var theme = ThemeManager()
    @StateObject private var tts = SpeechTTSManager()

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(connection)
                .environmentObject(theme)
                .environmentObject(tts)
                .preferredColorScheme(theme.preferredColorScheme)
                .background(GlobalKeyboardDismissInstaller())
        }
    }
}

private struct RootContainerView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @EnvironmentObject var tts: SpeechTTSManager
    @Environment(\.scenePhase) private var scenePhase

    @State private var activeScreen: ActiveScreen = {
        let saved = UserDefaults.standard.string(forKey: "novelagy.lastActiveScreen") ?? ActiveScreen.chat.rawValue
        return ActiveScreen(rawValue: saved) ?? .chat
    }()
    @State private var showReaderOverlay = false
    @State private var isProjectDrawerOpen = false
    @State private var chatHorizontalDrag: CGFloat = 0
    @State private var isChatHorizontalDragging = false
    @State private var readerReturnDrag: CGFloat = 0
    @State private var isReaderReturnDragging = false
    @State private var isChapterDrawerOpen = false
    @State private var isTypographySettingsOpen = false
    @State private var isReaderFunctionSettingsOpen = false
    @State private var isTTSEngineSettingsOpen = false
    @State private var isAudiobookConsoleOpen = false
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
    @State private var startTTSRequestToken: Int = 0
    @State private var isImportingExternalBook = false
    @State private var externalImportStatus: String?
    @State private var externalImportIsError = false
    @State private var cachedSafeInsets: UIEdgeInsets = .zero

    enum ActiveScreen: String {
        case chat
        case reader
    }

    private let drawerSpring = Animation.spring(response: 0.28, dampingFraction: 0.9)

    /// 沉浸阅读：在阅读页且未唤出菜单/章节目录时，隐藏顶部 iOS 系统时间与状态栏；唤出菜单时再显示
    private var shouldHideStatusBar: Bool {
        connection.pairing != nil
            && activeScreen == .reader
            && !showReaderOverlay
            && !isChapterDrawerOpen
    }

    /// 读取真实硬件屏幕安全区（即使外层视图完全忽略容器安全区，也能拿到精准的灵动岛/底部条高度）
    private var hardwareSafeArea: UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first
        return keyWindow?.safeAreaInsets ?? .zero
    }

    var body: some View {
        let p = theme.palette
        let liveInsets = hardwareSafeArea
        let safeTop = liveInsets.top > 0 ? liveInsets.top : cachedSafeInsets.top
        let safeBottom = liveInsets.bottom > 0 ? liveInsets.bottom : cachedSafeInsets.bottom

        ZStack(alignment: .leading) {
            if connection.pairing == nil {
                QRScannerView()
            } else {
                ZStack(alignment: .leading) {
                    threeLayerDrawerContainer(p: p, safeTop: safeTop, safeBottom: safeBottom)

                    // 阅读页悬浮上下栏放在裁切容器外层并直铺整屏，确保顶栏与底栏整块实心铺满状态栏/底部安全区不镂空
                    if connection.appMode == .novel && activeScreen == .reader && showReaderOverlay {
                        GeometryReader { overlayGeo in
                            readerOverlayView(
                                p: p,
                                screenWidth: max(overlayGeo.size.width, 1),
                                safeTop: max(overlayGeo.safeAreaInsets.top, safeTop),
                                safeBottom: max(overlayGeo.safeAreaInsets.bottom, safeBottom)
                            )
                        }
                        .ignoresSafeArea(.container, edges: .all)
                        .offset(x: readerReturnDrag)
                        .transition(.opacity)
                        .zIndex(12)
                    }

                    // 侧边章节目录 & 书签抽屉（仅小说阅读页使用）
                    if isChapterDrawerOpen {
                        chapterDrawerOverlay(p: p)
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
                            await connection.pullAndMergeRemoteUserState()
                        }
                    } else if newPhase == .inactive || newPhase == .background {
                        connection.flushPendingUserStateSync()
                    }
                }
                .sheet(isPresented: $isTypographySettingsOpen) {
                    ReaderSettingsSheet()
                }
                .sheet(isPresented: $isReaderFunctionSettingsOpen) {
                    ReaderFunctionSettingsSheet(
                        onStartReading: {
                            showReaderOverlay = false
                            startTTSRequestToken &+= 1
                        },
                        onOpenEngineConfig: {
                            isTTSEngineSettingsOpen = true
                        },
                        onOpenAudiobookConsole: {
                            isAudiobookConsoleOpen = true
                        }
                    )
                }
                .sheet(isPresented: $isAudiobookConsoleOpen) {
                    AudiobookColabConsoleView(
                        currentChapterId: readerBridge.currentChapterId,
                        currentChapterIndex: readerBridge.currentChapterIndex,
                        onPlayOfflineCurrentChapter: {
                            showReaderOverlay = false
                            startTTSRequestToken &+= 1
                        }
                    )
                }
                .sheet(isPresented: $isTTSEngineSettingsOpen) {
                    TTSSettingsView(
                        currentChapterId: readerBridge.currentChapterId,
                        onPlayOfflineChapter: { chId in
                            tts.config.mode = .offlineAudiobook
                            showReaderOverlay = false
                            if chId == readerBridge.currentChapterId {
                                startTTSRequestToken &+= 1
                            } else {
                                if let idx = connection.chapters.firstIndex(where: { $0.id == chId }) {
                                    requestedChapterIndex = idx
                                } else {
                                    targetChapterHint = chId
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                                    startTTSRequestToken &+= 1
                                }
                            }
                        },
                        onOpenAudiobookConsole: {
                            isAudiobookConsoleOpen = true
                        }
                    )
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

            // 外部 App 分享导入 TXT / EPUB 悬浮进度提示
            if isImportingExternalBook || externalImportStatus != nil {
                externalImportOverlay(p: p)
                    .zIndex(30)
            }
        }
        .onOpenURL { url in
            handleIncomingBookURL(url)
        }
        .onAppear {
            connection.bindStateManagers(tts: tts, theme: theme)
            let live = hardwareSafeArea
            if live.top > 0 || live.bottom > 0 {
                cachedSafeInsets = live
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    let retry = hardwareSafeArea
                    if retry.top > 0 || retry.bottom > 0 {
                        cachedSafeInsets = retry
                    }
                }
            }
        }
        .statusBarHidden(shouldHideStatusBar)
        .animation(.easeInOut(duration: 0.18), value: shouldHideStatusBar)
    }

    // MARK: - 三层常驻推拉式抽屉架构（左：项目抽屉 | 中：AGY 对话 | 右：小说阅读页 / IGS 舞台）

    @ViewBuilder
    private func threeLayerDrawerContainer(p: AntigravityPalette, safeTop: CGFloat, safeBottom: CGFloat) -> some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let drawerWidth = min(w * 0.80, 315)

            // 左侧项目抽屉展开偏移 [0, drawerWidth]
            let leftDrawerOffset: CGFloat = {
                guard activeScreen == .chat else { return 0 }
                let raw = (isProjectDrawerOpen ? drawerWidth : 0) + chatHorizontalDrag
                return max(0, min(raw, drawerWidth))
            }()
            let leftDrawerProgress = max(0, min(1, leftDrawerOffset / drawerWidth))

            // 右侧阅读页水平偏移：[0, w]（0 = 全屏阅读页，w = 完全收起在屏幕右侧）
            let readerOffsetX: CGFloat = {
                if activeScreen == .reader {
                    return max(0, min(w, readerReturnDrag))
                } else {
                    if !isProjectDrawerOpen && chatHorizontalDrag < 0 {
                        return max(0, w + chatHorizontalDrag)
                    }
                    return w
                }
            }()
            // 阅读页露出进度：0（完全隐藏在右侧）-> 1（完全铺满全屏）
            let readerVisibleProgress = max(0, min(1, 1 - (readerOffsetX / w)))
            let isReaderDragging = (activeScreen == .chat && !isProjectDrawerOpen && chatHorizontalDrag < -2)
                || (activeScreen == .reader && readerReturnDrag > 2)
            let readerCornerRadius: CGFloat = isReaderDragging ? 24 : 0

            // 中间 AGY 主层水平位移：向右拉左侧抽屉时为 +leftDrawerOffset，阅读页滑入时轻微左移产生景深视差
            let chatOffsetX: CGFloat = leftDrawerOffset - (readerVisibleProgress * w * 0.16)

            ZStack(alignment: .leading) {
                // 1. 底层左侧：项目与对话抽屉
                ProjectConversationDrawer(isOpen: $isProjectDrawerOpen, safeTop: safeTop, safeBottom: safeBottom)
                    .frame(width: drawerWidth)
                    .opacity(leftDrawerProgress > 0.01 ? 1 : 0)
                    .allowsHitTesting(activeScreen == .chat && isProjectDrawerOpen)

                // 2. 中间层：AGY 对话页（与左侧抽屉同款推拉动画 + 景深遮罩）
                ZStack {
                    AGYChatRootView(
                        pendingRewrite: $pendingRewrite,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        onJumpToReader: { chapterHint in
                            targetChapterHint = chapterHint
                            openReaderWithDrawerAnimation()
                        }
                    )

                    if leftDrawerProgress > 0.02 {
                        Color.black.opacity(Double(leftDrawerProgress) * (p.isDark ? 0.35 : 0.14))
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                withAnimation(drawerSpring) {
                                    isProjectDrawerOpen = false
                                    chatHorizontalDrag = 0
                                }
                            }
                    }

                    if readerVisibleProgress > 0.02 {
                        Color.black.opacity(Double(readerVisibleProgress) * (p.isDark ? 0.42 : 0.18))
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                }
                .background(p.bgCanvas.ignoresSafeArea())
                .clipShape(RoundedRectangle(cornerRadius: leftDrawerProgress * 26, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: leftDrawerProgress * 26, style: .continuous)
                        .stroke(p.borderSubtle.opacity(Double(leftDrawerProgress)), lineWidth: leftDrawerProgress > 0.01 ? 1 : 0)
                )
                .shadow(
                    color: Color.black.opacity(Double(leftDrawerProgress) * (p.isDark ? 0.45 : 0.16)),
                    radius: leftDrawerProgress > 0.01 ? 18 : 0,
                    x: -6,
                    y: 0
                )
                .offset(x: chatOffsetX)
                .allowsHitTesting(activeScreen == .chat)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16, coordinateSpace: .global)
                        .onChanged { value in
                            guard activeScreen == .chat else { return }
                            let dx = value.translation.width
                            let dy = value.translation.height
                            if !isChatHorizontalDragging {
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
                                let shouldClose = dx < -55 || predictedDx < -110
                                withAnimation(drawerSpring) {
                                    isProjectDrawerOpen = !shouldClose
                                    chatHorizontalDrag = 0
                                }
                            } else {
                                if dx > 65 || predictedDx > 140 {
                                    withAnimation(drawerSpring) {
                                        isProjectDrawerOpen = true
                                        chatHorizontalDrag = 0
                                    }
                                } else if dx < -(w * 0.22) || predictedDx < -(w * 0.42) {
                                    withAnimation(drawerSpring) {
                                        chatHorizontalDrag = 0
                                        showReaderOverlay = false
                                        activeScreen = .reader
                                    }
                                } else {
                                    withAnimation(drawerSpring) {
                                        chatHorizontalDrag = 0
                                    }
                                }
                            }
                        }
                )

                // 3. 顶层右侧：小说阅读页 / IGS 沉浸式 Galgame 全屏舞台（与左侧抽屉完全一致的弹簧推拉动画）
                ZStack {
                    if connection.appMode == .igs {
                        IGSRuntimesView(
                            isVisible: activeScreen == .reader,
                            onDragEdgeBack: { dx in
                                readerReturnDrag = dx
                            },
                            onEndDragEdgeBack: { dx, predictedDx in
                                if dx > w * 0.22 || predictedDx > w * 0.42 {
                                    returnToChatWithDrawerAnimation()
                                } else {
                                    withAnimation(drawerSpring) {
                                        readerReturnDrag = 0
                                    }
                                }
                            },
                            onReturnToChat: {
                                returnToChatWithDrawerAnimation()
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
                            startTTSRequestToken: $startTTSRequestToken,
                            safeTop: safeTop,
                            safeBottom: safeBottom,
                            isReaderVisible: activeScreen == .reader,
                            isOverlayShowing: showReaderOverlay,
                            onSendRewriteToAGY: { draft in
                                pendingRewrite = draft
                                returnToChatWithDrawerAnimation()
                                Task {
                                    await connection.ensureLatestNonEmptyConversation(projectId: draft.projectId)
                                }
                            },
                            onSwitchToChat: {
                                returnToChatWithDrawerAnimation()
                            },
                            onToggleOverlay: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showReaderOverlay.toggle()
                                }
                            },
                            onOpenBookshelf: {
                                isBookshelfOpen = true
                            },
                            onOpenTTSSettings: {
                                isTTSEngineSettingsOpen = true
                            }
                        )
                    }
                }
                .background(p.bgCanvas.ignoresSafeArea())
                .clipShape(RoundedRectangle(cornerRadius: readerCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: readerCornerRadius, style: .continuous)
                        .stroke(p.borderSubtle.opacity(isReaderDragging ? 1 : 0), lineWidth: isReaderDragging ? 1 : 0)
                )
                .shadow(
                    color: Color.black.opacity(p.isDark ? 0.5 : 0.18),
                    radius: 18,
                    x: -8,
                    y: 0
                )
                .offset(x: readerOffsetX)
                .allowsHitTesting(activeScreen == .reader)
            }
            .clipped()
            .background((leftDrawerProgress > 0.01 ? p.bgSurface : p.bgCanvas).ignoresSafeArea())
        }
        // 让三层抽屉画布（左抽屉、中 AGY、右阅读器/IGS）铺满整块物理屏幕，彻底移除上下原生黑边，同时保留 .keyboard 安全区
        .ignoresSafeArea(.container, edges: .all)
    }

    private func openReaderWithDrawerAnimation() {
        withAnimation(drawerSpring) {
            isProjectDrawerOpen = false
            showReaderOverlay = false
            chatHorizontalDrag = 0
            readerReturnDrag = 0
            activeScreen = .reader
        }
    }

    private func returnToChatWithDrawerAnimation() {
        isReaderReturnDragging = false
        withAnimation(drawerSpring) {
            showReaderOverlay = false
            isProjectDrawerOpen = false
            readerReturnDrag = 0
            activeScreen = .chat
        }
    }

    // MARK: - 接收其他 App 分享/用 NovelAGY 打开的 TXT / EPUB 文件

    @ViewBuilder
    private func externalImportOverlay(p: AntigravityPalette) -> some View {
        VStack {
            HStack(spacing: 10) {
                if isImportingExternalBook {
                    ProgressView()
                        .scaleEffect(0.85)
                } else {
                    Image(systemName: externalImportIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundColor(externalImportIsError ? p.danger : .green)
                }
                Text(externalImportStatus ?? "正在导入小说到书架...")
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(p.textPrimary)
                    .lineLimit(2)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(p.bgSurface.opacity(0.96))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(p.borderSubtle, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(p.isDark ? 0.45 : 0.16), radius: 12, y: 4)
            .padding(.top, 16)
            .padding(.horizontal, 20)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .allowsHitTesting(false)
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func handleIncomingBookURL(_ url: URL) {
        guard url.isFileURL else { return }
        let fileName = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        guard ext == "txt" || ext == "epub" else {
            showExternalImportResult("暂不支持导入 .\(ext) 文件，请分享 .txt 或 .epub 小说", isError: true)
            return
        }
        guard connection.pairing != nil else {
            showExternalImportResult("请先扫码连接电脑或 VPS 后再分享导入小说", isError: true)
            return
        }

        let accessed = url.startAccessingSecurityScopedResource()
        let fileData: Data
        do {
            fileData = try Data(contentsOf: url)
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            showExternalImportResult("读取文件失败：\(error.localizedDescription)", isError: true)
            return
        }
        if accessed { url.stopAccessingSecurityScopedResource() }
        // 清理系统拷贝到 Documents/Inbox 的临时副本，避免长期占用手机空间
        if url.path.contains("/Documents/Inbox/") {
            try? FileManager.default.removeItem(at: url)
        }

        withAnimation(.easeInOut(duration: 0.2)) {
            isImportingExternalBook = true
            externalImportIsError = false
            externalImportStatus = "正在导入《\(url.deletingPathExtension().lastPathComponent)》到书架..."
        }

        Task {
            do {
                let res = try await connection.importBook(fileName: fileName, data: fileData)
                isImportingExternalBook = false
                connection.selectedProjectId = res.project.id
                activeSearchHits = []
                searchOriginPosition = nil
                isBookshelfOpen = false
                openReaderWithDrawerAnimation()
                showExternalImportResult("已导入《\(res.project.name)》（共 \(res.importedChapters) 章）", isError: false)
                await connection.refreshConversations(projectId: res.project.id)
                await connection.refreshChapters(projectId: res.project.id)
            } catch {
                isImportingExternalBook = false
                showExternalImportResult("导入失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    private func showExternalImportResult(_ message: String, isError: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) {
            externalImportIsError = isError
            externalImportStatus = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if externalImportStatus == message {
                    externalImportStatus = nil
                }
            }
        }
    }

    @ViewBuilder
    private func chapterDrawerOverlay(p: AntigravityPalette) -> some View {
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
            readyAudiobookIds: connection.readyAudiobookChapterIds,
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

    @ViewBuilder
    private func readerOverlayView(p: AntigravityPalette, screenWidth: CGFloat, safeTop: CGFloat, safeBottom: CGFloat) -> some View {
        let effectiveTop = max(safeTop, 20)
        VStack(spacing: 0) {
            // 小说页悬浮顶栏：整块实心从屏幕最顶端 0pt 延伸至顶栏下缘，绝不镂空
            VStack(spacing: 0) {
                Color.clear
                    .frame(height: effectiveTop)

                HStack(spacing: 8) {
                    Button {
                        returnToChatWithDrawerAnimation()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(p.textPrimary)
                            .frame(width: 34, height: 36, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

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
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .background(p.bgSurface)
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .bottom)
            .gesture(
                DragGesture(minimumDistance: 16)
                    .onEnded { val in
                        if val.translation.height < -24 {
                            withAnimation(.easeOut(duration: 0.2)) { showReaderOverlay = false }
                        }
                    }
            )

            // 中间空白区：轻点收起顶底栏，向右拖拽跟手抽屉式滑回 AGY 页（必须使用 .global 坐标系避免 offset 反馈抖动）
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.2)) { showReaderOverlay = false }
                }
                .gesture(
                    DragGesture(minimumDistance: 14, coordinateSpace: .global)
                        .onChanged { val in
                            let dx = val.translation.width
                            let dy = val.translation.height
                            if !isReaderReturnDragging {
                                guard dx > 0 && abs(dx) > abs(dy) * 1.2 else { return }
                                isReaderReturnDragging = true
                            }
                            readerReturnDrag = max(0, dx)
                        }
                        .onEnded { val in
                            guard isReaderReturnDragging else { return }
                            isReaderReturnDragging = false
                            let dx = val.translation.width
                            let predictedDx = val.predictedEndTranslation.width
                            if dx > screenWidth * 0.22 || predictedDx > screenWidth * 0.42 {
                                returnToChatWithDrawerAnimation()
                            } else {
                                withAnimation(drawerSpring) {
                                    readerReturnDrag = 0
                                }
                            }
                        }
                )

            // 小说页悬浮底栏：进度条 + 4 个风格统一按钮（章节列表 | 切换小说 | 排版设置 | 设置）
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

                HStack(spacing: 0) {
                    BottomBarActionButton(icon: "list.bullet", title: "章节列表", color: p.textPrimary) {
                        if let pid = connection.selectedProjectId {
                            bookmarks = connection.loadBookmarks(projectId: pid)
                            if connection.chapters.isEmpty {
                                Task { await connection.refreshChapters(projectId: pid) }
                            }
                        }
                        withAnimation(drawerSpring) {
                            showReaderOverlay = false
                            isChapterDrawerOpen = true
                        }
                    }

                    BottomBarActionButton(icon: "books.vertical", title: "切换小说", color: p.textPrimary) {
                        isBookshelfOpen = true
                    }

                    BottomBarActionButton(icon: "textformat.size", title: "排版设置", color: p.textPrimary) {
                        isTypographySettingsOpen = true
                    }

                    BottomBarActionButton(icon: "gearshape", title: "设置", color: p.textPrimary) {
                        isReaderFunctionSettingsOpen = true
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 14)
            .padding(.bottom, max(safeBottom, 12) + 8)
            .background(p.bgSurface)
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

/// 全局窗口级点击空白收键盘安装器：覆盖主界面及所有 Sheet/模态弹窗；仅在键盘弹出时激活，零干扰阅读器翻页与按钮点击。
private struct GlobalKeyboardDismissInstaller: UIViewRepresentable {
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var installedWindow: UIWindow?
        private var showObserver: NSObjectProtocol?
        private var hideObserver: NSObjectProtocol?
        private var isKeyboardVisible = false

        func attachIfNeeded(to window: UIWindow?) {
            guard let window, installedWindow !== window else { return }
            installedWindow = window
            installTap(on: window)

            if showObserver == nil {
                showObserver = NotificationCenter.default.addObserver(
                    forName: UIResponder.keyboardWillShowNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    guard let self else { return }
                    self.isKeyboardVisible = true
                    for scene in UIApplication.shared.connectedScenes {
                        guard let ws = scene as? UIWindowScene else { continue }
                        for w in ws.windows where !w.isHidden {
                            let cls = NSStringFromClass(type(of: w))
                            if cls.contains("Keyboard") || cls.contains("TextEffects") { continue }
                            self.installTap(on: w)
                        }
                    }
                }
            }
            if hideObserver == nil {
                hideObserver = NotificationCenter.default.addObserver(
                    forName: UIResponder.keyboardWillHideNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.isKeyboardVisible = false
                }
            }
        }

        private func installTap(on window: UIWindow) {
            let tagName = "NovelAGY.GlobalKeyboardDismissTap"
            if window.gestureRecognizers?.contains(where: { $0.name == tagName }) == true {
                return
            }
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleWindowTap(_:)))
            tap.name = tagName
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = self
            window.addGestureRecognizer(tap)
        }

        deinit {
            if let showObserver {
                NotificationCenter.default.removeObserver(showObserver)
            }
            if let hideObserver {
                NotificationCenter.default.removeObserver(hideObserver)
            }
        }

        @objc private func handleWindowTap(_ recognizer: UITapGestureRecognizer) {
            guard isKeyboardVisible, recognizer.state == .ended else { return }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isKeyboardVisible else { return false }
            var v = touch.view
            while let cur = v {
                if cur is UITextField || cur is UITextView || cur is UISearchBar || cur is UISlider || cur is UISwitch || cur is UITextInput {
                    return false
                }
                let cls = NSStringFromClass(type(of: cur))
                if cls.contains("TextField") || cls.contains("TextView") || cls.contains("TextEditor") || cls.contains("TextLayout") || cls.contains("TextContainer") || cls.contains("Keyboard") {
                    return false
                }
                v = cur.superview
            }
            // 若点击落在当前活跃输入框（及其外扩 12pt 边距）内，绝不收起键盘，避免编辑区边缘误触
            if let win = touch.window, let activeInput = Self.findFirstResponderView(in: win) {
                let rectInWin = activeInput.convert(activeInput.bounds, to: win).insetBy(dx: -12, dy: -12)
                if rectInWin.contains(touch.location(in: win)) {
                    return false
                }
            }
            return true
        }

        private static func findFirstResponderView(in view: UIView) -> UIView? {
            if view.isFirstResponder {
                return view
            }
            for sub in view.subviews {
                if let found = findFirstResponderView(in: sub) {
                    return found
                }
            }
            return nil
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: .zero)
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        DispatchQueue.main.async {
            context.coordinator.attachIfNeeded(to: v.window)
        }
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            context.coordinator.attachIfNeeded(to: uiView.window)
        }
    }
}
