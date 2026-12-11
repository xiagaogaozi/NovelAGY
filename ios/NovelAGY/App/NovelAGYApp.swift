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

    @State private var activeScreen: ActiveScreen = ActiveScreen(rawValue: UserDefaults.standard.string(forKey: "novelagy.lastActiveScreen") ?? "") ?? .chat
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
    @State private var activeSearchIndex = 0
    @State private var searchOriginPosition: SavedReadingPosition?
    @State private var startTTSRequestToken = 0
    @State private var refreshReaderCacheToken = 0
    @State private var isRefreshingReaderCache = false
    @State private var isImportingExternalBook = false
    @State private var externalImportStatus: String?
    @State private var externalImportIsError = false
    @State private var cachedSafeInsets: UIEdgeInsets = .zero

    enum ActiveScreen: String { case chat, reader }
    private let drawerSpring = Animation.spring(response: 0.28, dampingFraction: 0.9)

    private var shouldHideStatusBar: Bool {
        connection.pairing != nil && activeScreen == .reader && !showReaderOverlay && !isChapterDrawerOpen
    }

    private var hardwareSafeArea: UIEdgeInsets {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let win = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
        return win?.safeAreaInsets ?? .zero
    }

    var body: some View {
        let p = theme.palette
        let live = hardwareSafeArea
        let safeTop = live.top > 0 ? live.top : cachedSafeInsets.top
        let safeBottom = live.bottom > 0 ? live.bottom : cachedSafeInsets.bottom

        ZStack(alignment: .leading) {
            if connection.pairing == nil {
                QRScannerView()
            } else {
                ZStack(alignment: .leading) {
                    threeLayerDrawerContainer(p: p, safeTop: safeTop, safeBottom: safeBottom)

                    if connection.appMode == .novel && activeScreen == .reader && showReaderOverlay {
                        GeometryReader { geo in
                            readerOverlayView(p: p, screenWidth: max(geo.size.width, 1), safeTop: max(geo.safeAreaInsets.top, safeTop), safeBottom: max(geo.safeAreaInsets.bottom, safeBottom))
                        }
                        .ignoresSafeArea(.container, edges: .all)
                        .offset(x: readerReturnDrag)
                        .transition(.opacity)
                        .zIndex(12)
                    }

                    if isChapterDrawerOpen { chapterDrawerOverlay(p: p) }
                }
                .background(p.bgCanvas.ignoresSafeArea())
                .onChange(of: activeScreen) { UserDefaults.standard.set($0.rawValue, forKey: "novelagy.lastActiveScreen") }
                .onChange(of: scenePhase) { phase in
                    if phase == .active && connection.pairing != nil {
                        Task { await connection.resumeOnForeground(); await connection.pullAndMergeRemoteUserState() }
                    } else if phase == .inactive || phase == .background {
                        connection.flushPendingUserStateSync()
                    }
                }
                .sheet(isPresented: $isTypographySettingsOpen) { ReaderSettingsSheet() }
                .sheet(isPresented: $isReaderFunctionSettingsOpen) {
                    ReaderFunctionSettingsSheet(
                        onStartReading: { showReaderOverlay = false; startTTSRequestToken &+= 1 },
                        onOpenEngineConfig: { isTTSEngineSettingsOpen = true },
                        onOpenAudiobookConsole: { isAudiobookConsoleOpen = true }
                    )
                }
                .sheet(isPresented: $isAudiobookConsoleOpen) {
                    AudiobookColabConsoleView(
                        currentChapterId: readerBridge.currentChapterId,
                        currentChapterIndex: readerBridge.currentChapterIndex,
                        onPlayOfflineCurrentChapter: { showReaderOverlay = false; startTTSRequestToken &+= 1 }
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
                                if let idx = connection.chapters.firstIndex(where: { $0.id == chId }) { requestedChapterIndex = idx } else { targetChapterHint = chId }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { startTTSRequestToken &+= 1 }
                            }
                        },
                        onOpenAudiobookConsole: { isAudiobookConsoleOpen = true }
                    )
                }
                .sheet(isPresented: $isBookshelfOpen) {
                    BookshelfSheet { proj in
                        connection.selectedProjectId = proj.id; activeSearchHits = []; searchOriginPosition = nil
                        Task { await connection.refreshConversations(projectId: proj.id); await connection.refreshChapters(projectId: proj.id) }
                    }
                }
                .sheet(isPresented: $isSearchOpen) {
                    if let pid = connection.selectedProjectId {
                        FullTextSearchSheet(
                            projectId: pid,
                            onSelectHit: { hits, idx in
                                if searchOriginPosition == nil, let cur = readerBridge.currentChapterId {
                                    searchOriginPosition = SavedReadingPosition(chapterId: cur, charOffset: readerBridge.currentCharOffset)
                                }
                                activeSearchHits = hits; activeSearchIndex = idx
                                requestedJumpLocation = SavedReadingPosition(chapterId: hits[idx].chapterId, charOffset: hits[idx].offset)
                                showReaderOverlay = false
                            },
                            onDidGlobalReplace: { Task { await connection.refreshChapters(projectId: pid) } }
                        )
                    }
                }
            }

            if isImportingExternalBook || externalImportStatus != nil { externalImportOverlay(p: p).zIndex(30) }
        }
        .onOpenURL { handleIncomingBookURL($0) }
        .onAppear {
            connection.bindStateManagers(tts: tts, theme: theme)
            let insets = hardwareSafeArea
            if insets.top > 0 || insets.bottom > 0 { cachedSafeInsets = insets }
            else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    let retry = hardwareSafeArea
                    if retry.top > 0 || retry.bottom > 0 { cachedSafeInsets = retry }
                }
            }
        }
        .statusBarHidden(shouldHideStatusBar)
        .animation(.easeInOut(duration: 0.18), value: shouldHideStatusBar)
    }

    // MARK: - 三层推拉式抽屉架构（左：项目抽屉 | 中：AGY 对话 | 右：阅读页 / IGS）

    @ViewBuilder
    private func threeLayerDrawerContainer(p: AntigravityPalette, safeTop: CGFloat, safeBottom: CGFloat) -> some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1), drawerW = min(w * 0.80, 315)
            let leftOff: CGFloat = activeScreen == .chat ? max(0, min((isProjectDrawerOpen ? drawerW : 0) + chatHorizontalDrag, drawerW)) : 0
            let leftProg = max(0, min(1, leftOff / drawerW))
            let readerOff: CGFloat = activeScreen == .reader ? max(0, min(w, readerReturnDrag)) : (!isProjectDrawerOpen && chatHorizontalDrag < 0 ? max(0, w + chatHorizontalDrag) : w)
            let readerProg = max(0, min(1, 1 - readerOff / w))
            let isReaderDrag = (activeScreen == .chat && !isProjectDrawerOpen && chatHorizontalDrag < -2) || (activeScreen == .reader && readerReturnDrag > 2)
            let readerR: CGFloat = isReaderDrag ? 24 : 0

            ZStack(alignment: .leading) {
                ProjectConversationDrawer(isOpen: $isProjectDrawerOpen, safeTop: safeTop, safeBottom: safeBottom)
                    .frame(width: drawerW)
                    .opacity(leftProg > 0.01 ? 1 : 0)
                    .allowsHitTesting(activeScreen == .chat && isProjectDrawerOpen)

                ZStack {
                    AGYChatRootView(pendingRewrite: $pendingRewrite, safeTop: safeTop, safeBottom: safeBottom) { hint in
                        targetChapterHint = hint; openReader()
                    }
                    if leftProg > 0.02 {
                        Color.black.opacity(Double(leftProg) * (p.isDark ? 0.35 : 0.14)).ignoresSafeArea().contentShape(Rectangle())
                            .onTapGesture { withAnimation(drawerSpring) { isProjectDrawerOpen = false; chatHorizontalDrag = 0 } }
                    }
                    if readerProg > 0.02 {
                        Color.black.opacity(Double(readerProg) * (p.isDark ? 0.42 : 0.18)).ignoresSafeArea().allowsHitTesting(false)
                    }
                }
                .background(p.bgCanvas.ignoresSafeArea())
                .clipShape(RoundedRectangle(cornerRadius: leftProg * 26, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: leftProg * 26, style: .continuous).stroke(p.borderSubtle.opacity(Double(leftProg)), lineWidth: leftProg > 0.01 ? 1 : 0))
                .shadow(color: .black.opacity(Double(leftProg) * (p.isDark ? 0.45 : 0.16)), radius: leftProg > 0.01 ? 18 : 0, x: -6)
                .offset(x: leftOff - readerProg * w * 0.16)
                .allowsHitTesting(activeScreen == .chat)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16, coordinateSpace: .global)
                        .onChanged { val in
                            guard activeScreen == .chat else { return }
                            if !isChatHorizontalDragging {
                                guard abs(val.translation.width) > abs(val.translation.height) * 1.35 else { return }
                                isChatHorizontalDragging = true
                                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                            }
                            chatHorizontalDrag = val.translation.width
                        }
                        .onEnded { val in
                            guard isChatHorizontalDragging else { return }
                            isChatHorizontalDragging = false
                            let dx = val.translation.width, pred = val.predictedEndTranslation.width
                            withAnimation(drawerSpring) {
                                if isProjectDrawerOpen {
                                    isProjectDrawerOpen = !(dx < -55 || pred < -110)
                                } else if dx > 65 || pred > 140 {
                                    isProjectDrawerOpen = true
                                } else if dx < -(w * 0.22) || pred < -(w * 0.42) {
                                    showReaderOverlay = false; activeScreen = .reader
                                }
                                chatHorizontalDrag = 0
                            }
                        }
                )

                ZStack {
                    if connection.appMode == .igs {
                        IGSRuntimesView(
                            isVisible: activeScreen == .reader,
                            onDragEdgeBack: { readerReturnDrag = $0 },
                            onEndDragEdgeBack: { dx, pred in
                                if dx > w * 0.22 || pred > w * 0.42 { returnToChat() }
                                else { withAnimation(drawerSpring) { readerReturnDrag = 0 } }
                            },
                            onReturnToChat: { returnToChat() }
                        )
                    } else {
                        NovelReaderView(
                            targetChapterHint: $targetChapterHint, readerBridge: $readerBridge,
                            requestedPage: $requestedPage, requestedChapterIndex: $requestedChapterIndex,
                            bookmarks: $bookmarks, requestedJumpLocation: $requestedJumpLocation,
                            activeSearchHits: $activeSearchHits, activeSearchIndex: $activeSearchIndex,
                            searchOriginPosition: $searchOriginPosition, startTTSRequestToken: $startTTSRequestToken,
                            refreshCacheRequestToken: $refreshReaderCacheToken, isRefreshingCache: $isRefreshingReaderCache,
                            safeTop: safeTop, safeBottom: safeBottom,
                            isReaderVisible: activeScreen == .reader, isOverlayShowing: showReaderOverlay,
                            onSendRewriteToAGY: { draft in
                                pendingRewrite = draft; returnToChat()
                                Task { await connection.ensureLatestNonEmptyConversation(projectId: draft.projectId) }
                            },
                            onSwitchToChat: { returnToChat() },
                            onToggleOverlay: { withAnimation(.easeInOut(duration: 0.2)) { showReaderOverlay.toggle() } },
                            onOpenBookshelf: { isBookshelfOpen = true },
                            onOpenTTSSettings: { isTTSEngineSettingsOpen = true }
                        )
                    }
                }
                .background(p.bgCanvas.ignoresSafeArea())
                .clipShape(RoundedRectangle(cornerRadius: readerR, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: readerR, style: .continuous).stroke(p.borderSubtle.opacity(isReaderDrag ? 1 : 0), lineWidth: isReaderDrag ? 1 : 0))
                .shadow(color: .black.opacity(p.isDark ? 0.5 : 0.18), radius: 18, x: -8)
                .offset(x: readerOff)
                .allowsHitTesting(activeScreen == .reader)
            }
            .clipped()
            .background((leftProg > 0.01 ? p.bgSurface : p.bgCanvas).ignoresSafeArea())
        }
        .ignoresSafeArea(.container, edges: .all)
    }

    private func openReader() {
        withAnimation(drawerSpring) { isProjectDrawerOpen = false; showReaderOverlay = false; chatHorizontalDrag = 0; readerReturnDrag = 0; activeScreen = .reader }
    }

    private func returnToChat() {
        isReaderReturnDragging = false
        withAnimation(drawerSpring) { showReaderOverlay = false; isProjectDrawerOpen = false; readerReturnDrag = 0; activeScreen = .chat }
    }

    // MARK: - 外部 TXT / EPUB 分享导入

    private func externalImportOverlay(p: AntigravityPalette) -> some View {
        VStack {
            HStack(spacing: 10) {
                if isImportingExternalBook { ProgressView().scaleEffect(0.85) }
                else { Image(systemName: externalImportIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill").foregroundColor(externalImportIsError ? p.danger : .green) }
                Text(externalImportStatus ?? "正在导入小说到书架...").font(.subheadline.weight(.medium)).foregroundColor(p.textPrimary).lineLimit(2)
            }
            .surfaceCard(p, radius: 14, padding: 12)
            .shadow(color: .black.opacity(p.isDark ? 0.45 : 0.16), radius: 12, y: 4)
            .padding(.top, 16).padding(.horizontal, 20)
            Spacer()
        }
        .frame(maxWidth: .infinity).allowsHitTesting(false).transition(.move(edge: .top).combined(with: .opacity))
    }

    private func handleIncomingBookURL(_ url: URL) {
        guard url.isFileURL else { return }
        let ext = url.pathExtension.lowercased()
        guard ext == "txt" || ext == "epub" else { return showImportResult("暂不支持导入 .\(ext) 文件，请分享 .txt 或 .epub", isError: true) }
        guard connection.pairing != nil else { return showImportResult("请先扫码连接主机后再分享导入小说", isError: true) }

        let accessed = url.startAccessingSecurityScopedResource()
        let fileData: Data
        do { fileData = try Data(contentsOf: url) } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            return showImportResult("读取文件失败：\(error.localizedDescription)", isError: true)
        }
        if accessed { url.stopAccessingSecurityScopedResource() }
        if url.path.contains("/Documents/Inbox/") { try? FileManager.default.removeItem(at: url) }

        withAnimation(.easeInOut(duration: 0.2)) {
            isImportingExternalBook = true; externalImportIsError = false
            externalImportStatus = "正在导入《\(url.deletingPathExtension().lastPathComponent)》到书架..."
        }
        Task {
            do {
                let res = try await connection.importBook(fileName: url.lastPathComponent, data: fileData)
                isImportingExternalBook = false; connection.selectedProjectId = res.project.id
                activeSearchHits = []; searchOriginPosition = nil; isBookshelfOpen = false; openReader()
                showImportResult("已导入《\(res.project.name)》（共 \(res.importedChapters) 章）", isError: false)
                await connection.refreshConversations(projectId: res.project.id)
                await connection.refreshChapters(projectId: res.project.id)
            } catch {
                isImportingExternalBook = false
                showImportResult("导入失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    private func showImportResult(_ msg: String, isError: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) { externalImportIsError = isError; externalImportStatus = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            withAnimation(.easeInOut(duration: 0.2)) { if externalImportStatus == msg { externalImportStatus = nil } }
        }
    }

    // MARK: - 章节抽屉与阅读器悬浮上下栏

    @ViewBuilder
    private func chapterDrawerOverlay(p: AntigravityPalette) -> some View {
        Color.black.opacity(0.45).ignoresSafeArea()
            .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { isChapterDrawerOpen = false } }.zIndex(20)
        ChapterSidebarDrawer(
            isOpen: $isChapterDrawerOpen, projectName: connection.selectedProjectId ?? "小说",
            chapters: connection.chapters, currentChapterId: readerBridge.currentChapterId,
            readyAudiobookIds: connection.readyAudiobookChapterIds, bookmarks: bookmarks,
            onSelectChapter: { ch in
                if let idx = connection.chapters.firstIndex(where: { $0.id == ch.id }) { requestedChapterIndex = idx } else { targetChapterHint = ch.id }
                showReaderOverlay = false
            },
            onSelectBookmark: { requestedJumpLocation = SavedReadingPosition(chapterId: $0.chapterId, charOffset: $0.charOffset); showReaderOverlay = false },
            onDeleteBookmark: { bm in
                bookmarks.removeAll { $0.id == bm.id }
                if let pid = connection.selectedProjectId { connection.saveBookmarks(bookmarks, projectId: pid) }
            }
        )
        .frame(width: 295).transition(.move(edge: .leading)).zIndex(21)
    }

    private func readerOverlayView(p: AntigravityPalette, screenWidth: CGFloat, safeTop: CGFloat, safeBottom: CGFloat) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                Color.clear.frame(height: max(safeTop, 20))
                HStack(spacing: 8) {
                    Button { returnToChat() } label: {
                        Image(systemName: "chevron.left").font(.system(size: 19, weight: .semibold)).foregroundColor(p.textPrimary).frame(width: 34, height: 36, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(connection.selectedProjectId ?? "未选择小说").font(.subheadline.weight(.semibold)).foregroundColor(p.textPrimary).lineLimit(1)
                            Circle().fill(connection.isConnected ? Color.green : Color.orange).frame(width: 7, height: 7)
                        }
                        Text(readerBridge.currentChapterTitle.isEmpty ? "小说阅读器" : readerBridge.currentChapterTitle).font(.caption).foregroundColor(p.textSecondary).lineLimit(1)
                    }
                    Spacer()
                    Button {
                        guard !isRefreshingReaderCache else { return }
                        refreshReaderCacheToken &+= 1
                    } label: {
                        Group {
                            if isRefreshingReaderCache {
                                ProgressView().scaleEffect(0.75).tint(p.textPrimary)
                            } else {
                                Image(systemName: "arrow.clockwise").font(.system(size: 18)).foregroundColor(p.textPrimary)
                            }
                        }
                        .frame(width: 36, height: 36).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRefreshingReaderCache)
                    .accessibilityLabel("刷新阅读缓存")
                    Button { theme.toggleMode() } label: {
                        Image(systemName: theme.mode == .dark ? "sun.max" : "moon.stars").font(.system(size: 19)).foregroundColor(p.textPrimary).frame(width: 36, height: 36).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button { showReaderOverlay = false; isSearchOpen = true } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: 18)).foregroundColor(p.textPrimary).frame(width: 36, height: 36).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
            .background(p.bgSurface)
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .bottom)
            .gesture(DragGesture(minimumDistance: 16).onEnded { if $0.translation.height < -24 { withAnimation(.easeOut(duration: 0.2)) { showReaderOverlay = false } } })

            Color.clear.contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { showReaderOverlay = false } }
                .gesture(
                    DragGesture(minimumDistance: 14, coordinateSpace: .global)
                        .onChanged { val in
                            if !isReaderReturnDragging {
                                guard val.translation.width > 0 && abs(val.translation.width) > abs(val.translation.height) * 1.2 else { return }
                                isReaderReturnDragging = true
                            }
                            readerReturnDrag = max(0, val.translation.width)
                        }
                        .onEnded { val in
                            guard isReaderReturnDragging else { return }
                            isReaderReturnDragging = false
                            if val.translation.width > screenWidth * 0.22 || val.predictedEndTranslation.width > screenWidth * 0.42 { returnToChat() }
                            else { withAnimation(drawerSpring) { readerReturnDrag = 0 } }
                        }
                )

            VStack(spacing: 12) {
                if readerBridge.totalChapters > 0 {
                    HStack(spacing: 12) {
                        Button("上一章") { if readerBridge.currentChapterIndex > 0 { requestedChapterIndex = readerBridge.currentChapterIndex - 1 } }
                            .font(.caption).disabled(readerBridge.currentChapterIndex <= 0)
                        Slider(value: Binding(get: { Double(readerBridge.currentPage) }, set: { requestedPage = Int($0) }), in: 0...Double(max(0, readerBridge.totalPages - 1)), step: 1).tint(p.accent)
                        Button("下一章") { if readerBridge.currentChapterIndex + 1 < readerBridge.totalChapters { requestedChapterIndex = readerBridge.currentChapterIndex + 1 } }
                            .font(.caption).disabled(readerBridge.currentChapterIndex + 1 >= readerBridge.totalChapters)
                    }.foregroundColor(p.textPrimary)
                }
                HStack(spacing: 0) {
                    BottomBarActionButton(icon: "list.bullet", title: "章节列表", color: p.textPrimary) {
                        if let pid = connection.selectedProjectId {
                            bookmarks = connection.loadBookmarks(projectId: pid)
                            if connection.chapters.isEmpty { Task { await connection.refreshChapters(projectId: pid) } }
                        }
                        withAnimation(drawerSpring) { showReaderOverlay = false; isChapterDrawerOpen = true }
                    }
                    BottomBarActionButton(icon: "books.vertical", title: "切换小说", color: p.textPrimary) { isBookshelfOpen = true }
                    BottomBarActionButton(icon: "textformat.size", title: "排版设置", color: p.textPrimary) { isTypographySettingsOpen = true }
                    BottomBarActionButton(icon: "gearshape", title: "设置", color: p.textPrimary) { isReaderFunctionSettingsOpen = true }
                }
            }
            .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, max(safeBottom, 12) + 8)
            .background(p.bgSurface)
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
            .gesture(DragGesture(minimumDistance: 16).onEnded { if $0.translation.height > 24 { withAnimation(.easeOut(duration: 0.2)) { showReaderOverlay = false } } })
        }
    }
}

