import Combine
import SwiftUI

struct NovelReaderView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var targetChapterHint: String?
    let onSendRewriteToAGY: (RewriteDraft) -> Void
    let onSwitchToChat: () -> Void

    @State private var chapters: [ChapterSummary] = []
    @State private var currentChapterIndex: Int = 0
    @State private var chapterDetail: ChapterDetail?
    @State private var slices: [PageSlice] = []
    @State private var currentPage: Int = 0
    @State private var containerSize: CGSize = .zero

    @State private var showOverlay = false
    @State private var showChapterList = false
    @State private var showSettings = false
    @State private var showBookshelf = false
    @State private var isLoading = false

    @State private var manualEditPayload: TextSelectionPayload?
    @State private var agyRewritePayload: TextSelectionPayload?

    var body: some View {
        let p = theme.palette
        ZStack {
            p.bgCanvas.ignoresSafeArea()

            GeometryReader { geo in
                let pageWidth = max(100, geo.size.width - theme.horizontalPadding * 2)
                let pageHeight = max(160, geo.size.height - geo.safeAreaInsets.top - geo.safeAreaInsets.bottom - 56)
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
                                onNeedPreviousChapter: { goPreviousChapter(jumpToLastPage: true) },
                                onNeedNextChapter: { goNextChapter() },
                                onToggleOverlay: { withAnimation(.easeInOut(duration: 0.2)) { showOverlay.toggle() } },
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

            if showOverlay {
                overlayControls(p: p)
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
        .onChange(of: theme.fontSize) { _ in repaginate(keepProgress: true) }
        .onChange(of: theme.lineSpacing) { _ in repaginate(keepProgress: true) }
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
        .sheet(isPresented: $showChapterList) {
            ChapterDrawerSheet(
                projectName: connection.selectedProjectId ?? "小说",
                chapters: chapters,
                currentChapterId: chapterDetail?.id
            ) { ch in
                if let idx = chapters.firstIndex(where: { $0.id == ch.id }) {
                    Task { await loadChapter(at: idx, keepPage: false) }
                }
            }
        }
        .sheet(isPresented: $showSettings) {
            ReaderSettingsSheet()
        }
        .sheet(isPresented: $showBookshelf) {
            BookshelfSheet { proj in
                connection.selectedProjectId = proj.id
                Task { await connection.refreshConversations(projectId: proj.id) }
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
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(detail.title)
                    .font(.title2.bold())
                    .foregroundColor(p.textPrimary)
                Text(detail.content)
                    .font(.system(size: theme.fontSize))
                    .foregroundColor(p.textPrimary)
                    .lineSpacing(theme.lineSpacing)
                    .textSelection(.enabled)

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
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) { showOverlay.toggle() }
        }
    }

    @ViewBuilder
    private func overlayControls(p: AntigravityPalette) -> some View {
        VStack {
            // Readingo 风格悬浮顶栏
            HStack(spacing: 14) {
                Button {
                    showBookshelf = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "books.vertical")
                        Text(connection.selectedProjectId ?? "书架")
                            .lineLimit(1)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(p.textPrimary)
                }

                Spacer()

                Button {
                    theme.toggleMode()
                } label: {
                    Image(systemName: theme.mode == .dark ? "sun.max" : "moon.stars")
                        .foregroundColor(p.textPrimary)
                }

                Button {
                    onSwitchToChat()
                } label: {
                    Label("AGY", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(p.bgElevated)
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(p.bgSurface.opacity(0.96))
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .bottom)

            Spacer()

            // Readingo 风格悬浮底栏
            VStack(spacing: 12) {
                if !chapters.isEmpty {
                    HStack(spacing: 12) {
                        Button("上一章") { goPreviousChapter(jumpToLastPage: false) }
                            .font(.caption)
                            .disabled(currentChapterIndex <= 0)

                        Slider(
                            value: Binding(
                                get: { Double(currentPage) },
                                set: { currentPage = Int($0) }
                            ),
                            in: 0...Double(max(0, slices.count - 1)),
                            step: 1
                        )
                        .tint(p.accent)

                        Button("下一章") { goNextChapter() }
                            .font(.caption)
                            .disabled(currentChapterIndex + 1 >= chapters.count)
                    }
                    .foregroundColor(p.textPrimary)
                }

                HStack {
                    Button {
                        showChapterList = true
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "list.bullet")
                            Text("目录").font(.caption2)
                        }
                    }
                    Spacer()
                    Button {
                        showSettings = true
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "textformat.size")
                            Text("排版").font(.caption2)
                        }
                    }
                    Spacer()
                    Button {
                        showBookshelf = true
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "book")
                            Text("换书").font(.caption2)
                        }
                    }
                    Spacer()
                    Button {
                        onSwitchToChat()
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "bubble.left.and.sparkles")
                            Text("对话").font(.caption2)
                        }
                    }
                }
                .foregroundColor(p.textPrimary)
                .padding(.horizontal, 16)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(p.bgSurface.opacity(0.96))
            .overlay(Rectangle().fill(p.borderSubtle).frame(height: 0.5), alignment: .top)
        }
        .transition(.opacity)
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
            Text("可以切换到 AGY 对话界面让它帮你写第一章，或在电脑《正文/》目录放入 .txt 文件。")
                .font(.subheadline)
                .foregroundColor(p.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            HStack(spacing: 12) {
                Button("切换小说") { showBookshelf = true }
                    .buttonStyle(.bordered)
                Button("去写第一章") { onSwitchToChat() }
                    .buttonStyle(.borderedProminent)
                    .tint(p.accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func loadCurrentProjectChapters(preserveCurrent: Bool = false) async {
        guard let pid = connection.selectedProjectId else {
            chapters = []
            chapterDetail = nil
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let list = try await connection.fetchChapters(projectId: pid)
            self.chapters = list
            if list.isEmpty {
                chapterDetail = nil
                slices = []
                return
            }
            let targetIdx = preserveCurrent ? min(currentChapterIndex, list.count - 1) : 0
            await loadChapter(at: targetIdx, keepPage: preserveCurrent)
        } catch {
            chapters = []
        }
    }

    private func loadChapter(at index: Int, keepPage: Bool, jumpToEnd: Bool = false) async {
        guard let pid = connection.selectedProjectId, index >= 0, index < chapters.count else { return }
        currentChapterIndex = index
        do {
            let detail = try await connection.fetchChapterDetail(projectId: pid, chapterId: chapters[index].id)
            chapterDetail = detail
            repaginate(keepProgress: keepPage, jumpToEnd: jumpToEnd)
        } catch {}
    }

    private func jumpToChapter(hint: String) async {
        if chapters.isEmpty {
            await loadCurrentProjectChapters()
        }
        if let idx = chapters.firstIndex(where: { hint.contains($0.id) || hint.contains($0.title) }) {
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

    private func repaginate(keepProgress: Bool, jumpToEnd: Bool = false) {
        guard let detail = chapterDetail else { return }
        let prevOffset: Int? = (keepProgress && currentPage < slices.count) ? slices[currentPage].range.location : nil
        let computed = PaginationEngine.paginate(
            text: detail.content,
            containerSize: containerSize,
            fontSize: theme.fontSize,
            lineSpacing: theme.lineSpacing,
            textColor: theme.palette.uiTextPrimary
        )
        slices = computed
        if jumpToEnd {
            currentPage = max(0, computed.count - 1)
        } else if let prevOffset, let idx = computed.firstIndex(where: { NSLocationInRange(prevOffset, $0.range) }) {
            currentPage = idx
        } else {
            currentPage = max(0, min(currentPage, max(0, computed.count - 1)))
        }
    }
}

private struct IdentifiablePayload: Identifiable {
    let id = UUID()
    let payload: TextSelectionPayload
}

private struct BookshelfSheet: View {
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
