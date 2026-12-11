import Combine
import SwiftUI
import UIKit

struct ReaderControlBridge {
    var currentChapterIndex = 0
    var totalChapters = 0
    var currentChapterId: String?
    var currentChapterTitle = ""
    var currentPage = 0
    var totalPages = 1
    var currentCharOffset = 0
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
    @Binding var refreshCacheRequestToken: Int
    @Binding var isRefreshingCache: Bool

    let safeTop, safeBottom: CGFloat
    let isReaderVisible, isOverlayShowing: Bool
    let onSendRewriteToAGY: (RewriteDraft) -> Void
    let onSwitchToChat, onToggleOverlay, onOpenBookshelf, onOpenTTSSettings: () -> Void

    @State private var chapters: [ChapterSummary] = []
    @State private var currentChapterIndex = 0
    @State private var chapterDetail: ChapterDetail?
    @State private var slices: [PageSlice] = []
    @State private var prevChapterPreload: PreloadedChapter?
    @State private var nextChapterPreload: PreloadedChapter?
    @State private var currentPage = 0
    @State private var containerSize: CGSize = .zero
    @State private var isLoading = false
    @State private var bookmarkToast: String?
    @State private var manualEditItem: IdentifiablePayload?
    @State private var crossPageSelectionRange: NSRange?
    @State private var programmaticTurnToken = 0
    @State private var programmaticTurnDirection = 1
    @State private var isAutoTurnPaused = false
    @State private var autoTurnResetTick = 0
    @State private var preloadTask: Task<Void, Never>?
    @State private var chapterLoadTask: Task<Void, Never>?
    @State private var chapterUpdateDebounceTask: Task<Void, Never>?
    @State private var isTTSBarCollapsed = false
    @State private var hasUserNavigatedCurrentBook = false

    private var currentHighlightRange: NSRange? {
        guard activeSearchHits.indices.contains(activeSearchIndex), let detail = chapterDetail,
              activeSearchHits[activeSearchIndex].chapterId == detail.id else { return nil }
        let hit = activeSearchHits[activeSearchIndex]
        return NSRange(location: hit.offset, length: hit.length)
    }

