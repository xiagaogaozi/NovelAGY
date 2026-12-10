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
    @EnvironmentObject var tts: SpeechTTSManager

    @Binding var targetChapterHint: String?
    @Binding var readerBridge: ReaderControlBridge
    @Binding var requestedPage: Int?
    @Binding var requestedChapterIndex: Int?
    @Binding var bookmarks: [BookmarkItem]
    @Binding var requestedJumpLocation: SavedReadingPosition?
    @Binding var activeSearchHits: [SearchResultItem]
    @Binding var activeSearchIndex: Int
    @Binding var searchOriginPosition: SavedReadingPosition?
    @Binding var startTTSRequestToken: Int

    let safeTop: CGFloat
    let safeBottom: CGFloat
    let isReaderVisible: Bool
    let isOverlayShowing: Bool
    let onSendRewriteToAGY: (RewriteDraft) -> Void
    let onSwitchToChat: () -> Void
    let onToggleOverlay: () -> Void
    let onOpenBookshelf: () -> Void
    let onOpenTTSSettings: () -> Void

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

    @State private var manualEditItem: IdentifiablePayload?
    @State private var crossPageSelectionRange: NSRange?
    @State private var programmaticTurnToken: Int = 0
    @State private var programmaticTurnDirection: Int = 1
    @State private var isAutoTurnPaused: Bool = false
    @State private var autoTurnResetTick: Int = 0
    @State private var preloadTask: Task<Void, Never>?
    @State private var chapterLoadTask: Task<Void, Never>?
    @State private var chapterUpdateDebounceTask: Task<Void, Never>?
    @State private var isTTSBarCollapsed: Bool = false
    @State private var hasUserNavigatedCurrentBook: Bool = false

    private var currentHighlightRange: NSRange? {
        guard !activeSearchHits.isEmpty,
              activeSearchIndex >= 0,
              activeSearchIndex < activeSearchHits.count,
              let detail = chapterDetail else { return nil }
        let hit = activeSearchHits[activeSearchIndex]
        guard hit.chapterId == detail.id else { return nil }
        return NSRange(location: hit.offset, length: hit.length)
    }

    private var currentTTSHighlightRange: NSRange? {
        guard tts.isActive,
              let detail = chapterDetail,
              tts.currentProjectId == connection.selectedProjectId,
              tts.currentChapterId == detail.id else { return nil }
        return tts.currentSegmentRange
    }

    private var autoTurnTaskKey: String {
        "\(theme.autoPageTurnEnabled)-\(Int(theme.autoPageTurnInterval))-\(isReaderVisible)-\(isOverlayShowing)-\(isAutoTurnPaused)-\(tts.isActive)-\(crossPageSelectionRange != nil)-\(autoTurnResetTick)-\(chapterDetail?.id ?? "")"
    }

    var body: some View {
        let p = theme.palette
        ZStack {
            p.bgCanvas.ignoresSafeArea()
            readerContentLayer(p: p)
            floatingOverlaysLayer(p: p)
        }
        .onChange(of: connection.selectedProjectId) { newPid in
            // 切书防串章：立即同步清空上一本书的所有章节、分页、预加载与跨页选区状态
            chapters = []
            chapterDetail = nil
            slices = []
            prevChapterPreload = nil
            nextChapterPreload = nil
            preloadTask?.cancel()
            preloadTask = nil
            chapterLoadTask?.cancel()
            chapterLoadTask = nil
            currentChapterIndex = 0
            currentPage = 0
            hasUserNavigatedCurrentBook = false
            crossPageSelectionRange = nil
            if tts.isActive && tts.currentProjectId != (newPid ?? "") {
                tts.stop()
            }
            syncBridge()
            Task { await loadCurrentProjectChapters() }
        }
        .onChange(of: targetChapterHint) { hint in
            if let hint {
                targetChapterHint = nil
                hasUserNavigatedCurrentBook = true
                Task { await jumpToChapter(hint: hint) }
            }
        }
        .onChange(of: requestedJumpLocation) { loc in
            if let loc {
                requestedJumpLocation = nil
                hasUserNavigatedCurrentBook = true
                Task { await jumpToSavedLocation(loc) }
            }
        }
        .onChange(of: requestedPage) { page in
            if let page {
                requestedPage = nil
                hasUserNavigatedCurrentBook = true
                crossPageSelectionRange = nil
                currentPage = max(0, min(page, max(0, slices.count - 1)))
            }
        }
        .onChange(of: requestedChapterIndex) { idx in
            if let idx {
                requestedChapterIndex = nil
                hasUserNavigatedCurrentBook = true
                crossPageSelectionRange = nil
                scheduleLoadChapter(at: idx, keepPage: false)
            }
        }
        .onChange(of: startTTSRequestToken) { _ in
            startTTSFromCurrentPage()
        }
        .onChange(of: tts.lastError) { err in
            if let err, !err.isEmpty {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) {
                    isTTSBarCollapsed = false
                }
            }
        }
        .onChange(of: currentPage) { _ in
            autoTurnResetTick &+= 1
            syncBridge()
        }
        .onReceive(connection.userStateSyncedSubject) {
            guard let pid = connection.selectedProjectId else { return }
            bookmarks = connection.loadBookmarks(projectId: pid)
            guard !hasUserNavigatedCurrentBook,
                  let saved = connection.loadReadingProgress(projectId: pid) else { return }
            let curCid = chapterDetail?.id
            let curOff = (currentPage >= 0 && currentPage < slices.count) ? slices[currentPage].range.location : 0
            if curCid != saved.chapterId || abs(curOff - saved.charOffset) > 10 {
                Task { await jumpToSavedLocation(savedLocation: SavedReadingPosition(chapterId: saved.chapterId, charOffset: saved.charOffset)) }
            }
        }
        .onChange(of: tts.currentSegmentRange) { newRange in
            handleTTSSegmentChanged(newRange)
        }
        .onChange(of: theme.fontSize) { _ in repaginate(keepProgress: true, reformatPreloads: true) }
        .onChange(of: theme.lineSpacing) { _ in repaginate(keepProgress: true, reformatPreloads: true) }
        .onChange(of: theme.paragraphSpacing) { _ in repaginate(keepProgress: true, reformatPreloads: true) }
        .onChange(of: theme.firstLineIndent) { _ in repaginate(keepProgress: true, reformatPreloads: true) }
        .onChange(of: theme.horizontalPadding) { _ in repaginate(keepProgress: true, reformatPreloads: true) }
        .onChange(of: theme.mode) { _ in repaginate(keepProgress: true, reformatPreloads: true) }
        .onReceive(connection.chapterUpdatedSubject) { pid, _ in
            guard pid == connection.selectedProjectId else { return }
            chapterUpdateDebounceTask?.cancel()
            chapterUpdateDebounceTask = Task {
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled else { return }
                await syncChaptersSilently()
            }
        }
        .task(id: connection.isStreaming) {
            guard connection.isStreaming else { return }
            while !Task.isCancelled && connection.isStreaming {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { break }
                await syncChaptersSilently()
            }
        }
        .task(id: autoTurnTaskKey) {
            await runAutoPageTurnLoop()
        }
        .onChange(of: connection.isStreaming) { streaming in
            if !streaming {
                Task { await syncChaptersSilently() }
            }
        }
        .onAppear {
            attachTTSNextChapterHook()
        }
        .sheet(item: $manualEditItem) { wrapper in
            if let pid = connection.selectedProjectId, let detail = chapterDetail {
                ManualEditSheet(chapterTitle: detail.title, originalText: wrapper.payload.selectedText) { newText in
                    let updated = try await connection.replaceExcerpt(
                        projectId: pid,
                        chapterId: detail.id,
                        originalText: wrapper.payload.selectedText,
                        newText: newText,
                        offsetHint: wrapper.payload.globalOffset
                    )
                    crossPageSelectionRange = nil
                    chapterDetail = updated
                    repaginate(keepProgress: true)
                }
            }
        }
    }

    // MARK: - 主内容区与悬浮浮层

    @ViewBuilder
    private func readerContentLayer(p: AntigravityPalette) -> some View {
        let topInset = max(safeTop * 0.72, 12)
        let bottomInset = max(safeBottom * 0.45, 10)
        GeometryReader { geo in
            let pageWidth = max(100, geo.size.width - theme.horizontalPadding * 2)
            let pageHeight = max(160, geo.size.height - topInset - bottomInset - 56)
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
                            topSafeInset: topInset,
                            bottomSafeInset: bottomInset,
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
                            ttsHighlightGlobalRange: currentTTSHighlightRange,
                            isTTSActive: tts.isActive && tts.currentChapterId == detail.id,
                            crossPageSelectionGlobalRange: crossPageSelectionRange,
                            programmaticTurnToken: programmaticTurnToken,
                            programmaticTurnDirection: programmaticTurnDirection,
                            onNeedPreviousChapter: {
                                crossPageSelectionRange = nil
                                goPreviousChapter(jumpToLastPage: true)
                            },
                            onNeedNextChapter: {
                                crossPageSelectionRange = nil
                                goNextChapter()
                            },
                            onToggleOverlay: onToggleOverlay,
                            onSwipeDownBookmark: { toggleCurrentPageBookmark() },
                            onManualEdit: { payload in
                                crossPageSelectionRange = nil
                                manualEditItem = IdentifiablePayload(payload: payload)
                            },
                            onDeleteSelection: { payload in
                                crossPageSelectionRange = nil
                                deleteSelectionDirectly(payload, detail: detail)
                            },
                            onSendToAGY: { payload in
                                crossPageSelectionRange = nil
                                sendPayloadToAGY(payload, detail: detail)
                            },
                            onStartTTSFromOffset: { offset in
                                crossPageSelectionRange = nil
                                startTTS(fromOffset: offset)
                            },
                            onTapParagraphOffset: { offset in
                                if tts.isActive {
                                    tts.jumpToOffset(offset)
                                }
                            },
                            onCrossPageSelectionUpdate: { updatedRange in
                                crossPageSelectionRange = updatedRange
                            },
                            onRequestCrossPageTurn: { dir, mergedRange in
                                handleCrossPageTurnRequest(direction: dir, currentMergedRange: mergedRange)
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
                if manualEditItem == nil {
                    updateContainerSize(size)
                }
            }
        }
        .ignoresSafeArea(.container, edges: .all)
        .ignoresSafeArea(.keyboard, edges: .bottom)
    }

    @ViewBuilder
    private func floatingOverlaysLayer(p: AntigravityPalette) -> some View {
        // 顶部轻量 Toast 提示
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
                    .padding(.top, max(safeTop, 14) + 8)
                Spacer()
            }
            .transition(.opacity)
            .allowsHitTesting(false)
        }

        // 底部优先级浮层：跨页选区栏 > 全文搜索导航条 > 朗读悬浮条 > 自动翻页轻量胶囊
        VStack {
            Spacer()
            if let crossRange = crossPageSelectionRange, let detail = chapterDetail {
                crossPageSelectionBar(range: crossRange, detail: detail, p: p)
                    .padding(.bottom, max(safeBottom * 0.5, 6))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if !activeSearchHits.isEmpty {
                searchNavigationBar(p: p)
                    .padding(.bottom, max(safeBottom * 0.5, 6))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if tts.isActive && !isOverlayShowing {
                if isTTSBarCollapsed {
                    ttsCollapsedBottomBar(p: p)
                        .padding(.bottom, max(safeBottom * 0.2, 2))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    ttsFloatingBar(p: p)
                        .padding(.bottom, max(safeBottom * 0.5, 6))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            } else if theme.autoPageTurnEnabled && !isOverlayShowing && !chapters.isEmpty {
                autoTurnCapsule(p: p)
                    .padding(.bottom, max(safeBottom * 0.5, 10) + 8)
                    .transition(.opacity)
            }
        }
    }

    // MARK: - 跨页选区操作条

    @ViewBuilder
    private func crossPageSelectionBar(range: NSRange, detail: ChapterDetail, p: AntigravityPalette) -> some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: "text.badge.checkmark")
                    .font(.caption)
                    .foregroundColor(p.accent)
                Text("已跨页选中 \(range.length) 字")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(p.textPrimary)
                Spacer()
                Button {
                    handleCrossPageTurnRequest(direction: -1, currentMergedRange: range)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(currentPage > 0 ? p.textPrimary : p.textSecondary.opacity(0.4))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(p.bgElevated)
                        .clipShape(Capsule())
                }
                .disabled(currentPage <= 0)

                Button {
                    handleCrossPageTurnRequest(direction: 1, currentMergedRange: range)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(currentPage + 1 < slices.count ? p.textPrimary : p.textSecondary.opacity(0.4))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(p.bgElevated)
                        .clipShape(Capsule())
                }
                .disabled(currentPage + 1 >= slices.count)
            }

            HStack(spacing: 8) {
                Button {
                    if let payload = buildPayloadFromGlobalRange(range, detail: detail) {
                        crossPageSelectionRange = nil
                        manualEditItem = IdentifiablePayload(payload: payload)
                    }
                } label: {
                    Label("修改", systemImage: "pencil")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(p.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Button {
                    if let payload = buildPayloadFromGlobalRange(range, detail: detail) {
                        crossPageSelectionRange = nil
                        deleteSelectionDirectly(payload, detail: detail)
                    }
                } label: {
                    Label("删除", systemImage: "trash")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(p.danger)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Button {
                    if let payload = buildPayloadFromGlobalRange(range, detail: detail) {
                        crossPageSelectionRange = nil
                        sendPayloadToAGY(payload, detail: detail)
                    }
                } label: {
                    Label("发给AGY", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(p.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Button {
                    if let payload = buildPayloadFromGlobalRange(range, detail: detail) {
                        UIPasteboard.general.string = payload.selectedText
                        crossPageSelectionRange = nil
                        showToast("已复制 \(payload.selectedText.count) 字")
                    }
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(p.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Button("取消") {
                    crossPageSelectionRange = nil
                }
                .font(.caption.weight(.medium))
                .foregroundColor(p.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .background(p.bgSurface.opacity(0.98))
        .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
    }

    private func handleCrossPageTurnRequest(direction: Int, currentMergedRange: NSRange) {
        guard !slices.isEmpty else { return }
        if direction > 0 {
            guard currentPage + 1 < slices.count else {
                showToast("已到本章最后一页")
                return
            }
            let nextSlice = slices[currentPage + 1]
            let extendLen = min(40, max(1, nextSlice.range.length))
            let newEnd = nextSlice.range.location + extendLen
            let start = currentMergedRange.location
            crossPageSelectionRange = NSRange(location: start, length: max(1, newEnd - start))
            programmaticTurnDirection = 1
            programmaticTurnToken &+= 1
        } else {
            guard currentPage > 0 else {
                showToast("已到本章第一页")
                return
            }
            let prevSlice = slices[currentPage - 1]
            let extendLen = min(40, max(1, prevSlice.range.length))
            let newStart = max(prevSlice.range.location, NSMaxRange(prevSlice.range) - extendLen)
            let end = NSMaxRange(currentMergedRange)
            crossPageSelectionRange = NSRange(location: newStart, length: max(1, end - newStart))
            programmaticTurnDirection = -1
            programmaticTurnToken &+= 1
        }
    }

    private func buildPayloadFromGlobalRange(_ range: NSRange, detail: ChapterDetail) -> TextSelectionPayload? {
        let normalizedFull = detail.content.replacingOccurrences(of: "\r\n", with: "\n")
        let fullNS = normalizedFull as NSString
        let safeLoc = max(0, min(range.location, fullNS.length))
        let safeLen = max(0, min(range.length, fullNS.length - safeLoc))
        guard safeLen > 0 else { return nil }
        let selected = fullNS.substring(with: NSRange(location: safeLoc, length: safeLen))
        let beforeStart = max(0, safeLoc - 120)
        let afterStart = min(fullNS.length, safeLoc + safeLen)
        let before = fullNS.substring(with: NSRange(location: beforeStart, length: max(0, safeLoc - beforeStart)))
        let after = fullNS.substring(with: NSRange(location: afterStart, length: min(120, fullNS.length - afterStart)))
        return TextSelectionPayload(selectedText: selected, globalOffset: safeLoc, contextBefore: before, contextAfter: after)
    }

    private func deleteSelectionDirectly(_ payload: TextSelectionPayload, detail: ChapterDetail) {
        guard let pid = connection.selectedProjectId else { return }
        let removedChars = payload.selectedText.count
        Task {
            do {
                let updated = try await connection.replaceExcerpt(
                    projectId: pid,
                    chapterId: detail.id,
                    originalText: payload.selectedText,
                    newText: "",
                    offsetHint: payload.globalOffset
                )
                chapterDetail = updated
                repaginate(keepProgress: true)
                showToast("已删除 \(removedChars) 字")
            } catch {
                showToast("删除失败：\(error.localizedDescription)")
            }
        }
    }

    private func sendPayloadToAGY(_ payload: TextSelectionPayload, detail: ChapterDetail) {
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

    // MARK: - 朗读控制浮条与联动

    @ViewBuilder
    private func ttsFloatingBar(p: AntigravityPalette) -> some View {
        VStack(spacing: 8) {
            if let err = tts.lastError, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundColor(p.danger)
                    Text(err)
                        .font(.caption2)
                        .foregroundColor(p.danger)
                        .lineLimit(2)
                    Spacer()
                    Button("配置") { onOpenTTSSettings() }
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(p.accent)
                }
            }

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        if tts.isSynthesizing {
                            ProgressView().scaleEffect(0.65)
                        } else {
                            Image(systemName: tts.isPlaying ? "waveform" : "pause.circle")
                                .font(.caption2)
                                .foregroundColor(p.accent)
                        }
                        Text("\(tts.isPlayingOfflineAudio ? "离线 · \(tts.offlineVoiceName)" : tts.config.mode.displayName) · \(tts.currentSegmentIndex + 1)/\(max(1, tts.totalSegments))")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.textPrimary)
                    }
                    Text(ttsSubtitleText)
                        .font(.caption2)
                        .foregroundColor(p.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button { tts.previousSegment() } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 16))
                        .foregroundColor(p.textPrimary)
                        .frame(width: 30, height: 30)
                }

                Button { tts.togglePlayPause() } label: {
                    Image(systemName: tts.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 30))
                        .foregroundColor(p.accent)
                }

                Button { tts.nextSegment() } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 16))
                        .foregroundColor(p.textPrimary)
                        .frame(width: 30, height: 30)
                }

                Button {
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                        isTTSBarCollapsed = true
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(p.textSecondary)
                        .frame(width: 26, height: 28)
                }

                Button { onToggleOverlay() } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 15))
                        .foregroundColor(p.textSecondary)
                        .frame(width: 26, height: 28)
                }

                Button { tts.stop() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 19))
                        .foregroundColor(p.textSecondary)
                        .frame(width: 26, height: 28)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(p.bgSurface.opacity(0.96))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(p.borderSubtle, lineWidth: 0.8))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(p.isDark ? 0.45 : 0.14), radius: 10, y: 3)
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    /// 折叠态朗读条：紧贴屏幕最底部，极低高度不遮挡正文，支持一键播放/暂停或点击展开
    @ViewBuilder
    private func ttsCollapsedBottomBar(p: AntigravityPalette) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                if tts.isSynthesizing {
                    ProgressView().scaleEffect(0.6)
                } else {
                    Image(systemName: tts.isPlaying ? "waveform" : "pause.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(p.accent)
                }
                Text("\(tts.isPlayingOfflineAudio ? "离线" : tts.config.mode.displayName) · \(tts.currentSegmentIndex + 1)/\(max(1, tts.totalSegments))")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(p.textPrimary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                    isTTSBarCollapsed = false
                }
            }

            Button { tts.togglePlayPause() } label: {
                Image(systemName: tts.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(p.accent)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) {
                    isTTSBarCollapsed = false
                }
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(p.textSecondary)
                    .frame(width: 22, height: 24)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(p.bgSurface.opacity(0.92))
        .overlay(Capsule().stroke(p.borderSubtle, lineWidth: 0.7))
        .clipShape(Capsule())
        .shadow(color: .black.opacity(p.isDark ? 0.35 : 0.12), radius: 5, y: 1)
    }

    private var ttsSubtitleText: String {
        if let secs = tts.sleepRemainingSeconds {
            return "定时剩余 \(secs / 60):\(String(format: "%02d", secs % 60)) · 点击正文段落可切句"
        }
        if tts.sleepTimerOption == .endOfChapter {
            return "播完本章停止 · 点击正文段落可切句"
        }
        return "点击正文任意段落即可切换朗读"
    }

    private func startTTSFromCurrentPage() {
        let offset = (currentPage >= 0 && currentPage < slices.count) ? slices[currentPage].range.location : 0
        startTTS(fromOffset: offset)
    }

    private func startTTS(fromOffset offset: Int) {
        guard let pid = connection.selectedProjectId, let detail = chapterDetail else {
            showToast("当前暂无可朗读章节")
            return
        }
        attachTTSNextChapterHook()

        // 当用户在朗读引擎配置切换到「离线配音」模式时，仅播放已生成的离线配音
        if tts.config.mode == .offlineAudiobook {
            if let local = connection.loadLocalOfflineAudiobook(projectId: pid, chapterId: detail.id) {
                tts.startOfflineAudiobook(
                    projectId: pid,
                    chapter: detail,
                    manifest: local.manifest,
                    audioURL: local.audioURL,
                    startCharOffset: offset
                )
                return
            }

            if connection.readyAudiobookChapterIds.contains(detail.id) {
                showToast("正在加载本章离线配音...")
                Task {
                    if let downloaded = await connection.fetchOrDownloadOfflineAudiobook(projectId: pid, chapterId: detail.id) {
                        tts.startOfflineAudiobook(
                            projectId: pid,
                            chapter: detail,
                            manifest: downloaded.manifest,
                            audioURL: downloaded.audioURL,
                            startCharOffset: offset
                        )
                    } else {
                        showToast("本章离线配音拉取失败，请检查网络或重新生成")
                    }
                }
                return
            }

            // 兜底刷新一次服务端离线状态，防止刚跑完还没刷新列表
            showToast("正在查询本章离线配音...")
            Task {
                _ = try? await connection.fetchAudiobookStatus(projectId: pid)
                if connection.readyAudiobookChapterIds.contains(detail.id),
                   let downloaded = await connection.fetchOrDownloadOfflineAudiobook(projectId: pid, chapterId: detail.id) {
                    tts.startOfflineAudiobook(
                        projectId: pid,
                        chapter: detail,
                        manifest: downloaded.manifest,
                        audioURL: downloaded.audioURL,
                        startCharOffset: offset
                    )
                } else {
                    showToast("本章尚未生成离线配音，可在控制台生成或切换其他朗读模式")
                }
            }
            return
        }

        tts.startReading(projectId: pid, chapter: detail, startCharOffset: offset)
    }

    private func attachTTSNextChapterHook() {
        tts.onRequestNextChapter = { [connection] in
            guard let pid = connection.selectedProjectId else { return nil }
            let nextIdx = self.currentChapterIndex + 1
            guard nextIdx >= 0 && nextIdx < self.chapters.count else { return nil }
            let target = self.chapters[nextIdx]
            let detail: ChapterDetail?
            if let pre = self.nextChapterPreload, pre.detail.id == target.id {
                detail = pre.detail
            } else if let cached = connection.loadCachedChapterDetail(projectId: pid, chapterId: target.id),
                      self.isCacheFresh(cached, for: target) {
                detail = cached
            } else {
                detail = try? await connection.fetchChapterDetail(projectId: pid, chapterId: target.id)
            }
            guard let detail else { return nil }

            // 仅在离线配音模式下自动拉取下一章离线配音
            var offlinePack: (AudiobookManifest, URL)? = nil
            if self.tts.config.mode == .offlineAudiobook || self.tts.isPlayingOfflineAudio {
                offlinePack = connection.loadLocalOfflineAudiobook(projectId: pid, chapterId: detail.id)
                if offlinePack == nil && connection.readyAudiobookChapterIds.contains(detail.id) {
                    offlinePack = await connection.fetchOrDownloadOfflineAudiobook(projectId: pid, chapterId: detail.id)
                }
            }

            await MainActor.run {
                self.currentChapterIndex = nextIdx
                self.chapterDetail = detail
                self.repaginate(keepProgress: false)
            }
            self.schedulePreloadAdjacentChapters()
            return (chapter: detail, offline: offlinePack)
        }
    }

    private func handleTTSSegmentChanged(_ range: NSRange?) {
        guard let range,
              tts.isActive,
              let detail = chapterDetail,
              tts.currentChapterId == detail.id,
              theme.pageTransition != .scroll else { return }
        if let targetPage = slices.firstIndex(where: {
            NSIntersectionRange($0.range, range).length > 0 || NSLocationInRange(range.location, $0.range)
        }) {
            if targetPage != currentPage {
                if targetPage == currentPage + 1 {
                    programmaticTurnDirection = 1
                    programmaticTurnToken &+= 1
                } else if targetPage == currentPage - 1 {
                    programmaticTurnDirection = -1
                    programmaticTurnToken &+= 1
                } else {
                    currentPage = targetPage
                }
            }
        }
    }

    // MARK: - 自动翻页

    @ViewBuilder
    private func autoTurnCapsule(p: AntigravityPalette) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isAutoTurnPaused ? "pause.fill" : "play.fill")
                .font(.caption2)
                .foregroundColor(p.accent)
            Text(isAutoTurnPaused ? "自动翻页已暂停" : "自动翻页 · \(Int(theme.autoPageTurnInterval))s")
                .font(.caption.weight(.medium))
                .foregroundColor(p.textPrimary)

            Button(isAutoTurnPaused ? "继续" : "暂停") {
                isAutoTurnPaused.toggle()
            }
            .font(.caption.weight(.semibold))
            .foregroundColor(p.accent)

            Button {
                theme.autoPageTurnEnabled = false
                isAutoTurnPaused = false
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(p.textSecondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(p.bgSurface.opacity(0.92))
        .overlay(Capsule().stroke(p.borderSubtle, lineWidth: 0.8))
        .clipShape(Capsule())
        .shadow(color: .black.opacity(p.isDark ? 0.35 : 0.12), radius: 6, y: 2)
    }

    private func runAutoPageTurnLoop() async {
        guard theme.autoPageTurnEnabled,
              isReaderVisible,
              !isOverlayShowing,
              !isAutoTurnPaused,
              !tts.isActive,
              crossPageSelectionRange == nil,
              chapterDetail != nil,
              theme.pageTransition != .scroll else { return }

        while !Task.isCancelled && theme.autoPageTurnEnabled && isReaderVisible && !isOverlayShowing && !isAutoTurnPaused && !tts.isActive {
            let ns = UInt64(max(3.0, theme.autoPageTurnInterval) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled else { break }
            guard theme.autoPageTurnEnabled && isReaderVisible && !isOverlayShowing && !isAutoTurnPaused && !tts.isActive && crossPageSelectionRange == nil else {
                break
            }
            let hasMoreInChapter = currentPage + 1 < slices.count
            let hasMoreChapters = currentChapterIndex + 1 < chapters.count
            if hasMoreInChapter || hasMoreChapters {
                programmaticTurnDirection = 1
                programmaticTurnToken &+= 1
            } else {
                theme.autoPageTurnEnabled = false
                showToast("已自动翻至全书末尾")
                break
            }
        }
    }

    // MARK: - 尺寸与全文搜索导航条

    private func updateContainerSize(_ newSize: CGSize) {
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if bookmarkToast == text {
                    bookmarkToast = nil
                }
            }
        }
    }

    // MARK: - 上下滚动模式（支持朗读高亮定位与点击段落切换）

    private struct ScrollParagraphItem: Identifiable {
        let id: Int
        let text: String
        let globalRange: NSRange
        let isHeading: Bool
    }

    private func buildScrollParagraphs(for detail: ChapterDetail) -> [ScrollParagraphItem] {
        let normalized = detail.content.replacingOccurrences(of: "\r\n", with: "\n")
        let ns = normalized as NSString
        var items: [ScrollParagraphItem] = []
        var loc = 0
        var idx = 0
        var seenFirstNonEmpty = false
        while loc < ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: loc, length: 0))
            loc = NSMaxRange(lineRange)
            let rawLine = ns.substring(with: lineRange)
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let isHeading = !seenFirstNonEmpty && PaginationEngine.isChapterHeadingLine(trimmed, chapterTitle: detail.title)
            seenFirstNonEmpty = true
            items.append(ScrollParagraphItem(id: idx, text: trimmed, globalRange: lineRange, isHeading: isHeading))
            idx += 1
        }
        return items
    }

    @ViewBuilder
    private func scrollReaderView(detail: ChapterDetail, p: AntigravityPalette) -> some View {
        let paragraphs = buildScrollParagraphs(for: detail)
        let ttsRange = currentTTSHighlightRange

        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: theme.paragraphSpacing) {
                    ForEach(paragraphs) { item in
                        let isSpeaking = ttsRange.map { NSIntersectionRange(item.globalRange, $0).length > 0 } ?? false
                        Text(item.isHeading ? item.text : (theme.firstLineIndent ? "　　\(item.text)" : item.text))
                            .font(.system(size: item.isHeading ? (theme.fontSize + 2) : theme.fontSize, weight: item.isHeading ? .bold : .regular))
                            .foregroundColor(p.textPrimary)
                            .lineSpacing(theme.lineSpacing)
                            .padding(.horizontal, isSpeaking ? 6 : 0)
                            .padding(.vertical, isSpeaking ? 4 : 0)
                            .background(isSpeaking ? p.accent.opacity(0.22) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(item.id)
                            .onTapGesture {
                                if tts.isActive && tts.currentChapterId == detail.id {
                                    tts.jumpToOffset(item.globalRange.location)
                                } else {
                                    onToggleOverlay()
                                }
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
            }
            .onChange(of: tts.currentSegmentRange) { newRange in
                guard let newRange,
                      tts.isActive,
                      tts.currentChapterId == detail.id,
                      let hit = paragraphs.first(where: { NSIntersectionRange($0.globalRange, newRange).length > 0 }) else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(hit.id, anchor: .center)
                }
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
            Text("轻点屏幕中间呼出控制栏，可切换或导入 TXT/EPUB 小说，或返回 AGY 对话写第一章。")
                .font(.subheadline)
                .foregroundColor(p.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 12) {
                Button("书架与导入") { onOpenBookshelf() }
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

    // MARK: - 章节加载、缓存与防串章校验

    /// 修复长篇小说（>120章）估算 charCount != 精确 charCount 导致本地缓存 100% 失效的核心校验
    private func isCacheFresh(_ cached: ChapterDetail, for summary: ChapterSummary) -> Bool {
        abs(cached.updatedAt - summary.updatedAt) < 1.0 && cached.title == summary.title
    }

    private func scheduleLoadChapter(at index: Int, keepPage: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil, targetCharOffset: Int? = nil) {
        chapterLoadTask?.cancel()
        chapterLoadTask = Task {
            await loadChapter(
                at: index,
                keepPage: keepPage,
                jumpToEnd: jumpToEnd,
                restoredPage: restoredPage,
                targetCharOffset: targetCharOffset
            )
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
                  let saved = connection.loadReadingProgress(projectId: pid),
                  let matched = list.firstIndex(where: { $0.id == saved.chapterId }) {
            targetIdx = matched
            initialSavedPage = saved.page
            initialSavedOffset = saved.charOffset
        }
        return (targetIdx, initialSavedPage, initialSavedOffset)
    }

    private func loadCurrentProjectChapters(preserveCurrent: Bool = false) async {
        guard let pid = connection.selectedProjectId else {
            chapters = []
            chapterDetail = nil
            slices = []
            prevChapterPreload = nil
            nextChapterPreload = nil
            bookmarks = []
            syncBridge()
            return
        }
        bookmarks = connection.loadBookmarks(projectId: pid)
        Task { _ = try? await connection.fetchAudiobookStatus(projectId: pid) }

        var hydratedFromCache = false
        if let cachedList = connection.loadCachedChapters(projectId: pid), !cachedList.isEmpty {
            let target = resolveTargetFromList(cachedList, pid: pid, preserveCurrent: preserveCurrent)
            let targetId = cachedList[target.index].id
            if let cachedDetail = connection.loadCachedChapterDetail(projectId: pid, chapterId: targetId) {
                guard pid == connection.selectedProjectId else { return }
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
            await syncChaptersSilently()
            schedulePreloadAdjacentChapters()
            return
        }

        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await connection.fetchChapters(projectId: pid)
            guard pid == connection.selectedProjectId else { return }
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
            guard pid == connection.selectedProjectId else { return }
            if chapterDetail == nil {
                chapters = []
                syncBridge()
            }
        }
    }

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
            guard pid == connection.selectedProjectId else { return }
            let listChanged = (list != chapters)
            if listChanged {
                self.chapters = list
                connection.chapters = list
            }
            if list.isEmpty { return }
            if let cur = chapterDetail, let idx = list.firstIndex(where: { $0.id == cur.id }) {
                currentChapterIndex = idx
                let summary = list[idx]
                // 使用 mtime + 标题判断是否真正更新，不再比较长篇估算字数 charCount
                let currentChanged = (abs(summary.updatedAt - cur.updatedAt) >= 1.0 || summary.title != cur.title)
                if currentChanged {
                    let detail = try await connection.fetchChapterDetail(projectId: pid, chapterId: cur.id)
                    guard pid == connection.selectedProjectId else { return }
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
                    schedulePreloadAdjacentChapters()
                }
            } else {
                let safeIdx = min(currentChapterIndex, list.count - 1)
                await loadChapter(at: safeIdx, keepPage: true)
            }
        } catch {}
    }

    private func loadChapter(at index: Int, keepPage: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil, targetCharOffset: Int? = nil) async {
        guard let pid = connection.selectedProjectId, index >= 0, index < chapters.count else { return }
        let isSwitchingChapter = (chapterDetail?.id != chapters[index].id)
        currentChapterIndex = index
        let summary = chapters[index]
        if isSwitchingChapter {
            preloadTask?.cancel()
            prevChapterPreload = nil
            nextChapterPreload = nil
        }

        if let cached = connection.loadCachedChapterDetail(projectId: pid, chapterId: summary.id),
           isCacheFresh(cached, for: summary) {
            guard !Task.isCancelled, pid == connection.selectedProjectId else { return }
            if keepPage,
               targetCharOffset == nil,
               !jumpToEnd,
               restoredPage == nil,
               let existing = chapterDetail,
               existing.id == cached.id,
               existing.content == cached.content,
               existing.title == cached.title,
               !slices.isEmpty {
                syncBridge(immediateProgressSync: isSwitchingChapter)
                schedulePreloadAdjacentChapters()
                return
            }
            chapterDetail = cached
            repaginate(keepProgress: keepPage, jumpToEnd: jumpToEnd, restoredPage: restoredPage, targetCharOffset: targetCharOffset, immediateProgressSync: isSwitchingChapter)
            schedulePreloadAdjacentChapters()
            return
        }

        do {
            let detail = try await connection.fetchChapterDetail(projectId: pid, chapterId: summary.id)
            guard !Task.isCancelled, pid == connection.selectedProjectId else { return }
            if keepPage,
               targetCharOffset == nil,
               !jumpToEnd,
               restoredPage == nil,
               let existing = chapterDetail,
               existing.id == detail.id,
               existing.content == detail.content,
               existing.title == detail.title,
               !slices.isEmpty {
                syncBridge(immediateProgressSync: isSwitchingChapter)
                return
            }
            chapterDetail = detail
            repaginate(keepProgress: keepPage, jumpToEnd: jumpToEnd, restoredPage: restoredPage, targetCharOffset: targetCharOffset, immediateProgressSync: isSwitchingChapter)
            schedulePreloadAdjacentChapters()
        } catch {}
    }

    /// 延迟 120ms 在后台错峰批量预取前后多章（1 次 batch 请求拉取前 1 章 + 后 3 章），连续翻章 0ms 本地秒开
    private func schedulePreloadAdjacentChapters() {
        preloadTask?.cancel()
        preloadTask = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            await preloadAdjacentChapters()
        }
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

    private func preloadAdjacentChapters() async {
        guard let pid = connection.selectedProjectId,
              containerSize.width > 50,
              containerSize.height > 100 else { return }

        let idx = currentChapterIndex
        let candidateIndices = [idx - 1, idx + 1, idx + 2, idx + 3].filter { $0 >= 0 && $0 < chapters.count }
        let missingIds: [String] = candidateIndices.compactMap { i in
            let s = chapters[i]
            if let cached = connection.loadCachedChapterDetail(projectId: pid, chapterId: s.id),
               isCacheFresh(cached, for: s) {
                return nil
            }
            return s.id
        }

        if !missingIds.isEmpty {
            _ = await connection.fetchChaptersBatch(projectId: pid, chapterIds: missingIds)
            guard !Task.isCancelled, pid == connection.selectedProjectId, currentChapterIndex == idx else { return }
        }

        let prevSummary: ChapterSummary? = (idx > 0 && idx - 1 < chapters.count) ? chapters[idx - 1] : nil
        let nextSummary: ChapterSummary? = (idx + 1 < chapters.count) ? chapters[idx + 1] : nil

        if let prev = prevSummary {
            if prevChapterPreload?.detail.id != prev.id || abs((prevChapterPreload?.detail.updatedAt ?? 0) - prev.updatedAt) >= 1.0 {
                let detail: ChapterDetail?
                if let cached = connection.loadCachedChapterDetail(projectId: pid, chapterId: prev.id),
                   isCacheFresh(cached, for: prev) {
                    detail = cached
                } else {
                    detail = try? await connection.fetchChapterDetail(projectId: pid, chapterId: prev.id)
                }
                if let detail, !Task.isCancelled, pid == connection.selectedProjectId, currentChapterIndex == idx {
                    prevChapterPreload = PreloadedChapter(detail: detail, slices: paginateChapter(detail))
                }
            }
        } else {
            prevChapterPreload = nil
        }

        if let next = nextSummary {
            if nextChapterPreload?.detail.id != next.id || abs((nextChapterPreload?.detail.updatedAt ?? 0) - next.updatedAt) >= 1.0 {
                let detail: ChapterDetail?
                if let cached = connection.loadCachedChapterDetail(projectId: pid, chapterId: next.id),
                   isCacheFresh(cached, for: next) {
                    detail = cached
                } else {
                    detail = try? await connection.fetchChapterDetail(projectId: pid, chapterId: next.id)
                }
                if let detail, !Task.isCancelled, pid == connection.selectedProjectId, currentChapterIndex == idx {
                    nextChapterPreload = PreloadedChapter(detail: detail, slices: paginateChapter(detail))
                }
            }
        } else {
            nextChapterPreload = nil
        }
    }

    private func jumpToSavedLocation(_ loc: SavedReadingPosition) async {
        await jumpToSavedLocation(savedLocation: loc)
    }

    private func jumpToSavedLocation(savedLocation loc: SavedReadingPosition) async {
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
            scheduleLoadChapter(at: idx, keepPage: false)
        }
    }

    private func goPreviousChapter(jumpToLastPage: Bool) {
        guard currentChapterIndex > 0 else { return }
        hasUserNavigatedCurrentBook = true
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
            syncBridge(immediateProgressSync: true)
            schedulePreloadAdjacentChapters()
            return
        }
        prevChapterPreload = nil
        scheduleLoadChapter(at: targetIdx, keepPage: false, jumpToEnd: jumpToLastPage)
    }

    private func goNextChapter() {
        guard currentChapterIndex + 1 < chapters.count else { return }
        hasUserNavigatedCurrentBook = true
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
            syncBridge(immediateProgressSync: true)
            schedulePreloadAdjacentChapters()
            return
        }
        nextChapterPreload = nil
        scheduleLoadChapter(at: targetIdx, keepPage: false)
    }

    private func repaginate(keepProgress: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil, targetCharOffset: Int? = nil, reformatPreloads: Bool = false, immediateProgressSync: Bool = false) {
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
            currentPage = 0
        }
        if reformatPreloads {
            if let prev = prevChapterPreload {
                prevChapterPreload = PreloadedChapter(detail: prev.detail, slices: paginateChapter(prev.detail))
            }
            if let next = nextChapterPreload {
                nextChapterPreload = PreloadedChapter(detail: next.detail, slices: paginateChapter(next.detail))
            }
        }
        syncBridge(immediateProgressSync: immediateProgressSync)
    }

    private func syncBridge(immediateProgressSync: Bool = false) {
        let curOffset = (currentPage >= 0 && currentPage < slices.count) ? slices[currentPage].range.location : 0
        if let pid = connection.selectedProjectId, let cid = chapterDetail?.id, !slices.isEmpty {
            connection.saveReadingProgress(
                projectId: pid,
                chapterId: cid,
                page: currentPage,
                charOffset: curOffset,
                immediate: immediateProgressSync
            )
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
