import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ManualEditSheet: View {
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    let chapterTitle: String
    let originalText: String
    let onSave: (String) async throws -> Void

    @State private var editedText: String
    @State private var isSaving = false
    @State private var errorMsg: String?

    init(chapterTitle: String, originalText: String, onSave: @escaping (String) async throws -> Void) {
        self.chapterTitle = chapterTitle
        self.originalText = originalText
        self.onSave = onSave
        self._editedText = State(initialValue: originalText)
    }

    var body: some View {
        let p = theme.palette
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("正在编辑《\(chapterTitle)》选中段落，保存后将直接写回电脑本地 TXT。")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)

                TextEditor(text: $editedText)
                    .font(.body)
                    .foregroundColor(p.textPrimary)
                    .scrollContentBackground(.hidden)
                    .scrollDismissesKeyboard(.interactively)
                    .padding(10)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.borderSubtle, lineWidth: 1))

                if let errorMsg {
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundColor(p.danger)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("手动修改正文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中..." : "保存回写") {
                        isSaving = true
                        errorMsg = nil
                        Task {
                            do {
                                try await onSave(editedText)
                                dismiss()
                            } catch {
                                errorMsg = error.localizedDescription
                                isSaving = false
                            }
                        }
                    }
                    .disabled(isSaving || editedText == originalText)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }
}

struct ReaderSettingsSheet: View {
    @EnvironmentObject var theme: ThemeManager

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("阅读排版设置")
                    .font(.headline)
                    .foregroundColor(p.textPrimary)
                Spacer()
                // 自定义黑白切换胶囊（规避系统 Picker(.segmented) 在动态切色时白字灰底失真）
                HStack(spacing: 4) {
                    ForEach(AppColorSchemeMode.allCases) { m in
                        let selected = theme.mode == m
                        Button {
                            theme.mode = m
                        } label: {
                            Text(m.displayName)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .foregroundColor(selected ? (theme.mode == .dark ? .black : .white) : p.textSecondary)
                                .frame(width: 56, height: 28)
                                .background(selected ? p.textPrimary : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            HStack {
                Text("字号 \(Int(theme.fontSize))")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 72, alignment: .leading)
                Slider(value: $theme.fontSize, in: 14...28, step: 1)
                    .tint(p.accent)
            }

            HStack {
                Text("行距 \(Int(theme.lineSpacing))")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 72, alignment: .leading)
                Slider(value: $theme.lineSpacing, in: 2...24, step: 1)
                    .tint(p.accent)
            }

            HStack {
                Text("段距 \(Int(theme.paragraphSpacing))")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 72, alignment: .leading)
                Slider(value: $theme.paragraphSpacing, in: 0...36, step: 1)
                    .tint(p.accent)
            }

            HStack {
                Text("边距 \(Int(theme.horizontalPadding))")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 72, alignment: .leading)
                Slider(value: $theme.horizontalPadding, in: 12...36, step: 2)
                    .tint(p.accent)
            }

            Toggle(isOn: $theme.firstLineIndent) {
                Text("首行缩进（两字符）")
                    .font(.subheadline)
                    .foregroundColor(p.textPrimary)
            }
            .tint(p.accent)