    private var currentTTSHighlightRange: NSRange? {
        guard tts.isActive, let detail = chapterDetail, tts.currentProjectId == connection.selectedProjectId, tts.currentChapterId == detail.id else { return nil }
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
            chapters = []; chapterDetail = nil; slices = []; prevChapterPreload = nil; nextChapterPreload = nil
            preloadTask?.cancel(); chapterLoadTask?.cancel(); currentChapterIndex = 0; currentPage = 0
            hasUserNavigatedCurrentBook = false; crossPageSelectionRange = nil
            if tts.isActive && tts.currentProjectId != (newPid ?? "") { tts.stop() }
            syncBridge()
            Task { await loadCurrentProjectChapters() }
        }
        .onChange(of: targetChapterHint) { if let h = $0 { targetChapterHint = nil; hasUserNavigatedCurrentBook = true; Task { await jumpToChapter(hint: h) } } }
        .onChange(of: requestedJumpLocation) { if let l = $0 { requestedJumpLocation = nil; hasUserNavigatedCurrentBook = true; Task { await jumpToSavedLocation(l) } } }
        .onChange(of: requestedPage) { if let pg = $0 { requestedPage = nil; hasUserNavigatedCurrentBook = true; crossPageSelectionRange = nil; currentPage = max(0, min(pg, max(0, slices.count - 1))) } }
        .onChange(of: requestedChapterIndex) { if let idx = $0 { requestedChapterIndex = nil; hasUserNavigatedCurrentBook = true; crossPageSelectionRange = nil; scheduleLoadChapter(at: idx, keepPage: false) } }
        .onChange(of: startTTSRequestToken) { _ in startTTS(fromOffset: slices.indices.contains(currentPage) ? slices[currentPage].range.location : 0) }
        .onChange(of: refreshCacheRequestToken) { _ in Task { await forceRefreshReaderCachePreservingPosition() } }
        .onChange(of: tts.lastError) { if let e = $0, !e.isEmpty { withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) { isTTSBarCollapsed = false } } }
        .onChange(of: currentPage) { _ in autoTurnResetTick &+= 1; syncBridge() }
        .onReceive(connection.userStateSyncedSubject) {
            guard let pid = connection.selectedProjectId else { return }
            bookmarks = connection.loadBookmarks(projectId: pid)
            guard !hasUserNavigatedCurrentBook, let saved = connection.loadReadingProgress(projectId: pid) else { return }
            let curOff = slices.indices.contains(currentPage) ? slices[currentPage].range.location : 0
            if chapterDetail?.id != saved.chapterId || abs(curOff - saved.charOffset) > 10 {
                Task { await jumpToSavedLocation(SavedReadingPosition(chapterId: saved.chapterId, charOffset: saved.charOffset)) }
            }
        }
        .onChange(of: tts.currentSegmentRange) { handleTTSSegmentChanged($0) }
        .onChange(of: theme.typographySignature) { _ in repaginate(keepProgress: true, reformatPreloads: true) }
        .onReceive(connection.chapterUpdatedSubject) { pid, _ in
            guard pid == connection.selectedProjectId else { return }
            chapterUpdateDebounceTask?.cancel()
            chapterUpdateDebounceTask = Task { try? await Task.sleep(nanoseconds: 800_000_000); if !Task.isCancelled { await syncChaptersSilently(forceRefresh: true) } }
        }
        .task(id: connection.isStreaming) {
            while !Task.isCancelled && connection.isStreaming { try? await Task.sleep(nanoseconds: 3_000_000_000); if !Task.isCancelled { await syncChaptersSilently() } }
        }
        .task(id: autoTurnTaskKey) { await runAutoPageTurnLoop() }
        .onChange(of: connection.isStreaming) { if !$0 { Task { await syncChaptersSilently() } } }
        .onAppear { attachTTSNextChapterHook() }
        .sheet(item: $manualEditItem) { wrap in
            if let pid = connection.selectedProjectId, let detail = chapterDetail {
                ManualEditSheet(chapterTitle: detail.title, originalText: wrap.payload.selectedText) { newText in
                    let updated = try await connection.replaceExcerpt(projectId: pid, chapterId: detail.id, originalText: wrap.payload.selectedText, newText: newText, offsetHint: wrap.payload.globalOffset)
                    crossPageSelectionRange = nil; chapterDetail = updated; repaginate(keepProgress: true)
                }
            }
        }
    }

    // MARK: - 内容画布与悬浮浮层

    private func readerContentLayer(p: AntigravityPalette) -> some View {
        let topIn = max(safeTop * 0.72, 12), botIn = max(safeBottom * 0.45, 10)
        return GeometryReader { geo in
            let size = CGSize(width: max(100, geo.size.width - theme.horizontalPadding * 2), height: max(160, geo.size.height - topIn - botIn - 56))
            Group {
                if isLoading && chapterDetail == nil {
                    ProgressView("加载章节中...").foregroundColor(p.textSecondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if chapters.isEmpty {
                    emptyReaderState(p: p)
                } else if let detail = chapterDetail {
                    if theme.pageTransition == .scroll {
                        scrollReaderView(detail: detail, p: p)
                    } else if !slices.isEmpty {
                        PageCurlContainerView(
                            chapterId: detail.id, slices: slices, fullChapterText: detail.content, chapterTitle: detail.title,
                            currentPage: $currentPage, transitionMode: theme.pageTransition, horizontalPadding: theme.horizontalPadding,
                            topSafeInset: topIn, bottomSafeInset: botIn, palette: p, styleSignature: theme.typographySignature,
                            isDark: theme.mode == .dark, hasPreviousChapter: currentChapterIndex > 0, hasNextChapter: currentChapterIndex + 1 < chapters.count,
                            prevPreload: prevChapterPreload, nextPreload: nextChapterPreload, isCurrentPageBookmarked: { isPageBookmarked(pageIndex: $0) },
                            highlightGlobalRange: currentHighlightRange, ttsHighlightGlobalRange: currentTTSHighlightRange,
                            isTTSActive: tts.isActive && tts.currentChapterId == detail.id, crossPageSelectionGlobalRange: crossPageSelectionRange,
                            programmaticTurnToken: programmaticTurnToken, programmaticTurnDirection: programmaticTurnDirection,
                            onNeedPreviousChapter: { crossPageSelectionRange = nil; goPreviousChapter(jumpToLastPage: true) },
                            onNeedNextChapter: { crossPageSelectionRange = nil; goNextChapter() },
                            onToggleOverlay: onToggleOverlay, onSwipeDownBookmark: { toggleCurrentPageBookmark() },
                            onManualEdit: { crossPageSelectionRange = nil; manualEditItem = IdentifiablePayload(payload: $0) },
                            onDeleteSelection: { crossPageSelectionRange = nil; deleteSelectionDirectly($0, detail: detail) },
                            onSendToAGY: { crossPageSelectionRange = nil; sendPayloadToAGY($0, detail: detail) },
                            onStartTTSFromOffset: { crossPageSelectionRange = nil; startTTS(fromOffset: $0) },
                            onTapParagraphOffset: { if tts.isActive { tts.jumpToOffset($0) } },
                            onCrossPageSelectionUpdate: { crossPageSelectionRange = $0 },
                            onRequestCrossPageTurn: { handleCrossPageTurnRequest(direction: $0, currentMergedRange: $1) }
                        )
                        .id(theme.pageTransition.rawValue).ignoresSafeArea()
                    }
                }
            }
            .onAppear { updateContainerSize(size); Task { await loadCurrentProjectChapters() } }
            .onChange(of: geo.size) { _ in if manualEditItem == nil { updateContainerSize(size) } }
        }
        .ignoresSafeArea(.container, edges: .all).ignoresSafeArea(.keyboard, edges: .bottom)
    }

    @ViewBuilder
    private func floatingOverlaysLayer(p: AntigravityPalette) -> some View {
        if let toast = bookmarkToast {
            VStack {
                Text(toast).font(.caption.weight(.medium)).foregroundColor(p.textPrimary)
                    .padding(.horizontal, 14).padding(.vertical, 8).background(p.bgElevated.opacity(0.95))
                    .overlay(Capsule().stroke(p.borderSubtle, lineWidth: 0.8)).clipShape(Capsule())
                    .padding(.top, max(safeTop, 14) + (isOverlayShowing ? 68 : 8))
                Spacer()
            }.transition(.opacity).allowsHitTesting(false)
        }
        VStack {
            Spacer()
            if let cross = crossPageSelectionRange, let detail = chapterDetail {
                crossPageSelectionBar(range: cross, detail: detail, p: p).padding(.bottom, max(safeBottom * 0.5, 6)).transition(.move(edge: .bottom).combined(with: .opacity))
            } else if !activeSearchHits.isEmpty {
                searchNavigationBar(p: p).padding(.bottom, max(safeBottom * 0.5, 6)).transition(.move(edge: .bottom).combined(with: .opacity))
            } else if tts.isActive && !isOverlayShowing {
                if isTTSBarCollapsed {
                    ttsCollapsedBottomBar(p: p).padding(.bottom, max(safeBottom * 0.2, 2)).transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    ttsFloatingBar(p: p).padding(.bottom, max(safeBottom * 0.5, 6)).transition(.move(edge: .bottom).combined(with: .opacity))
                }
            } else if theme.autoPageTurnEnabled && !isOverlayShowing && !chapters.isEmpty {
                autoTurnCapsule(p: p).padding(.bottom, max(safeBottom * 0.5, 10) + 8).transition(.opacity)
            }
        }
    }

    // MARK: - 跨页选区栏、朗读悬浮条（含贴底折叠）、搜索条与自动翻页

    private func crossPageSelectionBar(range: NSRange, detail: ChapterDetail, p: AntigravityPalette) -> some View {
        VStack(spacing: 8) {
            HStack {
                Label("已跨页选中 \(range.length) 字", systemImage: "text.badge.checkmark").font(.caption.weight(.semibold)).foregroundColor(p.textPrimary)
                Spacer()
                Button { handleCrossPageTurnRequest(direction: -1, currentMergedRange: range) } label: {
                    Image(systemName: "chevron.left").font(.caption.weight(.semibold)).foregroundColor(currentPage > 0 ? p.textPrimary : p.textSecondary.opacity(0.4))
                        .padding(.horizontal, 8).padding(.vertical, 5).background(p.bgElevated).clipShape(Capsule())
                }.disabled(currentPage <= 0)
                Button { handleCrossPageTurnRequest(direction: 1, currentMergedRange: range) } label: {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundColor(currentPage + 1 < slices.count ? p.textPrimary : p.textSecondary.opacity(0.4))
                        .padding(.horizontal, 8).padding(.vertical, 5).background(p.bgElevated).clipShape(Capsule())
                }.disabled(currentPage + 1 >= slices.count)
            }
            HStack(spacing: 8) {
                crossActionBtn("修改", "pencil", fg: p.textPrimary, bg: p.bgElevated) {
                    if let pl = TextSelectionPayload.build(from: detail.content, globalRange: range) { crossPageSelectionRange = nil; manualEditItem = IdentifiablePayload(payload: pl) }
                }
                crossActionBtn("删除", "trash", fg: .white, bg: p.danger) {
                    if let pl = TextSelectionPayload.build(from: detail.content, globalRange: range) { crossPageSelectionRange = nil; deleteSelectionDirectly(pl, detail: detail) }
                }
                crossActionBtn("发给AGY", "sparkles", fg: .white, bg: p.accent) {
                    if let pl = TextSelectionPayload.build(from: detail.content, globalRange: range) { crossPageSelectionRange = nil; sendPayloadToAGY(pl, detail: detail) }
                }
                crossActionBtn("复制", "doc.on.doc", fg: p.textPrimary, bg: p.bgElevated) {
                    if let pl = TextSelectionPayload.build(from: detail.content, globalRange: range) {
                        UIPasteboard.general.string = pl.selectedText; crossPageSelectionRange = nil; showToast("已复制 \(pl.selectedText.count) 字")
                    }
                }
                Button("取消") { crossPageSelectionRange = nil }.font(.caption.weight(.medium)).foregroundColor(p.textSecondary).padding(.horizontal, 10).padding(.vertical, 8)
            }
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 12).background(p.bgSurface.opacity(0.98))
        .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
    }

    private func crossActionBtn(_ title: String, _ icon: String, fg: Color, bg: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.caption.weight(.semibold)).foregroundColor(fg).frame(maxWidth: .infinity).padding(.vertical, 8).background(bg).clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func handleCrossPageTurnRequest(direction: Int, currentMergedRange: NSRange) {
        guard !slices.isEmpty else { return }
        if direction > 0 {
            guard currentPage + 1 < slices.count else { return showToast("已到本章最后一页") }
            let next = slices[currentPage + 1]
            let newEnd = next.range.location + min(40, max(1, next.range.length))
            crossPageSelectionRange = NSRange(location: currentMergedRange.location, length: max(1, newEnd - currentMergedRange.location))
        } else {
            guard currentPage > 0 else { return showToast("已到本章第一页") }
            let prev = slices[currentPage - 1]
            let newStart = max(prev.range.location, NSMaxRange(prev.range) - min(40, max(1, prev.range.length)))
            crossPageSelectionRange = NSRange(location: newStart, length: max(1, NSMaxRange(currentMergedRange) - newStart))
        }
        programmaticTurnDirection = direction > 0 ? 1 : -1; programmaticTurnToken &+= 1
    }

    private func deleteSelectionDirectly(_ payload: TextSelectionPayload, detail: ChapterDetail) {
        guard let pid = connection.selectedProjectId else { return }
        Task {
            do {
                let updated = try await connection.replaceExcerpt(projectId: pid, chapterId: detail.id, originalText: payload.selectedText, newText: "", offsetHint: payload.globalOffset)
                chapterDetail = updated; repaginate(keepProgress: true); showToast("已删除 \(payload.selectedText.count) 字")
            } catch { showToast("删除失败：\(error.localizedDescription)") }
        }
    }

    private func sendPayloadToAGY(_ payload: TextSelectionPayload, detail: ChapterDetail) {
        guard let pid = connection.selectedProjectId else { return }
        onSendRewriteToAGY(RewriteDraft(projectId: pid, excerpt: ExcerptContext(
            chapterId: detail.id, chapterTitle: detail.title, selectedText: payload.selectedText,
            contextBefore: payload.contextBefore, contextAfter: payload.contextAfter, instruction: ""
        )))
    }

    private func ttsFloatingBar(p: AntigravityPalette) -> some View {
        VStack(spacing: 8) {
            if let err = tts.lastError, !err.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundColor(p.danger)
                    Text(err).font(.caption2).foregroundColor(p.danger).lineLimit(2)
                    Spacer()
                    Button("配置") { onOpenTTSSettings() }.font(.caption2.weight(.semibold)).foregroundColor(p.accent)
                }
            }
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        if tts.isSynthesizing { ProgressView().scaleEffect(0.65) }
                        else { Image(systemName: tts.isPlaying ? "waveform" : "pause.circle").font(.caption2).foregroundColor(p.accent) }
                        Text("\(tts.isPlayingOfflineAudio ? "离线 · \(tts.offlineVoiceName)" : tts.config.mode.displayName) · \(tts.currentSegmentIndex + 1)/\(max(1, tts.totalSegments))")
                            .font(.caption.weight(.semibold)).foregroundColor(p.textPrimary)
                    }
                    Text(ttsSubtitleText).font(.caption2).foregroundColor(p.textSecondary).lineLimit(1)
                }
                Spacer(minLength: 4)
                Button { tts.previousSegment() } label: { Image(systemName: "backward.end.fill").font(.system(size: 16)).foregroundColor(p.textPrimary).frame(width: 30, height: 30) }
                Button { tts.togglePlayPause() } label: { Image(systemName: tts.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 30)).foregroundColor(p.accent) }
                Button { tts.nextSegment() } label: { Image(systemName: "forward.end.fill").font(.system(size: 16)).foregroundColor(p.textPrimary).frame(width: 30, height: 30) }
                Button { withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) { isTTSBarCollapsed = true } } label: {
                    Image(systemName: "chevron.down").font(.system(size: 14, weight: .semibold)).foregroundColor(p.textSecondary).frame(width: 26, height: 28)
                }
                Button { onToggleOverlay() } label: { Image(systemName: "slider.horizontal.3").font(.system(size: 15)).foregroundColor(p.textSecondary).frame(width: 26, height: 28) }
                Button { tts.stop() } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 19)).foregroundColor(p.textSecondary).frame(width: 26, height: 28) }
            }
        }
        .surfaceCard(p, radius: 16, padding: 12)
        .shadow(color: .black.opacity(p.isDark ? 0.45 : 0.14), radius: 10, y: 3)
        .padding(.horizontal, 12).padding(.bottom, 10)
    }

    private func ttsCollapsedBottomBar(p: AntigravityPalette) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                if tts.isSynthesizing { ProgressView().scaleEffect(0.6) }
                else { Image(systemName: tts.isPlaying ? "waveform" : "pause.fill").font(.system(size: 11, weight: .semibold)).foregroundColor(p.accent) }
                Text("\(tts.isPlayingOfflineAudio ? "离线" : tts.config.mode.displayName) · \(tts.currentSegmentIndex + 1)/\(max(1, tts.totalSegments))")
                    .font(.caption2.weight(.semibold)).foregroundColor(p.textPrimary).lineLimit(1)
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) { isTTSBarCollapsed = false } }
            Button { tts.togglePlayPause() } label: {
                Image(systemName: tts.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 12, weight: .semibold)).foregroundColor(p.accent).frame(width: 24, height: 24)
            }.buttonStyle(.plain)
            Button { withAnimation(.spring(response: 0.26, dampingFraction: 0.88)) { isTTSBarCollapsed = false } } label: {
                Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold)).foregroundColor(p.textSecondary).frame(width: 22, height: 24)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 12).frame(height: 28).background(p.bgSurface.opacity(0.92))
        .overlay(Capsule().stroke(p.borderSubtle, lineWidth: 0.7)).clipShape(Capsule())
        .shadow(color: .black.opacity(p.isDark ? 0.35 : 0.12), radius: 5, y: 1)
    }

    private var ttsSubtitleText: String {
        if let secs = tts.sleepRemainingSeconds { return "定时剩余 \(secs / 60):\(String(format: "%02d", secs % 60)) · 点击正文段落可切句" }
        return tts.sleepTimerOption == .endOfChapter ? "播完本章停止 · 点击正文段落可切句" : "点击正文任意段落即可切换朗读"
    }

    private func startTTS(fromOffset offset: Int) {
        guard let pid = connection.selectedProjectId, let detail = chapterDetail else { return showToast("当前暂无可朗读章节") }
        attachTTSNextChapterHook()
        if tts.config.mode == .offlineAudiobook {
            if let local = connection.loadLocalOfflineAudiobook(projectId: pid, chapterId: detail.id) {
                tts.startOfflineAudiobook(projectId: pid, chapter: detail, manifest: local.manifest, audioURL: local.audioURL, startCharOffset: offset); return
            }
            showToast(connection.readyAudiobookChapterIds.contains(detail.id) ? "正在加载本章离线配音..." : "正在查询本章离线配音...")
            Task {
                if !connection.readyAudiobookChapterIds.contains(detail.id) { _ = try? await connection.fetchAudiobookStatus(projectId: pid) }
                if connection.readyAudiobookChapterIds.contains(detail.id),
                   let dl = await connection.fetchOrDownloadOfflineAudiobook(projectId: pid, chapterId: detail.id) {
                    tts.startOfflineAudiobook(projectId: pid, chapter: detail, manifest: dl.manifest, audioURL: dl.audioURL, startCharOffset: offset)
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
            guard self.chapters.indices.contains(nextIdx) else { return nil }
            let target = self.chapters[nextIdx]
            let detail: ChapterDetail?
            if let pre = self.nextChapterPreload, pre.detail.id == target.id { detail = pre.detail }
            else if let c = connection.loadCachedChapterDetail(projectId: pid, chapterId: target.id), self.isCacheFresh(c, for: target) { detail = c }
            else { detail = try? await connection.fetchChapterDetail(projectId: pid, chapterId: target.id) }
            guard let detail else { return nil }

            var offlinePack: (AudiobookManifest, URL)?
            if self.tts.config.mode == .offlineAudiobook || self.tts.isPlayingOfflineAudio {
                offlinePack = connection.loadLocalOfflineAudiobook(projectId: pid, chapterId: detail.id)
                if offlinePack == nil && connection.readyAudiobookChapterIds.contains(detail.id) {
                    offlinePack = await connection.fetchOrDownloadOfflineAudiobook(projectId: pid, chapterId: detail.id)
                }
            }
            await MainActor.run { self.currentChapterIndex = nextIdx; self.chapterDetail = detail; self.repaginate(keepProgress: false) }
            self.schedulePreloadAdjacentChapters()
            return (chapter: detail, offline: offlinePack)
        }
    }

    private func handleTTSSegmentChanged(_ range: NSRange?) {
        guard let range, tts.isActive, let detail = chapterDetail, tts.currentChapterId == detail.id, theme.pageTransition != .scroll,
              let target = slices.firstIndex(where: { NSIntersectionRange($0.range, range).length > 0 || NSLocationInRange(range.location, $0.range) }),
              target != currentPage else { return }
        if target == currentPage + 1 || target == currentPage - 1 {
            programmaticTurnDirection = target > currentPage ? 1 : -1; programmaticTurnToken &+= 1
        } else { currentPage = target }
    }

    private func autoTurnCapsule(p: AntigravityPalette) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isAutoTurnPaused ? "pause.fill" : "play.fill").font(.caption2).foregroundColor(p.accent)
            Text(isAutoTurnPaused ? "自动翻页已暂停" : "自动翻页 · \(Int(theme.autoPageTurnInterval))s").font(.caption.weight(.medium)).foregroundColor(p.textPrimary)
            Button(isAutoTurnPaused ? "继续" : "暂停") { isAutoTurnPaused.toggle() }.font(.caption.weight(.semibold)).foregroundColor(p.accent)
            Button { theme.autoPageTurnEnabled = false; isAutoTurnPaused = false } label: { Image(systemName: "xmark").font(.caption2.weight(.semibold)).foregroundColor(p.textSecondary) }
        }
        .padding(.horizontal, 14).padding(.vertical, 8).background(p.bgSurface.opacity(0.92))
        .overlay(Capsule().stroke(p.borderSubtle, lineWidth: 0.8)).clipShape(Capsule())
        .shadow(color: .black.opacity(p.isDark ? 0.35 : 0.12), radius: 6, y: 2)
    }

    private func runAutoPageTurnLoop() async {
        guard theme.autoPageTurnEnabled, isReaderVisible, !isOverlayShowing, !isAutoTurnPaused, !tts.isActive,
              crossPageSelectionRange == nil, chapterDetail != nil, theme.pageTransition != .scroll else { return }
        while !Task.isCancelled && theme.autoPageTurnEnabled && isReaderVisible && !isOverlayShowing && !isAutoTurnPaused && !tts.isActive {
            try? await Task.sleep(nanoseconds: UInt64(max(3.0, theme.autoPageTurnInterval) * 1_000_000_000))
            guard !Task.isCancelled, theme.autoPageTurnEnabled, isReaderVisible, !isOverlayShowing, !isAutoTurnPaused, !tts.isActive, crossPageSelectionRange == nil else { break }
            if currentPage + 1 < slices.count || currentChapterIndex + 1 < chapters.count {
                programmaticTurnDirection = 1; programmaticTurnToken &+= 1
            } else { theme.autoPageTurnEnabled = false; showToast("已自动翻至全书末尾"); break }
        }
    }

    private func updateContainerSize(_ newSize: CGSize) {
        if containerSize.height > 200 && newSize.height < containerSize.height * 0.72 { return }
        if abs(containerSize.width - newSize.width) > 1 || abs(containerSize.height - newSize.height) > 1 {
            containerSize = newSize; repaginate(keepProgress: true)
        }
    }

    private func searchNavigationBar(p: AntigravityPalette) -> some View {
        HStack(spacing: 10) {
            Button { navigateSearchHit(-1) } label: { Label("上一个", systemImage: "chevron.up").font(.caption.weight(.medium)) }.disabled(activeSearchHits.count <= 1)
            Text("\(activeSearchIndex + 1)/\(activeSearchHits.count)").font(.caption.monospacedDigit()).foregroundColor(p.textSecondary)
            Button { navigateSearchHit(1) } label: { Label("下一个", systemImage: "chevron.down").font(.caption.weight(.medium)) }.disabled(activeSearchHits.count <= 1)
            Spacer()
            if let origin = searchOriginPosition {
                Button("返回原进度") { activeSearchHits = []; searchOriginPosition = nil; Task { await jumpToSavedLocation(origin) } }
                    .font(.caption.weight(.semibold)).foregroundColor(p.accent)
            }
            Button("关闭") { activeSearchHits = []; searchOriginPosition = nil }.font(.caption.weight(.medium)).foregroundColor(p.textSecondary)
        }
        .foregroundColor(p.textPrimary).padding(.horizontal, 14).padding(.vertical, 12).background(p.bgSurface.opacity(0.96))
        .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
    }

    private func navigateSearchHit(_ delta: Int) {
        guard !activeSearchHits.isEmpty else { return }
        activeSearchIndex = (activeSearchIndex + delta + activeSearchHits.count) % activeSearchHits.count
        let hit = activeSearchHits[activeSearchIndex]
        Task { await jumpToSavedLocation(SavedReadingPosition(chapterId: hit.chapterId, charOffset: hit.offset)) }
    }

    private func isPageBookmarked(pageIndex: Int) -> Bool {
        guard let detail = chapterDetail, slices.indices.contains(pageIndex) else { return false }
        let r = slices[pageIndex].range
        return bookmarks.contains { $0.chapterId == detail.id && (NSLocationInRange($0.charOffset, r) || $0.charOffset == r.location) }
    }

    private func toggleCurrentPageBookmark() {
        guard let pid = connection.selectedProjectId, let detail = chapterDetail, slices.indices.contains(currentPage) else { return }
        let slice = slices[currentPage], r = slice.range
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let idx = bookmarks.firstIndex(where: { $0.chapterId == detail.id && (NSLocationInRange($0.charOffset, r) || $0.charOffset == r.location) }) {
            bookmarks.remove(at: idx); connection.saveBookmarks(bookmarks, projectId: pid); showToast("已取消本页书签")
        } else {
            let preview = slice.attributedText.string.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            bookmarks.insert(BookmarkItem(id: UUID().uuidString, chapterId: detail.id, chapterTitle: detail.title, charOffset: r.location, excerpt: String(preview.prefix(48)), createdAt: Date().timeIntervalSince1970), at: 0)
            connection.saveBookmarks(bookmarks, projectId: pid); showToast("已添加书签")
        }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) { bookmarkToast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.2)) { if bookmarkToast == text { bookmarkToast = nil } }
        }
    }

    // MARK: - 上下滚动模式与空状态

    private struct ScrollParagraph: Identifiable { let id: Int; let text: String; let range: NSRange; let isHeading: Bool }

    private func buildScrollParagraphs(_ detail: ChapterDetail) -> [ScrollParagraph] {
        let ns = detail.content.replacingOccurrences(of: "\r\n", with: "\n") as NSString
        var out: [ScrollParagraph] = [], loc = 0, idx = 0, seen = false
        while loc < ns.length {
            let lr = ns.lineRange(for: NSRange(location: loc, length: 0)); loc = NSMaxRange(lr)
            let trimmed = ns.substring(with: lr).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            out.append(ScrollParagraph(id: idx, text: trimmed, range: lr, isHeading: !seen && PaginationEngine.isChapterHeadingLine(trimmed, chapterTitle: detail.title)))
            seen = true; idx += 1
        }
        return out
    }

    private func scrollReaderView(detail: ChapterDetail, p: AntigravityPalette) -> some View {
        let paras = buildScrollParagraphs(detail), ttsRange = currentTTSHighlightRange
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: theme.paragraphSpacing) {
                    ForEach(paras) { item in
                        let speaking = ttsRange.map { NSIntersectionRange(item.range, $0).length > 0 } ?? false
                        Text(item.isHeading ? item.text : (theme.firstLineIndent ? "　　\(item.text)" : item.text))
                            .font(.system(size: item.isHeading ? theme.fontSize + 2 : theme.fontSize, weight: item.isHeading ? .bold : .regular))
                            .foregroundColor(p.textPrimary).lineSpacing(theme.lineSpacing)
                            .padding(.horizontal, speaking ? 6 : 0).padding(.vertical, speaking ? 4 : 0)
                            .background(speaking ? p.accent.opacity(0.22) : .clear).clipShape(RoundedRectangle(cornerRadius: 6))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).id(item.id)
                            .onTapGesture {
                                if tts.isActive && tts.currentChapterId == detail.id { tts.jumpToOffset(item.range.location) } else { onToggleOverlay() }
                            }
                    }
                    HStack {
                        Button("上一章") { goPreviousChapter(jumpToLastPage: false) }.disabled(currentChapterIndex <= 0)
                        Spacer()
                        Button("下一章") { goNextChapter() }.disabled(currentChapterIndex + 1 >= chapters.count)
                    }.foregroundColor(p.accent).padding(.top, 24)
                }.padding(.horizontal, theme.horizontalPadding).padding(.vertical, 24)
            }
            .onChange(of: tts.currentSegmentRange) { r in
                guard let r, tts.isActive, tts.currentChapterId == detail.id, let hit = paras.first(where: { NSIntersectionRange($0.range, r).length > 0 }) else { return }
                withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo(hit.id, anchor: .center) }
            }
        }
    }

    private func emptyReaderState(p: AntigravityPalette) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "book.closed").font(.largeTitle).foregroundColor(p.textSecondary)
            Text("当前小说暂无 TXT 章节").font(.headline).foregroundColor(p.textPrimary)
            Text("轻点屏幕中间呼出控制栏，可切换或导入 TXT/EPUB 小说，或返回 AGY 对话写第一章。")
                .font(.subheadline).foregroundColor(p.textSecondary).multilineTextAlignment(.center).padding(.horizontal, 32)
            HStack(spacing: 12) {
                Button("书架与导入") { onOpenBookshelf() }.buttonStyle(.bordered)
                Button("去写第一章") { onSwitchToChat() }.buttonStyle(.borderedProminent).tint(p.accent)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle()).onTapGesture { onToggleOverlay() }
    }

    // MARK: - 章节加载、后台批量预取与异步分页

    private func isCacheFresh(_ cached: ChapterDetail, for summary: ChapterSummary) -> Bool {
        abs(cached.updatedAt - summary.updatedAt) < 0.01 && cached.title == summary.title
    }

    private func scheduleLoadChapter(at index: Int, keepPage: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil, targetCharOffset: Int? = nil) {
        chapterLoadTask?.cancel()
        chapterLoadTask = Task { await loadChapter(at: index, keepPage: keepPage, jumpToEnd: jumpToEnd, restoredPage: restoredPage, targetCharOffset: targetCharOffset) }
    }

    private func resolveTarget(_ list: [ChapterSummary], pid: String, preserve: Bool) -> (Int, Int?, Int?) {
        if let hint = targetChapterHint {
            targetChapterHint = nil
            if let m = list.firstIndex(where: { $0.id == hint || hint.contains($0.id) || hint.contains($0.title) }) { return (m, nil, nil) }
        } else if !preserve, let saved = connection.loadReadingProgress(projectId: pid), let m = list.firstIndex(where: { $0.id == saved.chapterId }) {
            return (m, saved.page, saved.charOffset)
        }
        return (preserve ? min(currentChapterIndex, list.count - 1) : 0, nil, nil)
    }

    private func loadCurrentProjectChapters(preserveCurrent: Bool = false) async {
        guard let pid = connection.selectedProjectId else {
            chapters = []; chapterDetail = nil; slices = []; prevChapterPreload = nil; nextChapterPreload = nil; bookmarks = []; syncBridge(); return
        }
        bookmarks = connection.loadBookmarks(projectId: pid)
        Task { _ = try? await connection.fetchAudiobookStatus(projectId: pid) }

        if let cached = connection.loadCachedChapters(projectId: pid), !cached.isEmpty {
            let (idx, sp, so) = resolveTarget(cached, pid: pid, preserve: preserveCurrent)
            if let det = connection.loadCachedChapterDetail(projectId: pid, chapterId: cached[idx].id), pid == connection.selectedProjectId {
                chapters = cached; connection.chapters = cached; currentChapterIndex = idx; chapterDetail = det
                repaginate(keepProgress: preserveCurrent, restoredPage: sp, targetCharOffset: so)
                await syncChaptersSilently(); schedulePreloadAdjacentChapters(); return
            }
        }
        isLoading = true; defer { isLoading = false }
        do {
            let list = try await connection.fetchChapters(projectId: pid)
            guard pid == connection.selectedProjectId else { return }
            chapters = list; connection.chapters = list
            if list.isEmpty { chapterDetail = nil; slices = []; prevChapterPreload = nil; nextChapterPreload = nil; syncBridge(); return }
            let (idx, sp, so) = resolveTarget(list, pid: pid, preserve: preserveCurrent)
            await loadChapter(at: idx, keepPage: preserveCurrent, restoredPage: sp, targetCharOffset: so)
        } catch {
            if pid == connection.selectedProjectId && chapterDetail == nil { chapters = []; syncBridge() }
        }
    }

    private func syncChaptersSilently(forceRefresh: Bool = false) async {
        guard let pid = connection.selectedProjectId, !isLoading, !isRefreshingCache else { return }
        if chapterDetail == nil { if chapters.isEmpty { await loadCurrentProjectChapters() }; return }
        do {
            let list = try await connection.fetchChapters(projectId: pid, forceRefresh: forceRefresh)
            guard pid == connection.selectedProjectId, !list.isEmpty else { return }
            let changed = list != chapters
            if changed { chapters = list; connection.chapters = list }
            if let cur = chapterDetail, let idx = list.firstIndex(where: { $0.id == cur.id }) {
                currentChapterIndex = idx
                if !isCacheFresh(cur, for: list[idx]) {
                    let detail = try await connection.fetchChapterDetail(projectId: pid, chapterId: cur.id)
                    guard pid == connection.selectedProjectId else { return }
                    let diff = detail.content != cur.content || detail.title != cur.title
                    chapterDetail = detail
                    if diff { repaginate(keepProgress: true) }
                } else if changed { syncBridge() }
                if changed { prevChapterPreload = nil; nextChapterPreload = nil; schedulePreloadAdjacentChapters() }
            } else { await loadChapter(at: min(currentChapterIndex, list.count - 1), keepPage: true) }
        } catch {}
    }

    private func forceRefreshReaderCachePreservingPosition() async {
        guard let pid = connection.selectedProjectId, !isRefreshingCache else { return }
        isRefreshingCache = true
        defer { isRefreshingCache = false }

        let savedProgress = connection.loadReadingProgress(projectId: pid)
        let savedChapterId = chapterDetail?.id
            ?? (chapters.indices.contains(currentChapterIndex) ? chapters[currentChapterIndex].id : nil)
            ?? savedProgress?.chapterId
        let savedIndex = currentChapterIndex
        let savedPage = chapterDetail != nil ? currentPage : (savedProgress?.page ?? 0)
        let savedCharOffset: Int? = slices.indices.contains(currentPage)
            ? slices[currentPage].range.location
            : savedProgress?.charOffset

        preloadTask?.cancel()
        chapterLoadTask?.cancel()
        chapterUpdateDebounceTask?.cancel()
        crossPageSelectionRange = nil

        do {
            let list = try await connection.fetchChapters(projectId: pid, forceRefresh: true)
            guard pid == connection.selectedProjectId else { return }

            let allIds = Array(Set(chapters.map(\.id) + list.map(\.id)))
            connection.clearReaderDetailCache(projectId: pid, chapterIds: allIds)
            prevChapterPreload = nil
            nextChapterPreload = nil
            chapters = list
            connection.chapters = list

            guard !list.isEmpty else {
                chapterDetail = nil
                slices = []
                syncBridge()
                showToast("当前暂无章节")
                return
            }

            let targetIndex = savedChapterId.flatMap { id in list.firstIndex(where: { $0.id == id }) }
                ?? max(0, min(savedIndex, list.count - 1))
            let targetSummary = list[targetIndex]
            currentChapterIndex = targetIndex

            let freshDetail = try await connection.fetchChapterDetail(projectId: pid, chapterId: targetSummary.id)
            guard pid == connection.selectedProjectId else { return }

            let maxCharLoc = max(0, (freshDetail.content as NSString).length - 1)
            let clampedOffset = savedCharOffset.map { min(max(0, $0), maxCharLoc) }

            chapterDetail = freshDetail
            repaginate(
                keepProgress: true,
                restoredPage: savedPage,
                targetCharOffset: clampedOffset,
                immediateProgressSync: false
            )
            schedulePreloadAdjacentChapters()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showToast("已刷新阅读缓存")
        } catch {
            showToast("刷新失败：\(error.localizedDescription)")
        }
    }

    private func loadChapter(at index: Int, keepPage: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil, targetCharOffset: Int? = nil) async {
        guard let pid = connection.selectedProjectId, chapters.indices.contains(index) else { return }
        let switching = chapterDetail?.id != chapters[index].id
        currentChapterIndex = index
        let summary = chapters[index]
        if switching { preloadTask?.cancel(); prevChapterPreload = nil; nextChapterPreload = nil }

        let detail: ChapterDetail
        if let c = connection.loadCachedChapterDetail(projectId: pid, chapterId: summary.id), isCacheFresh(c, for: summary) {
            detail = c
        } else {
            guard let fetched = try? await connection.fetchChapterDetail(projectId: pid, chapterId: summary.id) else { return }
            detail = fetched
        }
        guard !Task.isCancelled, pid == connection.selectedProjectId else { return }
        if keepPage, targetCharOffset == nil, !jumpToEnd, restoredPage == nil,
           let cur = chapterDetail, cur.id == detail.id, cur.content == detail.content, cur.title == detail.title, !slices.isEmpty {
            syncBridge(immediateProgressSync: switching); schedulePreloadAdjacentChapters(); return
        }
        chapterDetail = detail
        repaginate(keepProgress: keepPage, jumpToEnd: jumpToEnd, restoredPage: restoredPage, targetCharOffset: targetCharOffset, immediateProgressSync: switching)
        schedulePreloadAdjacentChapters()
    }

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
            text: detail.content, chapterTitle: detail.title, containerSize: containerSize, fontSize: theme.fontSize,
            lineSpacing: theme.lineSpacing, paragraphSpacing: theme.paragraphSpacing, firstLineIndent: theme.firstLineIndent, textColor: theme.palette.uiTextPrimary
        )
    }

    private func preloadOne(_ summary: ChapterSummary?, current: PreloadedChapter?, pid: String, idx: Int) async -> PreloadedChapter? {
        guard let s = summary else { return nil }
        if let cur = current, cur.detail.id == s.id, isCacheFresh(cur.detail, for: s) { return cur }
        let detail: ChapterDetail?
        if let c = connection.loadCachedChapterDetail(projectId: pid, chapterId: s.id), isCacheFresh(c, for: s) { detail = c }
        else { detail = try? await connection.fetchChapterDetail(projectId: pid, chapterId: s.id) }
        guard let detail, !Task.isCancelled, pid == connection.selectedProjectId, currentChapterIndex == idx else { return nil }
        let computed = await PaginationEngine.paginateAsync(
            text: detail.content, chapterTitle: detail.title, containerSize: containerSize, fontSize: theme.fontSize,
            lineSpacing: theme.lineSpacing, paragraphSpacing: theme.paragraphSpacing, firstLineIndent: theme.firstLineIndent, textColor: theme.palette.uiTextPrimary
        )
        guard !Task.isCancelled, pid == connection.selectedProjectId, currentChapterIndex == idx else { return nil }
        return PreloadedChapter(detail: detail, slices: computed)
    }

    private func preloadAdjacentChapters() async {
        guard let pid = connection.selectedProjectId, containerSize.width > 50, containerSize.height > 100 else { return }
        let idx = currentChapterIndex
        let missing = [idx - 1, idx + 1, idx + 2, idx + 3].filter { chapters.indices.contains($0) }.compactMap { i -> String? in
            let s = chapters[i]
            if let c = connection.loadCachedChapterDetail(projectId: pid, chapterId: s.id), isCacheFresh(c, for: s) { return nil }
            return s.id
        }
        if !missing.isEmpty {
            _ = await connection.fetchChaptersBatch(projectId: pid, chapterIds: missing)
            guard !Task.isCancelled, pid == connection.selectedProjectId, currentChapterIndex == idx else { return }
        }
        prevChapterPreload = await preloadOne(idx > 0 ? chapters[idx - 1] : nil, current: prevChapterPreload, pid: pid, idx: idx)
        nextChapterPreload = await preloadOne(idx + 1 < chapters.count ? chapters[idx + 1] : nil, current: nextChapterPreload, pid: pid, idx: idx)
    }

    private func jumpToSavedLocation(_ loc: SavedReadingPosition) async {
        if chapters.isEmpty { await loadCurrentProjectChapters() }
        guard let idx = chapters.firstIndex(where: { $0.id == loc.chapterId }) else { return }
        if chapterDetail?.id == loc.chapterId {
            if let pIdx = slices.firstIndex(where: { NSLocationInRange(loc.charOffset, $0.range) }) { currentPage = pIdx; syncBridge() }
        } else { await loadChapter(at: idx, keepPage: false, targetCharOffset: loc.charOffset) }
    }

    private func jumpToChapter(hint: String) async {
        if chapters.isEmpty { await loadCurrentProjectChapters() }
        if let idx = chapters.firstIndex(where: { $0.id == hint || hint.contains($0.id) || hint.contains($0.title) }) {
            scheduleLoadChapter(at: idx, keepPage: false)
        }
    }

    private func goPreviousChapter(jumpToLastPage: Bool) {
        guard currentChapterIndex > 0 else { return }
        hasUserNavigatedCurrentBook = true
        let targetIdx = currentChapterIndex - 1
        if chapters.indices.contains(targetIdx), let pre = prevChapterPreload, pre.detail.id == chapters[targetIdx].id, !pre.slices.isEmpty {
            let old = chapterDetail.map { PreloadedChapter(detail: $0, slices: slices) }
            currentChapterIndex = targetIdx; chapterDetail = pre.detail; slices = pre.slices
            currentPage = jumpToLastPage ? max(0, pre.slices.count - 1) : 0
            nextChapterPreload = old; prevChapterPreload = nil
            syncBridge(immediateProgressSync: true); schedulePreloadAdjacentChapters(); return
        }
        prevChapterPreload = nil; scheduleLoadChapter(at: targetIdx, keepPage: false, jumpToEnd: jumpToLastPage)
    }

    private func goNextChapter() {
        guard currentChapterIndex + 1 < chapters.count else { return }
        hasUserNavigatedCurrentBook = true
        let targetIdx = currentChapterIndex + 1
        if let pre = nextChapterPreload, pre.detail.id == chapters[targetIdx].id, !pre.slices.isEmpty {
            let old = chapterDetail.map { PreloadedChapter(detail: $0, slices: slices) }
            currentChapterIndex = targetIdx; chapterDetail = pre.detail; slices = pre.slices; currentPage = 0
            prevChapterPreload = old; nextChapterPreload = nil
            syncBridge(immediateProgressSync: true); schedulePreloadAdjacentChapters(); return
        }
        nextChapterPreload = nil; scheduleLoadChapter(at: targetIdx, keepPage: false)
    }

    private func repaginate(keepProgress: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil, targetCharOffset: Int? = nil, reformatPreloads: Bool = false, immediateProgressSync: Bool = false) {
        guard let detail = chapterDetail else { syncBridge(); return }
        let prevOff = (keepProgress && slices.indices.contains(currentPage)) ? slices[currentPage].range.location : nil
        let computed = paginateChapter(detail)
        slices = computed
        if let off = targetCharOffset, let idx = computed.firstIndex(where: { NSLocationInRange(off, $0.range) }) { currentPage = idx }
        else if jumpToEnd { currentPage = max(0, computed.count - 1) }
        else if let rp = restoredPage { currentPage = max(0, min(rp, max(0, computed.count - 1))) }
        else if let po = prevOff, let idx = computed.firstIndex(where: { NSLocationInRange(po, $0.range) }) { currentPage = idx }
        else if keepProgress { currentPage = max(0, min(currentPage, max(0, computed.count - 1))) }
        else { currentPage = 0 }

        if reformatPreloads {
            if let prev = prevChapterPreload { prevChapterPreload = PreloadedChapter(detail: prev.detail, slices: paginateChapter(prev.detail)) }
            if let next = nextChapterPreload { nextChapterPreload = PreloadedChapter(detail: next.detail, slices: paginateChapter(next.detail)) }
        }
        syncBridge(immediateProgressSync: immediateProgressSync)
    }

    private func syncBridge(immediateProgressSync: Bool = false) {
        let off = slices.indices.contains(currentPage) ? slices[currentPage].range.location : 0
        if let pid = connection.selectedProjectId, let cid = chapterDetail?.id, !slices.isEmpty {
            connection.saveReadingProgress(projectId: pid, chapterId: cid, page: currentPage, charOffset: off, immediate: immediateProgressSync)
        }
        readerBridge = ReaderControlBridge(
            currentChapterIndex: currentChapterIndex, totalChapters: chapters.count,
            currentChapterId: chapterDetail?.id, currentChapterTitle: chapterDetail?.title ?? "",
            currentPage: currentPage, totalPages: max(1, slices.count), currentCharOffset: off
        )
    }
}

private struct IdentifiablePayload: Identifiable { let id = UUID(); let payload: TextSelectionPayload }
