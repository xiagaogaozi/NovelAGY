import Combine
import SwiftUI
import UIKit

struct ReaderControlBridge {
    var currentChapterIndex: Int = 0
    var totalChapters: Int = 0
    var currentChapterId: String?
    var currentChapterTitle: String = ""
    var currentPage: Int = 0
    var totalPages: Int = 1
    var currentCharOffset: Int = 0
}

struct NovelReaderView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var targetChapterHint: String?
    @Binding var readerBridge: ReaderControlBridge
    @Binding var requestedPage: Int?
    @Binding var requestedChapterIndex: Int?
    @Binding var bookmarks: [BookmarkItem]
    @Binding var requestedJumpLocation: SavedReadingPosition?
    @Binding var activeSearchHits: [SearchResultItem]
    @Binding var activeSearchIndex: Int
    @Binding var searchOriginPosition: SavedReadingPosition?

    let onSendRewriteToAGY: (RewriteDraft) -> Void
    let onSwitchToChat: () -> Void
    let onToggleOverlay: () -> Void
    let onOpenBookshelf: () -> Void

    @State private var chapters: [ChapterSummary] = []
    @State private var currentChapterIndex: Int = 0
    @State private var chapterDetail: ChapterDetail?
    @State private var slices: [PageSlice] = []
    @State private var prevChapterPreload: PreloadedChapter?
    @State private var nextChapterPreload: PreloadedChapter?
    @State private var currentPage: Int = 0
    @State private var containerSize: CGSize = .zero
    @State private var isLoading = false
    @State private var bookmarkToast: String?

    @State private var manualEditPayload: TextSelectionPayload?

    private var currentHighlightRange: NSRange? {
        guard !activeSearchHits.isEmpty,
              activeSearchIndex >= 0,
              activeSearchIndex < activeSearchHits.count,
              let detail = chapterDetail else { return nil }
        let hit = activeSearchHits[activeSearchIndex]
        guard hit.chapterId == detail.id else { return nil }
        return NSRange(location: hit.offset, length: hit.length)
    }

    var body: some View {
        let p = theme.palette
        ZStack {
            p.bgCanvas.ignoresSafeArea()

            GeometryReader { geo in
                // GeometryReader 位于 SafeArea 内，不可重复扣除 safeAreaInsets；并加 ignoresSafeArea(.keyboard) 彻底防止进出编辑弹窗后半屏空白
                let pageWidth = max(100, geo.size.width - theme.horizontalPadding * 2)
                let pageHeight = max(160, geo.size.height - 56)
                let size = CGSize(width: pageWidth, height: pageHeight)

                Group {
                    if isLoading && chapterDetail == nil {
                        ProgressView("加载章节中...")
                            .foregroundColor(p.textSecondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if chapters.isEmpty {
                        emptyReaderState(p: p)
                    } else if let detail = chapterDetail {
                        if theme.pageTransition == .scroll {
                            scrollReaderView(detail: detail, p: p)
                        } else if !slices.isEmpty {
                            PageCurlContainerView(
                                chapterId: detail.id,
                                slices: slices,
                                fullChapterText: detail.content,
                                chapterTitle: detail.title,
                                currentPage: $currentPage,
                                transitionMode: theme.pageTransition,
                                horizontalPadding: theme.horizontalPadding,
                                palette: p,
                                styleSignature: theme.typographySignature,
                                isDark: theme.mode == .dark,
                                hasPreviousChapter: currentChapterIndex > 0,
                                hasNextChapter: currentChapterIndex + 1 < chapters.count,
                                prevPreload: prevChapterPreload,
                                nextPreload: nextChapterPreload,
                                isCurrentPageBookmarked: { pageIdx in
                                    isPageBookmarked(pageIndex: pageIdx)
                                },
                                highlightGlobalRange: currentHighlightRange,
                                onNeedPreviousChapter: { goPreviousChapter(jumpToLastPage: true) },
                                onNeedNextChapter: { goNextChapter() },
                                onToggleOverlay: onToggleOverlay,
                                onSwipeDownBookmark: { toggleCurrentPageBookmark() },
                                onManualEdit: { payload in manualEditPayload = payload },
                                onSendToAGY: { payload in
                                    // 第 10 条：不弹中间修改意见框，直接带着引用跳转到 AGY 老对话界面
                                    if let pid = connection.selectedProjectId {
                                        let ex = ExcerptContext(
                                            chapterId: detail.id,
                                            chapterTitle: detail.title,
                                            selectedText: payload.selectedText,
                                            contextBefore: payload.contextBefore,
                                            contextAfter: payload.contextAfter,
                                            instruction: ""
                                        )
                                        onSendRewriteToAGY(RewriteDraft(projectId: pid, excerpt: ex))
                                    }
                                }
                            )
                            .id(theme.pageTransition.rawValue)
                            .ignoresSafeArea()
                        }
                    }
                }
                .onAppear {
                    updateContainerSize(size)
                    Task { await loadCurrentProjectChapters() }
                }
                .onChange(of: geo.size) { _ in
                    // 弹窗打开期间不因键盘动画缩窄阅读器高度
                    if manualEditPayload == nil {
                        updateContainerSize(size)
                    }
                }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)

            // 书签添加/取消轻量顶部提示
            if let bookmarkToast {
                VStack {
                    Text(bookmarkToast)
                        .font(.caption.weight(.medium))
                        .foregroundColor(p.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(p.bgElevated.opacity(0.95))
                        .overlay(Capsule().stroke(p.borderSubtle, lineWidth: 0.8))
                        .clipShape(Capsule())
                        .padding(.top, 14)
                    Spacer()
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }

            // 全文搜索跳转后的底部快捷导航条（上一个 / 下一个 / 返回原进度 / 关闭留在当前页）
            if !activeSearchHits.isEmpty {
                VStack {
                    Spacer()
                    searchNavigationBar(p: p)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: connection.selectedProjectId) { _ in
            Task { await loadCurrentProjectChapters() }
        }
        .onChange(of: targetChapterHint) { hint in
            if let hint {
                targetChapterHint = nil
                Task { await jumpToChapter(hint: hint) }
            }
        }
        .onChange(of: requestedJumpLocation) { loc in
            if let loc {
                requestedJumpLocation = nil
                Task { await jumpToSavedLocation(loc) }
            }
        }
        .onChange(of: requestedPage) { page in
            if let page {
                requestedPage = nil
                currentPage = max(0, min(page, max(0, slices.count - 1)))
            }
        }
        .onChange(of: requestedChapterIndex) { idx in
            if let idx {
                requestedChapterIndex = nil
                Task { await loadChapter(at: idx, keepPage: false) }
            }
        }
        .onChange(of: currentPage) { _ in syncBridge() }
        .onChange(of: theme.fontSize) { _ in repaginate(keepProgress: true) }
        .onChange(of: theme.lineSpacing) { _ in repaginate(keepProgress: true) }
        .onChange(of: theme.paragraphSpacing) { _ in repaginate(keepProgress: true) }
        .onChange(of: theme.firstLineIndent) { _ in repaginate(keepProgress: true) }
        .onChange(of: theme.horizontalPadding) { _ in repaginate(keepProgress: true) }
        .onChange(of: theme.mode) { _ in repaginate(keepProgress: true) }
        .onReceive(connection.chapterUpdatedSubject) { pid, _ in
            guard pid == connection.selectedProjectId else { return }
            Task { await syncChaptersSilently() }
        }
        .task(id: connection.isStreaming) {
            guard connection.isStreaming else { return }
            while !Task.isCancelled && connection.isStreaming {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { break }
                await syncChaptersSilently()
            }
        }
        .onChange(of: connection.isStreaming) { streaming in
            if !streaming {
                Task { await syncChaptersSilently() }
            }
        }
        .sheet(item: Binding(
            get: { manualEditPayload.map { IdentifiablePayload(payload: $0) } },
            set: { if $0 == nil { manualEditPayload = nil } }
        )) { wrapper in
            if let pid = connection.selectedProjectId, let detail = chapterDetail {
                ManualEditSheet(chapterTitle: detail.title, originalText: wrapper.payload.selectedText) { newText in
                    let updated = try await connection.replaceExcerpt(
                        projectId: pid,
                        chapterId: detail.id,
                        originalText: wrapper.payload.selectedText,
                        newText: newText,
                        offsetHint: wrapper.payload.globalOffset
                    )
                    chapterDetail = updated
                    repaginate(keepProgress: true)
                }
            }
        }
    }

    private func updateContainerSize(_ newSize: CGSize) {
        // 防御极端异常高度缩小（如键盘转场）导致的半屏分页
        if containerSize.height > 200 && newSize.height < containerSize.height * 0.72 {
            return
        }
        if abs(containerSize.width - newSize.width) > 1 || abs(containerSize.height - newSize.height) > 1 {
            containerSize = newSize
            repaginate(keepProgress: true)
        }
    }

    @ViewBuilder
    private func searchNavigationBar(p: AntigravityPalette) -> some View {
        HStack(spacing: 10) {
            Button {
                navigateSearchHit(delta: -1)
            } label: {
                Label("上一个", systemImage: "chevron.up")
                    .font(.caption.weight(.medium))
            }
            .disabled(activeSearchHits.count <= 1)

            Text("\(activeSearchIndex + 1)/\(activeSearchHits.count)")
                .font(.caption.monospacedDigit())
                .foregroundColor(p.textSecondary)

            Button {
                navigateSearchHit(delta: 1)
            } label: {
                Label("下一个", systemImage: "chevron.down")
                    .font(.caption.weight(.medium))
            }
            .disabled(activeSearchHits.count <= 1)

            Spacer()

            if let origin = searchOriginPosition {
                Button("返回原进度") {
                    activeSearchHits = []
                    searchOriginPosition = nil
                    Task { await jumpToSavedLocation(origin) }
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(p.accent)
            }

            Button("关闭") {
                // 关闭直接停留在当前阅读页，不返回原进度
                activeSearchHits = []
                searchOriginPosition = nil
            }
            .font(.caption.weight(.medium))
            .foregroundColor(p.textSecondary)
        }
        .foregroundColor(p.textPrimary)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(p.bgSurface.opacity(0.96))
        .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
    }

    private func navigateSearchHit(delta: Int) {
        guard !activeSearchHits.isEmpty else { return }
        let count = activeSearchHits.count
        let next = (activeSearchIndex + delta + count) % count
        activeSearchIndex = next
        let hit = activeSearchHits[next]
        Task { await jumpToSavedLocation(SavedReadingPosition(chapterId: hit.chapterId, charOffset: hit.offset)) }
    }

    private func isPageBookmarked(pageIndex: Int) -> Bool {
        guard let detail = chapterDetail, pageIndex >= 0, pageIndex < slices.count else { return false }
        let pageRange = slices[pageIndex].range
        return bookmarks.contains { bm in
            bm.chapterId == detail.id && (NSLocationInRange(bm.charOffset, pageRange) || bm.charOffset == pageRange.location)
        }
    }

    private func toggleCurrentPageBookmark() {
        guard let pid = connection.selectedProjectId,
              let detail = chapterDetail,
              currentPage >= 0,
              currentPage < slices.count else { return }
        let slice = slices[currentPage]
        let pageRange = slice.range
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()

        if let existingIdx = bookmarks.firstIndex(where: { bm in
            bm.chapterId == detail.id && (NSLocationInRange(bm.charOffset, pageRange) || bm.charOffset == pageRange.location)
        }) {
            bookmarks.remove(at: existingIdx)
            connection.saveBookmarks(bookmarks, projectId: pid)
            showToast("已取消本页书签")
        } else {
            let preview = slice.attributedText.string
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bm = BookmarkItem(
                id: UUID().uuidString,
                chapterId: detail.id,
                chapterTitle: detail.title,
                charOffset: pageRange.location,
                excerpt: String(preview.prefix(48)),
                createdAt: Date().timeIntervalSince1970
            )
            bookmarks.insert(bm, at: 0)
            connection.saveBookmarks(bookmarks, projectId: pid)
            showToast("已添加书签")
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            bookmarkToast = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if bookmarkToast == text {
                    bookmarkToast = nil
                }
            }
        }
    }

    @ViewBuilder
    private func scrollReaderView(detail: ChapterDetail, p: AntigravityPalette) -> some View {
        let paragraphs = detail.content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        let firstNonEmptyIdx = paragraphs.firstIndex { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        ScrollView {
            VStack(alignment: .leading, spacing: theme.paragraphSpacing) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { idx, para in
                    let trimmed = para.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty {
                        let isHeading = (idx == firstNonEmptyIdx) && PaginationEngine.isChapterHeadingLine(trimmed, chapterTitle: detail.title)
                        Text(isHeading ? trimmed : (theme.firstLineIndent ? "　　\(trimmed)" : trimmed))
                            .font(.system(size: isHeading ? (theme.fontSize + 2) : theme.fontSize, weight: isHeading ? .bold : .regular))
                            .foregroundColor(p.textPrimary)
                            .lineSpacing(theme.lineSpacing)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                HStack {
                    Button("上一章") { goPreviousChapter(jumpToLastPage: false) }
                        .disabled(currentChapterIndex <= 0)
                    Spacer()
                    Button("下一章") { goNextChapter() }
                        .disabled(currentChapterIndex + 1 >= chapters.count)
                }
                .foregroundColor(p.accent)
                .padding(.top, 24)
            }
            .padding(.horizontal, theme.horizontalPadding)
            .padding(.vertical, 24)
            .contentShape(Rectangle())
            .onTapGesture {
                onToggleOverlay()
            }
        }
    }

    @ViewBuilder
    private func emptyReaderState(p: AntigravityPalette) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "book.closed")
                .font(.largeTitle)
                .foregroundColor(p.textSecondary)
            Text("当前小说暂无 TXT 章节")
                .font(.headline)
                .foregroundColor(p.textPrimary)
            Text("轻点屏幕中间呼出控制栏，可切换小说、查看目录或切回 AGY 对话写第一章。")
                .font(.subheadline)
                .foregroundColor(p.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 12) {
                Button("切换小说") { onOpenBookshelf() }
                    .buttonStyle(.bordered)
                Button("去写第一章") { onSwitchToChat() }
                    .buttonStyle(.borderedProminent)
                    .tint(p.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture {
            onToggleOverlay()
        }
    }

    private func resolveTargetFromList(_ list: [ChapterSummary], pid: String, preserveCurrent: Bool) -> (index: Int, savedPage: Int?, savedOffset: Int?) {
        var targetIdx = preserveCurrent ? min(currentChapterIndex, list.count - 1) : 0
        var initialSavedPage: Int? = nil
        var initialSavedOffset: Int? = nil
        if let hint = targetChapterHint {
            targetChapterHint = nil
            if let matched = list.firstIndex(where: { $0.id == hint || hint.contains($0.id) || hint.contains($0.title) }) {
                targetIdx = matched
            }
        } else if !preserveCurrent,
                  let savedChId = UserDefaults.standard.string(forKey: progressChapterKey(pid)),
                  let matched = list.firstIndex(where: { $0.id == savedChId }) {
            targetIdx = matched
            initialSavedPage = max(0, UserDefaults.standard.integer(forKey: progressPageKey(pid)))
            if UserDefaults.standard.object(forKey: progressOffsetKey(pid)) != nil {
                initialSavedOffset = UserDefaults.standard.integer(forKey: progressOffsetKey(pid))
            }
        }
        return (targetIdx, initialSavedPage, initialSavedOffset)
    }

    private func loadCurrentProjectChapters(preserveCurrent: Bool = false) async {
        guard let pid = connection.selectedProjectId else {
            chapters = []
            chapterDetail = nil
            prevChapterPreload = nil
            nextChapterPreload = nil
            bookmarks = []
            syncBridge()
            return
        }
        bookmarks = connection.loadBookmarks(projectId: pid)

        // 1. 优先命中本地内存/磁盘缓存：0ms 瞬间恢复上次章节与页码，不转圈、不重载
        var hydratedFromCache = false
        if let cachedList = connection.loadCachedChapters(projectId: pid), !cachedList.isEmpty {
            let target = resolveTargetFromList(cachedList, pid: pid, preserveCurrent: preserveCurrent)
            let targetId = cachedList[target.index].id
            if let cachedDetail = connection.loadCachedChapterDetail(projectId: pid, chapterId: targetId) {
                self.chapters = cachedList
                connection.chapters = cachedList
                currentChapterIndex = target.index
                chapterDetail = cachedDetail
                repaginate(
                    keepProgress: preserveCurrent,
                    restoredPage: target.savedPage,
                    targetCharOffset: target.savedOffset
                )
                hydratedFromCache = true
            }
        }

        if hydratedFromCache {
            // 已有缓存秒开后，仅在后台静默检查远端是否有新增章节或正文改动；内容没变绝不重排、不闪烁
            await syncChaptersSilently()
            await preloadAdjacentChapters()
            return
        }

        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await connection.fetchChapters(projectId: pid)
            self.chapters = list
            connection.chapters = list
            if list.isEmpty {
                chapterDetail = nil
                slices = []
                prevChapterPreload = nil
                nextChapterPreload = nil
                syncBridge()
                return
            }
            let target = resolveTargetFromList(list, pid: pid, preserveCurrent: preserveCurrent)
            await loadChapter(
                at: target.index,
                keepPage: preserveCurrent,
                restoredPage: target.savedPage,
                targetCharOffset: target.savedOffset
            )
        } catch {
            if chapterDetail == nil {
                chapters = []
                syncBridge()
            }
        }
    }

    /// 静默后台同步章节列表与当前章内容：只要内容与时间戳未变就不发正文请求、不重排、不打断阅读
    private func syncChaptersSilently() async {
        guard let pid = connection.selectedProjectId, !isLoading else { return }
        if chapterDetail == nil {
            if chapters.isEmpty {
                await loadCurrentProjectChapters(preserveCurrent: false)
            }
            return
        }
        do {
            let list = try await connection.fetchChapters(projectId: pid)
            let listChanged = (list != chapters)
            if listChanged {
                self.chapters = list
                connection.chapters = list
            }
            if list.isEmpty {
                return
            }
            if let cur = chapterDetail, let idx = list.firstIndex(where: { $0.id == cur.id }) {
                currentChapterIndex = idx
                let summary = list[idx]
                let currentChanged = (summary.updatedAt != cur.updatedAt || summary.charCount != cur.charCount || summary.title != cur.title)
                if currentChanged {
                    let detail = try await connection.fetchChapterDetail(projectId: pid, chapterId: cur.id)
                    if detail.content != cur.content || detail.title != cur.title {
                        chapterDetail = detail
                        repaginate(keepProgress: true)
                    } else {
                        chapterDetail = detail
                    }
                } else if listChanged {
                    syncBridge()
                }
                if listChanged {
                    prevChapterPreload = nil
                    nextChapterPreload = nil
                    await preloadAdjacentChapters()
                }
            } else {
                let safeIdx = min(currentChapterIndex, list.count - 1)
                await loadChapter(at: safeIdx, keepPage: true)
            }
        } catch {
            // 静默同步失败时保留当前正在阅读的内容，绝不清空页面
        }
    }

    private func loadChapter(at index: Int, keepPage: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil, targetCharOffset: Int? = nil) async {
        guard let pid = connection.selectedProjectId, index >= 0, index < chapters.count else { return }
        currentChapterIndex = index
        let summary = chapters[index]

        // 若本地缓存已与最新章节摘要完全一致，0ms 直接渲染，无需重复发网络请求
        if let cached = connection.loadCachedChapterDetail(projectId: pid, chapterId: summary.id),
           cached.updatedAt == summary.updatedAt,
           cached.charCount == summary.charCount,
           cached.title == summary.title {
            if keepPage,
               targetCharOffset == nil,
               !jumpToEnd,
               restoredPage == nil,
               let existing = chapterDetail,
               existing.id == cached.id,
               existing.content == cached.content,
               existing.title == cached.title,
               !slices.isEmpty {
                syncBridge()
                await preloadAdjacentChapters()
                return
            }
            chapterDetail = cached
            repaginate(keepProgress: keepPage, jumpToEnd: jumpToEnd, restoredPage: restoredPage, targetCharOffset: targetCharOffset)
            await preloadAdjacentChapters()
            return
        }

        do {
            let detail = try await connection.fetchChapterDetail(projectId: pid, chapterId: summary.id)
            if keepPage,
               targetCharOffset == nil,
               !jumpToEnd,
               restoredPage == nil,
               let existing = chapterDetail,
               existing.id == detail.id,
               existing.content == detail.content,
               existing.title == detail.title,
               !slices.isEmpty {
                syncBridge()
                return
            }
            chapterDetail = detail
            repaginate(keepProgress: keepPage, jumpToEnd: jumpToEnd, restoredPage: restoredPage, targetCharOffset: targetCharOffset)
            await preloadAdjacentChapters()
        } catch {}
    }

    private func paginateChapter(_ detail: ChapterDetail) -> [PageSlice] {
        PaginationEngine.paginate(
            text: detail.content,
            chapterTitle: detail.title,
            containerSize: containerSize,
            fontSize: theme.fontSize,
            lineSpacing: theme.lineSpacing,
            paragraphSpacing: theme.paragraphSpacing,
            firstLineIndent: theme.firstLineIndent,
            textColor: theme.palette.uiTextPrimary
        )
    }

    /// 后台静默预加载上一章与下一章并提前完成分页（优先命中本地缓存，实现真正的零闪烁无缝跨章翻页）
    private func preloadAdjacentChapters() async {
        guard let pid = connection.selectedProjectId,
              containerSize.width > 50,
              containerSize.height > 100 else { return }

        let idx = currentChapterIndex
        let prevSummary: ChapterSummary? = (idx > 0 && idx - 1 < chapters.count) ? chapters[idx - 1] : nil
        let nextSummary: ChapterSummary? = (idx + 1 < chapters.count) ? chapters[idx + 1] : nil

        if let prev = prevSummary {
            if prevChapterPreload?.detail.id != prev.id || prevChapterPreload?.detail.updatedAt != prev.updatedAt {
                let detail: ChapterDetail?
                if let cached = connection.loadCachedChapterDetail(projectId: pid, chapterId: prev.id),
                   cached.updatedAt == prev.updatedAt,
                   cached.charCount == prev.charCount {
                    detail = cached
                } else {
                    detail = try? await connection.fetchChapterDetail(projectId: pid, chapterId: prev.id)
                }
                if let detail, currentChapterIndex == idx {
                    prevChapterPreload = PreloadedChapter(detail: detail, slices: paginateChapter(detail))
                }
            }
        } else {
            prevChapterPreload = nil
        }

        if let next = nextSummary {
            if nextChapterPreload?.detail.id != next.id || nextChapterPreload?.detail.updatedAt != next.updatedAt {
                let detail: ChapterDetail?
                if let cached = connection.loadCachedChapterDetail(projectId: pid, chapterId: next.id),
                   cached.updatedAt == next.updatedAt,
                   cached.charCount == next.charCount {
                    detail = cached
                } else {
                    detail = try? await connection.fetchChapterDetail(projectId: pid, chapterId: next.id)
                }
                if let detail, currentChapterIndex == idx {
                    nextChapterPreload = PreloadedChapter(detail: detail, slices: paginateChapter(detail))
                }
            }
        } else {
            nextChapterPreload = nil
        }
    }

    private func jumpToSavedLocation(_ loc: SavedReadingPosition) async {
        if chapters.isEmpty {
            await loadCurrentProjectChapters()
        }
        if let idx = chapters.firstIndex(where: { $0.id == loc.chapterId }) {
            if chapterDetail?.id == loc.chapterId {
                if let pIdx = slices.firstIndex(where: { NSLocationInRange(loc.charOffset, $0.range) }) {
                    currentPage = pIdx
                    syncBridge()
                }
            } else {
                await loadChapter(at: idx, keepPage: false, targetCharOffset: loc.charOffset)
            }
        }
    }

    private func jumpToChapter(hint: String) async {
        if chapters.isEmpty {
            await loadCurrentProjectChapters()
        }
        if let idx = chapters.firstIndex(where: { $0.id == hint || hint.contains($0.id) || hint.contains($0.title) }) {
            await loadChapter(at: idx, keepPage: false)
        }
    }

    private func goPreviousChapter(jumpToLastPage: Bool) {
        guard currentChapterIndex > 0 else { return }
        let targetIdx = currentChapterIndex - 1
        if targetIdx < chapters.count,
           let preloaded = prevChapterPreload,
           preloaded.detail.id == chapters[targetIdx].id,
           !preloaded.slices.isEmpty {
            let oldCurrent = chapterDetail.map { PreloadedChapter(detail: $0, slices: slices) }
            currentChapterIndex = targetIdx
            chapterDetail = preloaded.detail
            slices = preloaded.slices
            currentPage = jumpToLastPage ? max(0, preloaded.slices.count - 1) : 0
            nextChapterPreload = oldCurrent
            prevChapterPreload = nil
            syncBridge()
            Task { await preloadAdjacentChapters() }
            return
        }
        prevChapterPreload = nil
        Task { await loadChapter(at: targetIdx, keepPage: false, jumpToEnd: jumpToLastPage) }
    }

    private func goNextChapter() {
        guard currentChapterIndex + 1 < chapters.count else { return }
        let targetIdx = currentChapterIndex + 1
        if let preloaded = nextChapterPreload,
           preloaded.detail.id == chapters[targetIdx].id,
           !preloaded.slices.isEmpty {
            let oldCurrent = chapterDetail.map { PreloadedChapter(detail: $0, slices: slices) }
            currentChapterIndex = targetIdx
            chapterDetail = preloaded.detail
            slices = preloaded.slices
            currentPage = 0
            prevChapterPreload = oldCurrent
            nextChapterPreload = nil
            syncBridge()
            Task { await preloadAdjacentChapters() }
            return
        }
        nextChapterPreload = nil
        Task { await loadChapter(at: targetIdx, keepPage: false) }
    }

    private func repaginate(keepProgress: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil, targetCharOffset: Int? = nil) {
        guard let detail = chapterDetail else {
            syncBridge()
            return
        }
        let prevOffset: Int? = (keepProgress && currentPage < slices.count) ? slices[currentPage].range.location : nil
        let computed = paginateChapter(detail)
        slices = computed
        if let targetCharOffset, let idx = computed.firstIndex(where: { NSLocationInRange(targetCharOffset, $0.range) }) {
            currentPage = idx
        } else if jumpToEnd {
            currentPage = max(0, computed.count - 1)
        } else if let restoredPage {
            currentPage = max(0, min(restoredPage, max(0, computed.count - 1)))
        } else if let prevOffset, let idx = computed.firstIndex(where: { NSLocationInRange(prevOffset, $0.range) }) {
            currentPage = idx
        } else if keepProgress {
            currentPage = max(0, min(currentPage, max(0, computed.count - 1)))
        } else {
            // 切换到全新章节时强制回到第一页，绝不继承上一章页码
            currentPage = 0
        }
        // 排版样式变更时同步重排已预加载的相邻章，避免翻章后字号/配色不一致
        if let prev = prevChapterPreload {
            prevChapterPreload = PreloadedChapter(detail: prev.detail, slices: paginateChapter(prev.detail))
        }
        if let next = nextChapterPreload {
            nextChapterPreload = PreloadedChapter(detail: next.detail, slices: paginateChapter(next.detail))
        }
        syncBridge()
    }

    private func progressChapterKey(_ pid: String) -> String { "novelagy.reader.chapter.\(pid)" }
    private func progressPageKey(_ pid: String) -> String { "novelagy.reader.page.\(pid)" }
    private func progressOffsetKey(_ pid: String) -> String { "novelagy.reader.offset.\(pid)" }

    private func syncBridge() {
        let curOffset = (currentPage >= 0 && currentPage < slices.count) ? slices[currentPage].range.location : 0
        if let pid = connection.selectedProjectId, let cid = chapterDetail?.id, !slices.isEmpty {
            UserDefaults.standard.set(cid, forKey: progressChapterKey(pid))
            UserDefaults.standard.set(currentPage, forKey: progressPageKey(pid))
            UserDefaults.standard.set(curOffset, forKey: progressOffsetKey(pid))
        }
        readerBridge = ReaderControlBridge(
            currentChapterIndex: currentChapterIndex,
            totalChapters: chapters.count,
            currentChapterId: chapterDetail?.id,
            currentChapterTitle: chapterDetail?.title ?? "",
            currentPage: currentPage,
            totalPages: max(1, slices.count),
            currentCharOffset: curOffset
        )
    }
}

private struct IdentifiablePayload: Identifiable {
    let id = UUID()
    let payload: TextSelectionPayload
}

struct BookshelfSheet: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    let onSelect: (NovelProject) -> Void

    var body: some View {
        let p = theme.palette
        NavigationStack {
            List(connection.projects) { proj in
                Button {
                    onSelect(proj)
                    dismiss()
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(proj.name)
                                .font(.headline)
                                .foregroundColor(p.textPrimary)
                            Text("共 \(proj.chapterCount) 章")
                                .font(.caption)
                                .foregroundColor(p.textSecondary)
                        }
                        Spacer()
                        if proj.id == connection.selectedProjectId {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(p.accent)
                        }
                    }
                }
                .listRowBackground(p.bgSurface)
            }
            .scrollContentBackground(.hidden)
            .background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("小说书架")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }
}