/// 全局窗口级点击空白收键盘安装器：仅键盘弹出时生效，零干扰翻页与按钮。
private struct GlobalKeyboardDismissInstaller: UIViewRepresentable {
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var installedWindow: UIWindow?
        private var observers: [NSObjectProtocol] = []
        private var isKeyboardVisible = false

        func attachIfNeeded(to window: UIWindow?) {
            guard let window, installedWindow !== window else { return }
            installedWindow = window; installTap(on: window)
            if observers.isEmpty {
                let nc = NotificationCenter.default
                observers.append(nc.addObserver(forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    self.isKeyboardVisible = true
                    for ws in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
                        for w in ws.windows where !w.isHidden {
                            let cls = NSStringFromClass(type(of: w))
                            if !cls.contains("Keyboard") && !cls.contains("TextEffects") { self.installTap(on: w) }
                        }
                    }
                })
                observers.append(nc.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in self?.isKeyboardVisible = false })
            }
        }

        private func installTap(on window: UIWindow) {
            let tag = "NovelAGY.GlobalKeyboardDismissTap"
            guard window.gestureRecognizers?.contains(where: { $0.name == tag }) != true else { return }
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.name = tag; tap.cancelsTouchesInView = false; tap.delaysTouchesBegan = false; tap.delaysTouchesEnded = false; tap.delegate = self
            window.addGestureRecognizer(tap)
        }

        deinit { observers.forEach { NotificationCenter.default.removeObserver($0) } }

        @objc private func handleTap(_ r: UITapGestureRecognizer) {
            if isKeyboardVisible && r.state == .ended { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard isKeyboardVisible else { return false }
            var v = touch.view
            while let cur = v {
                if cur is UITextField || cur is UITextView || cur is UISearchBar || cur is UISlider || cur is UISwitch || cur is UITextInput { return false }
                let cls = NSStringFromClass(type(of: cur))
                if ["TextField", "TextView", "TextEditor", "TextLayout", "TextContainer", "Keyboard"].contains(where: cls.contains) { return false }
                v = cur.superview
            }
            if let win = touch.window, let active = Self.findFirstResponder(in: win),
               active.convert(active.bounds, to: win).insetBy(dx: -12, dy: -12).contains(touch.location(in: win)) { return false }
            return true
        }

        private static func findFirstResponder(in view: UIView) -> UIView? {
            if view.isFirstResponder { return view }
            for sub in view.subviews { if let f = findFirstResponder(in: sub) { return f } }
            return nil
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: .zero); v.isUserInteractionEnabled = false; v.backgroundColor = .clear
        DispatchQueue.main.async { context.coordinator.attachIfNeeded(to: v.window) }
        return v
    }
    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async { context.coordinator.attachIfNeeded(to: uiView.window) }
    }
}