            VStack(alignment: .leading, spacing: 8) {
                Text("翻页方式")
                    .font(.subheadline)
                    .foregroundColor(p.textSecondary)
                HStack(spacing: 4) {
                    ForEach(PageTransitionMode.allCases) { mode in
                        let selected = theme.pageTransition == mode
                        Button {
                            theme.pageTransition = mode
                        } label: {
                            Text(mode.displayName)
                                .font(.caption.weight(selected ? .semibold : .regular))
                                .foregroundColor(selected ? (theme.mode == .dark ? .black : .white) : p.textSecondary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 32)
                                .background(selected ? p.textPrimary : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(p.bgSurface.ignoresSafeArea())
        .preferredColorScheme(theme.preferredColorScheme)
        .presentationDetents([.height(440)])
        .modifier(SheetBackgroundCompat(color: p.bgSurface))
    }
}

private struct SheetBackgroundCompat: ViewModifier {
    let color: Color

    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) {
            content.presentationBackground(color)
        } else {
            content.background(color.ignoresSafeArea())
        }
    }
}

struct ChapterSidebarDrawer: View {
    @EnvironmentObject var theme: ThemeManager

    @Binding var isOpen: Bool
    let projectName: String
    let chapters: [ChapterSummary]
    let currentChapterId: String?
    let readyAudiobookIds: Set<String>
    let bookmarks: [BookmarkItem]
    let onSelectChapter: (ChapterSummary) -> Void
    let onSelectBookmark: (BookmarkItem) -> Void
    let onDeleteBookmark: (BookmarkItem) -> Void

    enum SidebarTab: String, CaseIterable {
        case chapters = "章节"
        case bookmarks = "书签"
    }

    @State private var selectedTab: SidebarTab = .chapters
    @State private var chapterQuery: String = ""

    private var filteredChapters: [ChapterSummary] {
        let q = chapterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return chapters }
        return chapters.filter { $0.title.lowercased().contains(q) }
    }

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(projectName)
                        .font(.headline)
                        .foregroundColor(p.textPrimary)
                        .lineLimit(1)
                    Text("共 \(chapters.count) 章 · \(bookmarks.count) 个书签")
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                }

