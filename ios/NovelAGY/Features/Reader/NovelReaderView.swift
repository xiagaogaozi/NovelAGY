import Combine
import SwiftUI

struct ReaderControlBridge {
    var currentChapterIndex: Int = 0
    var totalChapters: Int = 0
    var currentChapterId: String?
    var currentChapterTitle: String = ""
    var currentPage: Int = 0
    var totalPages: Int = 1
}

struct NovelReaderView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var targetChapterHint: String?
    @Binding var readerBridge: ReaderControlBridge
    @Binding var requestedPage: Int?
    @Binding var requestedChapterIndex: Int?

    let onSendRewriteToAGY: (RewriteDraft) -> Void
    let onSwitchToChat: () -> Void
    let onToggleOverlay: () -> Void
    let onOpenBookshelf: () -> Void

    @State private var chapters: [ChapterSummary] = []
    @State private var currentChapterIndex: Int = 0
    @State private var chapterDetail: ChapterDetail?
    @State private var slices: [PageSlice] = []
    @State private var currentPage: Int = 0
    @State private var containerSize: CGSize = .zero
    @State private var isLoading = false

    @State private var manualEditPayload: TextSelectionPayload?
    @State private var agyRewritePayload: TextSelectionPayload?

    var body: some View {
        let p = theme.palette
        ZStack {
            p.bgCanvas.ignoresSafeArea()

            GeometryReader { geo in
                // GeometryReader 自身已处于 SafeArea 内，不可重复扣除 safeAreaInsets（否则底部多空出一大片）
                // 仅扣除页眉(4+18+6) + 页脚(6+18+4) = 56pt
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
                                slices: slices,
                                fullChapterText: detail.content,
                                chapterTitle: detail.title,
                                currentPage: $currentPage,
                                transitionMode: theme.pageTransition,
                                horizontalPadding: theme.horizontalPadding,
                                palette: p,
                                styleSignature: theme.typographySignature,
                                hasPreviousChapter: currentChapterIndex > 0,
                                hasNextChapter: currentChapterIndex + 1 < chapters.count,
                                onNeedPreviousChapter: { goPreviousChapter(jumpToLastPage: true) },
                                onNeedNextChapter: { goNextChapter() },
                                onToggleOverlay: onToggleOverlay,
                                onManualEdit: { payload in manualEditPayload = payload },
                                onSendToAGY: { payload in agyRewritePayload = payload }
                            )
                            .id(theme.pageTransition.rawValue)
                            .ignoresSafeArea()
                        }
                    }
                }
                .onAppear {
                    containerSize = size
                    Task { await loadCurrentProjectChapters() }
                }
                .onChange(of: geo.size) { _ in
                    containerSize = size
                    repaginate(keepProgress: true)
                }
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
        .onReceive(connection.chapterUpdatedSubject) { pid, cid in
            guard pid == connection.selectedProjectId else { return }
            if let current = chapterDetail, current.id == cid {
                Task { await loadChapter(at: currentChapterIndex, keepPage: true) }
            } else {
                Task { await loadCurrentProjectChapters(preserveCurrent: true) }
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
        .sheet(item: Binding(
            get: { agyRewritePayload.map { IdentifiablePayload(payload: $0) } },
            set: { if $0 == nil { agyRewritePayload = nil } }
        )) { wrapper in
            if let pid = connection.selectedProjectId, let detail = chapterDetail {
                AGYRewriteSheet(chapterTitle: detail.title, selectedText: wrapper.payload.selectedText) { instruction in
                    let ex = ExcerptContext(
                        chapterId: detail.id,
                        chapterTitle: detail.title,
                        selectedText: wrapper.payload.selectedText,
                        contextBefore: wrapper.payload.contextBefore,
                        contextAfter: wrapper.payload.contextAfter,
                        instruction: instruction
                    )
                    onSendRewriteToAGY(RewriteDraft(projectId: pid, excerpt: ex))
                }
            }
        }
    }

    @ViewBuilder
    private func scrollReaderView(detail: ChapterDetail, p: AntigravityPalette) -> some View {
        let paragraphs = detail.content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        ScrollView {
            VStack(alignment: .leading, spacing: theme.paragraphSpacing) {
                Text(detail.title)
                    .font(.title2.bold())
                    .foregroundColor(p.textPrimary)
                    .padding(.bottom, 6)
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, para in
                    let trimmed = para.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty {
                        Text(theme.firstLineIndent ? "　　\(trimmed)" : trimmed)
                            .font(.system(size: theme.fontSize))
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

    private func loadCurrentProjectChapters(preserveCurrent: Bool = false) async {
        guard let pid = connection.selectedProjectId else {
            chapters = []
            chapterDetail = nil
            syncBridge()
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
                syncBridge()
                return
            }
            var targetIdx = preserveCurrent ? min(currentChapterIndex, list.count - 1) : 0
            var initialSavedPage: Int? = nil
            if let hint = targetChapterHint {
                targetChapterHint = nil
                if let matched = list.firstIndex(where: { $0.id == hint || hint.contains($0.id) || hint.contains($0.title) }) {
                    targetIdx = matched
                }
            } else if !preserveCurrent,
                      let savedChId = UserDefaults.standard.string(forKey: progressChapterKey(pid)),
                      let matched = list.firstIndex(where: { $0.id == savedChId }) {
                targetIdx = matched
                initialSavedPage = UserDefaults.standard.integer(forKey: progressPageKey(pid))
            }
            await loadChapter(at: targetIdx, keepPage: preserveCurrent, restoredPage: initialSavedPage)
        } catch {
            chapters = []
            syncBridge()
        }
    }

    private func loadChapter(at index: Int, keepPage: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil) async {
        guard let pid = connection.selectedProjectId, index >= 0, index < chapters.count else { return }
        currentChapterIndex = index
        do {
            let detail = try await connection.fetchChapterDetail(projectId: pid, chapterId: chapters[index].id)
            chapterDetail = detail
            repaginate(keepProgress: keepPage, jumpToEnd: jumpToEnd, restoredPage: restoredPage)
        } catch {}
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
        Task { await loadChapter(at: currentChapterIndex - 1, keepPage: false, jumpToEnd: jumpToLastPage) }
    }

    private func goNextChapter() {
        guard currentChapterIndex + 1 < chapters.count else { return }
        Task { await loadChapter(at: currentChapterIndex + 1, keepPage: false) }
    }

    private func repaginate(keepProgress: Bool, jumpToEnd: Bool = false, restoredPage: Int? = nil) {
        guard let detail = chapterDetail else {
            syncBridge()
            return
        }
        let prevOffset: Int? = (keepProgress && currentPage < slices.count) ? slices[currentPage].range.location : nil
        let computed = PaginationEngine.paginate(
            text: detail.content,
            containerSize: containerSize,
            fontSize: theme.fontSize,
            lineSpacing: theme.lineSpacing,
            paragraphSpacing: theme.paragraphSpacing,
            firstLineIndent: theme.firstLineIndent,
            textColor: theme.palette.uiTextPrimary
        )
        slices = computed
        if jumpToEnd {
            currentPage = max(0, computed.count - 1)
        } else if let restoredPage {
            currentPage = max(0, min(restoredPage, max(0, computed.count - 1)))
        } else if let prevOffset, let idx = computed.firstIndex(where: { NSLocationInRange(prevOffset, $0.range) }) {
            currentPage = idx
        } else {
            currentPage = max(0, min(currentPage, max(0, computed.count - 1)))
        }
        syncBridge()
    }

    private func progressChapterKey(_ pid: String) -> String { "novelagy.reader.chapter.\(pid)" }
    private func progressPageKey(_ pid: String) -> String { "novelagy.reader.page.\(pid)" }

    private func syncBridge() {
        if let pid = connection.selectedProjectId, let cid = chapterDetail?.id {
            UserDefaults.standard.set(cid, forKey: progressChapterKey(pid))
            UserDefaults.standard.set(currentPage, forKey: progressPageKey(pid))
        }
        readerBridge = ReaderControlBridge(
            currentChapterIndex: currentChapterIndex,
            totalChapters: chapters.count,
            currentChapterId: chapterDetail?.id,
            currentChapterTitle: chapterDetail?.title ?? "",
            currentPage: currentPage,
            totalPages: max(1, slices.count)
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
            .background(p.bgCanvas)
            .navigationTitle("小说书架")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