                // 章节 / 书签切换滑块（无右上角关闭按钮，点空白遮罩关闭）
                HStack(spacing: 4) {
                    ForEach(SidebarTab.allCases, id: \.self) { tab in
                        let active = selectedTab == tab
                        Button {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                selectedTab = tab
                            }
                        } label: {
                            Text(tab.rawValue)
                                .font(.caption.weight(active ? .semibold : .regular))
                                .foregroundColor(active ? (theme.mode == .dark ? .black : .white) : p.textSecondary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 30)
                                .background(active ? p.textPrimary : Color.clear)
                                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .padding(16)
            .background(p.bgSurface)

            Divider().background(p.borderSubtle)

            if selectedTab == .chapters {
                if chapters.isEmpty {
                    emptyLabel("暂无 TXT 章节", p: p)
                } else {
                    VStack(spacing: 0) {
                        if chapters.count > 20 {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .font(.caption)
                                    .foregroundColor(p.textSecondary)
                                TextField("快速定位章节名或章号...", text: $chapterQuery)
                                    .font(.caption)
                                    .foregroundColor(p.textPrimary)
                                if !chapterQuery.isEmpty {
                                    Button { chapterQuery = "" } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundColor(p.textSecondary)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(p.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }

                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(filteredChapters) { ch in
                                        let isCurrent = ch.id == currentChapterId
                                        Button {
                                            onSelectChapter(ch)
                                            withAnimation(.easeOut(duration: 0.18)) { isOpen = false }
                                        } label: {
                                            HStack(spacing: 8) {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(ch.title)
                                                        .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                                        .foregroundColor(isCurrent ? p.accent : p.textPrimary)
                                                        .lineLimit(2)
                                                        .multilineTextAlignment(.leading)
                                                    Text("\(ch.charCount) 字")
                                                        .font(.caption2)
                                                        .foregroundColor(p.textSecondary)
                                                }
                                                Spacer()
                                                if readyAudiobookIds.contains(ch.id) {
                                                    Image(systemName: "headphones")
                                                        .font(.caption2)
                                                        .foregroundColor(p.accent.opacity(0.85))
                                                }
                                                if isCurrent {
                                                    Image(systemName: "checkmark")
                                                        .font(.caption.weight(.bold))
                                                        .foregroundColor(p.accent)
                                                }
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 10)
                                            .background(isCurrent ? p.bgElevated : p.bgCanvas)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .id(ch.id)

                                        Divider()
                                            .background(p.borderSubtle.opacity(0.6))
                                            .padding(.leading, 14)
                                    }
                                }
                            }
                            .background(p.bgCanvas)
                            .onAppear {
                                if chapterQuery.isEmpty, let curId = currentChapterId {
                                    DispatchQueue.main.async {
                                        proxy.scrollTo(curId, anchor: .center)
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                if bookmarks.isEmpty {
                    emptyLabel("暂无书签\n在阅读页向下滑动即可添加书签", p: p)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(bookmarks) { bm in
                                HStack(alignment: .top, spacing: 6) {
                                    Button {
                                        onSelectBookmark(bm)
                                        withAnimation(.easeOut(duration: 0.2)) { isOpen = false }
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 5) {
                                                Image(systemName: "bookmark.fill")
                                                    .font(.caption2)
                                                    .foregroundColor(Color(hex: 0xE57373))
                                                Text(bm.chapterTitle)
                                                    .font(.caption.weight(.semibold))
                                                    .foregroundColor(p.accent)
                                                    .lineLimit(1)
                                            }
                                            Text(bm.excerpt)
                                                .font(.caption)
                                                .foregroundColor(p.textPrimary)
                                                .lineLimit(2)
                                                .multilineTextAlignment(.leading)
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        onDeleteBookmark(bm)
                                    } label: {
                                        Image(systemName: "trash")
                                            .font(.caption)
                                            .foregroundColor(p.textSecondary.opacity(0.8))
                                            .padding(6)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(p.bgElevated)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .contextMenu {
                                    Button(role: .destructive) {
                                        onDeleteBookmark(bm)
                                    } label: {
                                        Label("删除书签", systemImage: "trash")
                                    }
                                }
                                .padding(.horizontal, 8)
                            }
                        }
                        .padding(.vertical, 10)
                    }
                }
            }
        }
        .background(p.bgCanvas)
    }

    @ViewBuilder
    private func emptyLabel(_ text: String, p: AntigravityPalette) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Text(text)
                .font(.subheadline)
                .foregroundColor(p.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

struct FullTextSearchSheet: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    let projectId: String
    let onSelectHit: ([SearchResultItem], Int) -> Void
    let onDidGlobalReplace: () -> Void

    @State private var query = ""
    @State private var replaceText = ""
    @State private var showReplaceBox = false
    @State private var results: [SearchResultItem] = []
    @State private var isSearching = false
    @State private var isReplacing = false
    @State private var showReplaceConfirm = false
    @State private var statusMsg: String?

    var body: some View {
        let p = theme.palette
        NavigationStack {
            VStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(p.textSecondary)
                    TextField("搜索整本书的正文内容...", text: $query)
                        .foregroundColor(p.textPrimary)
                        .submitLabel(.search)
                        .onSubmit { performSearch() }
                    if !query.isEmpty {
                        Button {
                            query = ""
                            results = []
                            statusMsg = nil
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(p.textSecondary)
                        }
                    }
                    Button("搜索") { performSearch() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(p.accent)
                }
                .padding(10)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 12))

                HStack {
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showReplaceBox.toggle()
                        }
                    } label: {
                        Label(showReplaceBox ? "收起全局替换" : "展开全局替换", systemImage: "arrow.2.squarepath")
                            .font(.caption.weight(.medium))
                            .foregroundColor(p.accent)
                    }
                    Spacer()
                    if !results.isEmpty {
                        Text("共命中 \(results.count) 处")
                            .font(.caption)
                            .foregroundColor(p.textSecondary)
                    }
                }

                if showReplaceBox {
                    HStack(spacing: 8) {
                        TextField("全局替换为...", text: $replaceText)
                            .foregroundColor(p.textPrimary)
                            .padding(10)
                            .background(p.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        Button(isReplacing ? "替换中..." : "全部替换") {
                            showReplaceConfirm = true
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(query.trimmingCharacters(in: .whitespaces).isEmpty ? p.textSecondary.opacity(0.4) : p.accent)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || isReplacing)
                    }
                }

                if let statusMsg {
                    Text(statusMsg)
                        .font(.caption)
                        .foregroundColor(p.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if isSearching {
                    Spacer()
                    ProgressView("搜索全书中...")
                        .foregroundColor(p.textSecondary)
                    Spacer()
                } else if results.isEmpty {
                    Spacer()
                    Text(query.isEmpty ? "输入关键词搜索整本小说，点击结果可快速跳转" : "未找到匹配内容")
                        .font(.subheadline)
                        .foregroundColor(p.textSecondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { idx, hit in
                                Button {
                                    onSelectHit(results, idx)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(hit.chapterTitle)
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(p.accent)
                                        Text(hit.snippet)
                                            .font(.subheadline)
                                            .foregroundColor(p.textPrimary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                    }
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(p.bgElevated)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("搜全文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .alert("确认全局替换", isPresented: $showReplaceConfirm) {
                Button("取消", role: .cancel) {}
                Button("确认替换", role: .destructive) {
                    performGlobalReplace()
                }
            } message: {
                Text("将把全书所有章节中的「\(query)」替换为「\(replaceText)」，直接写回本地 TXT 文件。确定继续吗？")
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }

    private func performSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isSearching = true
        statusMsg = nil
        Task {
            defer { isSearching = false }
            do {
                results = try await connection.searchProject(projectId: projectId, query: q)
            } catch {
                statusMsg = "搜索失败：\(error.localizedDescription)"
            }
        }
    }

    private func performGlobalReplace() {
        let q = query
        guard !q.isEmpty else { return }
        isReplacing = true
        statusMsg = nil
        Task {
            defer { isReplacing = false }
            do {
                let res = try await connection.replaceAllInProject(projectId: projectId, findText: q, replaceText: replaceText)
                statusMsg = "全局替换完成：共替换 \(res.replacedCount) 处，涉及 \(res.modifiedChapters.count) 章。"
                onDidGlobalReplace()
                if !replaceText.isEmpty {
                    query = replaceText
                    performSearch()
                } else {
                    results = []
                }
            } catch {
                statusMsg = "全局替换失败：\(error.localizedDescription)"
            }
        }
    }
}

// MARK: - 阅读器专属设置页（语音朗读、独立离线配音与 Colab 控制台、自动翻页）

struct ReaderFunctionSettingsSheet: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @EnvironmentObject var tts: SpeechTTSManager
    @Environment(\.dismiss) private var dismiss

    let onStartReading: () -> Void
    let onOpenEngineConfig: () -> Void
    let onOpenAudiobookConsole: () -> Void

    @State private var colabStatus: ColabStatusResponse?
    @State private var isLoadingColab = false
    @State private var isPowerBusy = false
    @State private var isQuotaBusy = false
    @State private var colabFeedback: String?
    @State private var isColabError = false

    var body: some View {
        let p = theme.palette
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ttsSection(p: p)
                    colabAndAudiobookSection(p: p)
                    autoPageTurnSection(p: p)
                }
                .padding(18)
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("阅读设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task {
                await refreshColabStatus()
            }
            .task(id: colabStatus?.powerState) {
                guard colabStatus?.powerState == "starting" else { return }
                while !Task.isCancelled && colabStatus?.powerState == "starting" {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { break }
                    await refreshColabStatus()
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(theme.preferredColorScheme)
    }

    @ViewBuilder
    private func ttsSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("语音朗读", systemImage: "headphones")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(p.textPrimary)
                Spacer()
                Text(tts.config.mode.displayName)
                    .font(.caption)
                    .foregroundColor(p.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(p.accent.opacity(0.14))
                    .clipShape(Capsule())
            }

            HStack(spacing: 10) {
                Button {
                    if tts.isActive {
                        tts.togglePlayPause()
                    } else {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            onStartReading()
                        }
                    }
                } label: {
                    Label(
                        tts.isActive ? (tts.isPlaying ? "暂停朗读" : "继续朗读") : "开始朗读",
                        systemImage: tts.isActive ? (tts.isPlaying ? "pause.fill" : "play.fill") : "play.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(p.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)

                if tts.isActive {
                    Button {
                        tts.stop()
                    } label: {
                        Label("关闭", systemImage: "stop.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(p.danger)
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .background(p.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }

            if tts.isActive {
                HStack(spacing: 10) {
                    Button { tts.previousSegment() } label: {
                        Label("上一句", systemImage: "backward.end.fill")
                            .font(.caption.weight(.medium))
                            .foregroundColor(p.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(p.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)

                    Button { tts.nextSegment() } label: {
                        Label("下一句", systemImage: "forward.end.fill")
                            .font(.caption.weight(.medium))
                            .foregroundColor(p.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(p.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack {
                Text("语速 \(String(format: "%.2fx", tts.config.speed))")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 78, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { tts.config.speed },
                        set: { tts.updateSpeed($0) }
                    ),
                    in: 0.6...1.8,
                    step: 0.05
                )
                .tint(p.accent)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("定时关闭")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(TTSSleepTimerOption.allCases) { opt in
                            let selected = (tts.sleepTimerOption == opt)
                            Button {
                                tts.setSleepTimer(opt)
                            } label: {
                                Text(opt.rawValue)
                                    .font(.caption.weight(selected ? .semibold : .regular))
                                    .foregroundColor(selected ? .white : p.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(selected ? p.accent : p.bgElevated)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    onOpenEngineConfig()
                }
            } label: {
                HStack {
                    Image(systemName: "waveform.badge.magnifyingglass")
                        .foregroundColor(p.accent)
                    Text("配置朗读引擎（系统 / Fish / 自建 / 离线配音）")
                        .font(.subheadline)
                        .foregroundColor(p.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                }
                .padding(12)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(p.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func colabAndAudiobookSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Colab 云端 GPU", systemImage: "cpu")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(p.textPrimary)
                Spacer()
                colabStatusBadge(p: p)
            }

            if let st = colabStatus {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        colabMetricChip(title: "计算单元余额", value: colabQuotaDisplay(st), highlight: true, p: p)
                        colabMetricChip(
                            title: st.online ? "GPU / 运行时长" : "本次运行时长",
                            value: st.online
                                ? "\(st.gpuName.replacingOccurrences(of: "NVIDIA ", with: "").isEmpty ? "L4" : st.gpuName.replacingOccurrences(of: "NVIDIA ", with: "")) · \(formatColabUptime(st.uptimeSec))"
                                : "未开机",
                            highlight: false,
                            p: p
                        )
                    }
                    if !st.powerMessage.isEmpty {
                        Text(st.powerMessage)
                            .font(.caption2)
                            .foregroundColor(st.powerState == "needs_login" || st.powerState == "error" ? p.danger : p.textSecondary)
                    }
                }
            } else if isLoadingColab {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.75)
                    Text("正在探测 Colab 状态...")
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                }
            }

            HStack(spacing: 8) {
                Button {
                    triggerColabStart()
                } label: {
                    HStack(spacing: 5) {
                        if isPowerBusy || colabStatus?.powerState == "starting" {
                            ProgressView().scaleEffect(0.7).tint(.white)
                        } else {
                            Image(systemName: "power")
                        }
                        Text(colabStatus?.online == true ? "已开机" : "开机")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(colabStatus?.online == true ? Color.green : p.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(isPowerBusy || colabStatus?.online == true)

                Button {
                    triggerColabShutdown()
                } label: {
                    Label("一键关机", systemImage: "power.dotted")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.danger)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(p.danger.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(isPowerBusy)

                Button {
                    triggerRefreshQuota()
                } label: {
                    HStack(spacing: 4) {
                        if isQuotaBusy { ProgressView().scaleEffect(0.65) }
                        else { Image(systemName: "gauge.with.dots.needle.67percent") }
                        Text("查额度")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundColor(p.textPrimary)
                    .padding(.horizontal, 11)
                    .frame(height: 36)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
                .disabled(isQuotaBusy)
            }

            if let colabFeedback {
                Text(colabFeedback)
                    .font(.caption2)
                    .foregroundColor(isColabError ? p.danger : .green)
            }

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    onOpenAudiobookConsole()
                }
            } label: {
                HStack {
                    Image(systemName: "waveform.badge.plus")
                        .foregroundColor(p.accent)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("离线配音、音色工坊与高级控制台")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(p.textPrimary)
                        Text("批量离线配音 · 音色工坊 · 离线配音库与上传")
                            .font(.caption2)
                            .foregroundColor(p.textSecondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                }
                .padding(12)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .background(p.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func colabStatusBadge(p: AntigravityPalette) -> some View {
        let online = colabStatus?.online ?? false
        let state = colabStatus?.powerState ?? "idle"
        let text: String = online ? "在线" : (state == "starting" ? "开机中" : (state == "needs_login" ? "需登录" : "已关机"))
        let color: Color = online ? .green : (state == "starting" ? .orange : (state == "needs_login" ? p.danger : p.textSecondary))
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption.weight(.semibold)).foregroundColor(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }

    @ViewBuilder
    private func colabMetricChip(title: String, value: String, highlight: Bool, p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundColor(p.textSecondary)
            Text(value)
                .font(.caption.weight(.semibold))
                .foregroundColor(highlight ? p.accent : p.textPrimary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(p.bgElevated)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func colabQuotaDisplay(_ st: ColabStatusResponse) -> String {
        if let rem = st.estimatedRemainingCu {
            let tier = st.subscriptionTier.isEmpty ? "" : " (\(st.subscriptionTier))"
            return String(format: "%.1f CU%@", rem, tier)
        }
        if let bal = st.cuBalance {
            return String(format: "%.1f CU", bal)
        }
        return "点「查额度」读取"
    }

    private func formatColabUptime(_ secs: Double) -> String {
        let total = max(0, Int(secs))
        let h = total / 3600
        let m = (total % 3600) / 60
        return h > 0 ? "\(h)时\(m)分" : "\(m)分钟"
    }

    private func refreshColabStatus() async {
        isLoadingColab = true
        defer { isLoadingColab = false }
        if let st = try? await connection.fetchColabStatus() {
            colabStatus = st
        }
    }

    private func triggerColabStart() {
        isPowerBusy = true
        colabFeedback = nil
        Task {
            defer { isPowerBusy = false }
            do {
                colabStatus = try await connection.startColabRemote()
                colabFeedback = "已发送开机指令，约 1~2 分钟上线"
                isColabError = false
            } catch {
                colabFeedback = "开机失败：\(error.localizedDescription)"
                isColabError = true
            }
        }
    }

    private func triggerColabShutdown() {
        isPowerBusy = true
        colabFeedback = nil
        Task {
            defer { isPowerBusy = false }
            do {
                colabStatus = try await connection.shutdownColabRemote()
                colabFeedback = "已发送关机指令释放 Colab GPU"
                isColabError = false
            } catch {
                colabFeedback = "关机失败：\(error.localizedDescription)"
                isColabError = true
            }
        }
    }

    private func triggerRefreshQuota() {
        isQuotaBusy = true
        colabFeedback = nil
        Task {
            defer { isQuotaBusy = false }
            do {
                let res = try await connection.refreshColabQuotaRemote()
                if let st = res.status { colabStatus = st }
                colabFeedback = res.ok ? "已刷新 Colab 真实计算单元额度" : (res.message ?? "刷新额度失败")
                isColabError = !res.ok
            } catch {
                colabFeedback = "查询额度失败：\(error.localizedDescription)"
                isColabError = true
            }
        }
    }

    @ViewBuilder
    private func autoPageTurnSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("自动翻页", systemImage: "book.pages")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(p.textPrimary)

            Toggle(isOn: $theme.autoPageTurnEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("开启自动翻页")
                        .font(.subheadline)
                        .foregroundColor(p.textPrimary)
                    Text("翻页模式下按设定秒数自动翻页并无缝跨章")
                        .font(.caption2)
                        .foregroundColor(p.textSecondary)
                }
            }
            .tint(p.accent)

            HStack {
                Text("间隔 \(Int(theme.autoPageTurnInterval)) 秒")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)
                    .frame(width: 78, alignment: .leading)
                Slider(value: $theme.autoPageTurnInterval, in: 3...30, step: 1)
                    .tint(p.accent)
            }
        }
        .padding(14)
        .background(p.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - 小说书架（支持实时搜索 + 上传本地 TXT / EPUB）

struct BookshelfSheet: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    let onSelect: (NovelProject) -> Void

    @State private var searchText: String = ""
    @State private var isImporterPresented = false
    @State private var isImporting = false
    @State private var importMessage: String?
    @State private var isImportError = false

    private var filteredProjects: [NovelProject] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return connection.projects }
        return connection.projects.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        let p = theme.palette
        NavigationStack {
            VStack(spacing: 0) {
                // 书架顶部搜索框
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(p.textSecondary)
                    TextField("搜索书架中的小说...", text: $searchText)
                        .foregroundColor(p.textPrimary)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(p.textSecondary)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 8)

                if isImporting {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.8)
                        Text("正在上传并解析分章，请稍候...")
                            .font(.caption)
                            .foregroundColor(p.textSecondary)
                    }
                    .padding(.vertical, 6)
                } else if let importMessage {
                    Text(importMessage)
                        .font(.caption)
                        .foregroundColor(isImportError ? p.danger : .green)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if filteredProjects.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: searchText.isEmpty ? "books.vertical" : "magnifyingglass")
                            .font(.title2)
                            .foregroundColor(p.textSecondary)
                        Text(searchText.isEmpty ? "书架为空，点击右上角上传本地 TXT 或 EPUB" : "未找到匹配「\(searchText)」的小说")
                            .font(.subheadline)
                            .foregroundColor(p.textSecondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Spacer()
                    }
                } else {
                    List(filteredProjects) { proj in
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
                }
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("小说书架")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        isImporterPresented = true
                    } label: {
                        Label("上传", systemImage: "doc.badge.plus")
                    }
                    .disabled(isImporting)
                }
            }
            .sheet(isPresented: $isImporterPresented) {
                BookDocumentPicker { pickedURL in
                    handlePickedFile(pickedURL)
                }
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }

    private func handlePickedFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        guard ext == "txt" || ext == "epub" else {
            importMessage = "仅支持导入 .txt 或 .epub 格式小说（当前文件：\(url.lastPathComponent)）"
            isImportError = true
            return
        }
        isImporting = true
        importMessage = nil
        isImportError = false
        Task {
            defer { isImporting = false }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                try? FileManager.default.removeItem(at: url)
                let res = try await connection.importBook(fileName: url.lastPathComponent, data: data)
                importMessage = "已导入《\(res.project.name)》，共 \(res.importedChapters) 章"
                isImportError = false
                onSelect(res.project)
                dismiss()
            } catch {
                importMessage = "导入失败：\(error.localizedDescription)"
                isImportError = true
            }
        }
    }
}

/// 原生 UIKit 文件选择器（使用 .item + asCopy: true），彻底解决 .txt/.epub 在文件 App 中灰显或无法选中的问题
struct BookDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void

        init(onPick: @escaping (URL) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let first = urls.first {
                onPick(first)
            }
        }
    }
}
