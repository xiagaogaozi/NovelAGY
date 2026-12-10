import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ManualEditSheet: View {
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    let chapterTitle, originalText: String
    let onSave: (String) async throws -> Void
    @State private var editedText: String
    @State private var isSaving = false
    @State private var errorMsg: String?

    init(chapterTitle: String, originalText: String, onSave: @escaping (String) async throws -> Void) {
        self.chapterTitle = chapterTitle; self.originalText = originalText; self.onSave = onSave
        _editedText = State(initialValue: originalText)
    }

    var body: some View {
        let p = theme.palette
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("正在编辑《\(chapterTitle)》选中段落，保存后将直接写回电脑本地 TXT。").font(.caption).foregroundColor(p.textSecondary)
                TextEditor(text: $editedText)
                    .font(.body).foregroundColor(p.textPrimary).scrollContentBackground(.hidden).scrollDismissesKeyboard(.interactively)
                    .padding(10).background(p.bgElevated).clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(p.borderSubtle, lineWidth: 1))
                if let errorMsg { Text(errorMsg).font(.caption).foregroundColor(p.danger) }
            }
            .padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("手动修改正文").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中..." : "保存回写") {
                        isSaving = true; errorMsg = nil
                        Task {
                            do { try await onSave(editedText); dismiss() }
                            catch { errorMsg = error.localizedDescription; isSaving = false }
                        }
                    }.disabled(isSaving || editedText == originalText)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                }
            }
        }.preferredColorScheme(theme.preferredColorScheme)
    }
}

struct ReaderSettingsSheet: View {
    @EnvironmentObject var theme: ThemeManager

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("阅读排版设置").font(.headline).foregroundColor(p.textPrimary)
                Spacer()
                SegmentedPillBar(items: AppColorSchemeMode.allCases, selection: $theme.mode, title: \.displayName, palette: p).frame(width: 126)
            }
            sliderRow("字号 \(Int(theme.fontSize))", value: $theme.fontSize, in: 14...28, step: 1, p: p)
            sliderRow("行距 \(Int(theme.lineSpacing))", value: $theme.lineSpacing, in: 2...24, step: 1, p: p)
            sliderRow("段距 \(Int(theme.paragraphSpacing))", value: $theme.paragraphSpacing, in: 0...36, step: 1, p: p)
            sliderRow("边距 \(Int(theme.horizontalPadding))", value: $theme.horizontalPadding, in: 12...36, step: 2, p: p)
            Toggle(isOn: $theme.firstLineIndent) { Text("首行缩进（两字符）").font(.subheadline).foregroundColor(p.textPrimary) }.tint(p.accent)
            VStack(alignment: .leading, spacing: 8) {
                Text("翻页方式").font(.subheadline).foregroundColor(p.textSecondary)
                SegmentedPillBar(items: PageTransitionMode.allCases, selection: $theme.pageTransition, title: \.displayName, palette: p)
            }
            Spacer(minLength: 0)
        }
        .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(p.bgSurface.ignoresSafeArea()).preferredColorScheme(theme.preferredColorScheme)
        .presentationDetents([.height(440)]).modifier(SheetBackgroundCompat(color: p.bgSurface))
    }

    private func sliderRow(_ label: String, value: Binding<CGFloat>, in range: ClosedRange<CGFloat>, step: CGFloat, p: AntigravityPalette) -> some View {
        HStack {
            Text(label).font(.subheadline).foregroundColor(p.textSecondary).frame(width: 72, alignment: .leading)
            Slider(value: value, in: range, step: step).tint(p.accent)
        }
    }
}

private struct SheetBackgroundCompat: ViewModifier {
    let color: Color
    func body(content: Content) -> some View {
        if #available(iOS 16.4, *) { content.presentationBackground(color) }
        else { content.background(color.ignoresSafeArea()) }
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

    enum SidebarTab: String, CaseIterable, Identifiable { case chapters = "章节", bookmarks = "书签"; var id: String { rawValue } }
    @State private var selectedTab: SidebarTab = .chapters
    @State private var chapterQuery = ""

    private var filteredChapters: [ChapterSummary] {
        let q = chapterQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return q.isEmpty ? chapters : chapters.filter { $0.title.lowercased().contains(q) }
    }

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(projectName).font(.headline).foregroundColor(p.textPrimary).lineLimit(1)
                    Text("共 \(chapters.count) 章 · \(bookmarks.count) 个书签").font(.caption).foregroundColor(p.textSecondary)
                }
                SegmentedPillBar(items: SidebarTab.allCases, selection: $selectedTab, title: \.rawValue, palette: p)
            }.padding(16).background(p.bgSurface)
            Divider().background(p.borderSubtle)

            if selectedTab == .chapters {
                if chapters.isEmpty { emptyLabel("暂无 TXT 章节", p: p) }
                else {
                    VStack(spacing: 0) {
                        if chapters.count > 20 {
                            SearchFieldBar(text: $chapterQuery, placeholder: "快速定位章节名或章号...", palette: p).padding(.horizontal, 12).padding(.vertical, 8)
                        }
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 0) {
                                    ForEach(filteredChapters) { ch in
                                        let cur = ch.id == currentChapterId
                                        Button {
                                            onSelectChapter(ch); withAnimation(.easeOut(duration: 0.18)) { isOpen = false }
                                        } label: {
                                            HStack(spacing: 8) {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(ch.title).font(.subheadline.weight(cur ? .semibold : .regular)).foregroundColor(cur ? p.accent : p.textPrimary).lineLimit(2).multilineTextAlignment(.leading)
                                                    Text("\(ch.charCount) 字").font(.caption2).foregroundColor(p.textSecondary)
                                                }
                                                Spacer()
                                                if readyAudiobookIds.contains(ch.id) { Image(systemName: "headphones").font(.caption2).foregroundColor(p.accent.opacity(0.85)) }
                                                if cur { Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundColor(p.accent) }
                                            }
                                            .padding(.horizontal, 14).padding(.vertical, 10).background(cur ? p.bgElevated : p.bgCanvas).contentShape(Rectangle())
                                        }.buttonStyle(.plain).id(ch.id)
                                        Divider().background(p.borderSubtle.opacity(0.6)).padding(.leading, 14)
                                    }
                                }
                            }.background(p.bgCanvas)
                            .onAppear { if chapterQuery.isEmpty, let id = currentChapterId { DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) } } }
                        }
                    }
                }
            } else if bookmarks.isEmpty {
                emptyLabel("暂无书签\n在阅读页向下滑动即可添加书签", p: p)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(bookmarks) { bm in
                            HStack(alignment: .top, spacing: 6) {
                                Button { onSelectBookmark(bm); withAnimation(.easeOut(duration: 0.2)) { isOpen = false } } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 5) {
                                            Image(systemName: "bookmark.fill").font(.caption2).foregroundColor(Color(hex: 0xE57373))
                                            Text(bm.chapterTitle).font(.caption.weight(.semibold)).foregroundColor(p.accent).lineLimit(1)
                                        }
                                        Text(bm.excerpt).font(.caption).foregroundColor(p.textPrimary).lineLimit(2).multilineTextAlignment(.leading)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }.buttonStyle(.plain)
                                Button { onDeleteBookmark(bm) } label: {
                                    Image(systemName: "trash").font(.caption).foregroundColor(p.textSecondary.opacity(0.8)).padding(6)
                                }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 10).background(p.bgElevated).clipShape(RoundedRectangle(cornerRadius: 10))
                            .contextMenu { Button(role: .destructive) { onDeleteBookmark(bm) } label: { Label("删除书签", systemImage: "trash") } }
                            .padding(.horizontal, 8)
                        }
                    }.padding(.vertical, 10)
                }
            }
        }.background(p.bgCanvas)
    }

    private func emptyLabel(_ text: String, p: AntigravityPalette) -> some View {
        VStack { Spacer(); Text(text).font(.subheadline).foregroundColor(p.textSecondary).multilineTextAlignment(.center).padding(.horizontal, 20); Spacer() }.frame(maxWidth: .infinity)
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
                    SearchFieldBar(text: $query, placeholder: "搜索整本书的正文内容...", palette: p) { performSearch() }
                    Button("搜索") { performSearch() }.font(.subheadline.weight(.semibold)).foregroundColor(p.accent)
                }
                HStack {
                    Button { withAnimation(.easeInOut(duration: 0.18)) { showReplaceBox.toggle() } } label: {
                        Label(showReplaceBox ? "收起全局替换" : "展开全局替换", systemImage: "arrow.2.squarepath").font(.caption.weight(.medium)).foregroundColor(p.accent)
                    }
                    Spacer()
                    if !results.isEmpty { Text("共命中 \(results.count) 处").font(.caption).foregroundColor(p.textSecondary) }
                }
                if showReplaceBox {
                    HStack(spacing: 8) {
                        TextField("全局替换为...", text: $replaceText).foregroundColor(p.textPrimary).elevatedField(p)
                        Button(isReplacing ? "替换中..." : "全部替换") { showReplaceConfirm = true }
                            .font(.subheadline.weight(.semibold)).foregroundColor(.white).padding(.horizontal, 14).padding(.vertical, 10)
                            .background(query.trimmingCharacters(in: .whitespaces).isEmpty ? p.textSecondary.opacity(0.4) : p.accent)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .disabled(query.trimmingCharacters(in: .whitespaces).isEmpty || isReplacing)
                    }
                }
                if let statusMsg { Text(statusMsg).font(.caption).foregroundColor(p.accent).frame(maxWidth: .infinity, alignment: .leading) }
                if isSearching {
                    Spacer(); ProgressView("搜索全书中...").foregroundColor(p.textSecondary); Spacer()
                } else if results.isEmpty {
                    Spacer(); Text(query.isEmpty ? "输入关键词搜索整本小说，点击结果可快速跳转" : "未找到匹配内容").font(.subheadline).foregroundColor(p.textSecondary); Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { idx, hit in
                                Button { onSelectHit(results, idx); dismiss() } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(hit.chapterTitle).font(.caption.weight(.semibold)).foregroundColor(p.accent)
                                        Text(hit.snippet).font(.subheadline).foregroundColor(p.textPrimary).lineLimit(2).multilineTextAlignment(.leading)
                                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(p.bgElevated).clipShape(RoundedRectangle(cornerRadius: 10))
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("搜全文").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .alert("确认全局替换", isPresented: $showReplaceConfirm) {
                Button("取消", role: .cancel) {}
                Button("确认替换", role: .destructive) { performGlobalReplace() }
            } message: { Text("将把全书所有章节中的「\(query)」替换为「\(replaceText)」，直接写回本地 TXT。确定继续吗？") }
        }.preferredColorScheme(theme.preferredColorScheme)
    }

    private func performSearch() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        isSearching = true; statusMsg = nil
        Task {
            defer { isSearching = false }
            do { results = try await connection.searchProject(projectId: projectId, query: q) }
            catch { statusMsg = "搜索失败：\(error.localizedDescription)" }
        }
    }

    private func performGlobalReplace() {
        guard !query.isEmpty else { return }
        isReplacing = true; statusMsg = nil
        Task {
            defer { isReplacing = false }
            do {
                let res = try await connection.replaceAllInProject(projectId: projectId, findText: query, replaceText: replaceText)
                statusMsg = "全局替换完成：共替换 \(res.replacedCount) 处，涉及 \(res.modifiedChapters.count) 章。"
                onDidGlobalReplace()
                if !replaceText.isEmpty { query = replaceText; performSearch() } else { results = [] }
            } catch { statusMsg = "全局替换失败：\(error.localizedDescription)" }
        }
    }
}

// MARK: - 阅读设置（语音朗读 + 独立 Colab 云端 GPU 卡片 + 自动翻页）

struct ReaderFunctionSettingsSheet: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @EnvironmentObject var tts: SpeechTTSManager
    @Environment(\.dismiss) private var dismiss

    let onStartReading, onOpenEngineConfig, onOpenAudiobookConsole: () -> Void
    @StateObject private var colabModel = ColabControlModel()

    var body: some View {
        let p = theme.palette
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ttsSection(p: p)
                    ColabStatusCardView(model: colabModel, connection: connection, palette: p, compact: true) {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onOpenAudiobookConsole() }
                    }
                    autoPageTurnSection(p: p)
                }.padding(18)
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("阅读设置").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
            .task { await colabModel.refresh(using: connection) }
            .task(id: colabModel.status?.powerState) {
                while !Task.isCancelled && colabModel.status?.powerState == "starting" {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if !Task.isCancelled { await colabModel.refresh(using: connection) }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .preferredColorScheme(theme.preferredColorScheme)
    }

    private func ttsSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("语音朗读", systemImage: "headphones").font(.subheadline.weight(.semibold)).foregroundColor(p.textPrimary)
                Spacer()
                Text(tts.config.mode.displayName).font(.caption).foregroundColor(p.accent).padding(.horizontal, 8).padding(.vertical, 3).background(p.accent.opacity(0.14)).clipShape(Capsule())
            }
            HStack(spacing: 10) {
                Button {
                    if tts.isActive { tts.togglePlayPause() }
                    else { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { onStartReading() } }
                } label: {
                    Label(tts.isActive ? (tts.isPlaying ? "暂停朗读" : "继续朗读") : "开始朗读", systemImage: tts.isActive && tts.isPlaying ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.semibold)).foregroundColor(.white).frame(maxWidth: .infinity).frame(height: 40).background(p.accent).clipShape(RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain)
                if tts.isActive {
                    Button { tts.stop() } label: {
                        Label("关闭", systemImage: "stop.fill").font(.subheadline.weight(.medium)).foregroundColor(p.danger).padding(.horizontal, 14).frame(height: 40).background(p.bgElevated).clipShape(RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }
            if tts.isActive {
                HStack(spacing: 10) {
                    Button { tts.previousSegment() } label: { Label("上一句", systemImage: "backward.end.fill").font(.caption.weight(.medium)).foregroundColor(p.textPrimary).frame(maxWidth: .infinity).padding(.vertical, 8).background(p.bgElevated).clipShape(RoundedRectangle(cornerRadius: 8)) }.buttonStyle(.plain)
                    Button { tts.nextSegment() } label: { Label("下一句", systemImage: "forward.end.fill").font(.caption.weight(.medium)).foregroundColor(p.textPrimary).frame(maxWidth: .infinity).padding(.vertical, 8).background(p.bgElevated).clipShape(RoundedRectangle(cornerRadius: 8)) }.buttonStyle(.plain)
                }
            }
            HStack {
                Text("语速 \(String(format: "%.2fx", tts.config.speed))").font(.caption).foregroundColor(p.textSecondary).frame(width: 78, alignment: .leading)
                Slider(value: Binding(get: { tts.config.speed }, set: { tts.updateSpeed($0) }), in: 0.6...1.8, step: 0.05).tint(p.accent)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("定时关闭").font(.caption).foregroundColor(p.textSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(TTSSleepTimerOption.allCases) { opt in
                            let sel = tts.sleepTimerOption == opt
                            Button { tts.setSleepTimer(opt) } label: {
                                Text(opt.rawValue).font(.caption.weight(sel ? .semibold : .regular)).foregroundColor(sel ? .white : p.textSecondary)
                                    .padding(.horizontal, 10).padding(.vertical, 6).background(sel ? p.accent : p.bgElevated).clipShape(Capsule())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            Button { dismiss(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onOpenEngineConfig() } } label: {
                HStack {
                    Image(systemName: "waveform.badge.magnifyingglass").foregroundColor(p.accent)
                    Text("配置朗读引擎（系统 / Fish / 自建 / 离线配音）").font(.subheadline).foregroundColor(p.textPrimary)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption).foregroundColor(p.textSecondary)
                }.padding(12).background(p.bgElevated).clipShape(RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain)
        }.surfaceCard(p)
    }

    private func autoPageTurnSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("自动翻页", systemImage: "book.pages").font(.subheadline.weight(.semibold)).foregroundColor(p.textPrimary)
            Toggle(isOn: $theme.autoPageTurnEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("开启自动翻页").font(.subheadline).foregroundColor(p.textPrimary)
                    Text("翻页模式下按设定秒数自动翻页并无缝跨章").font(.caption2).foregroundColor(p.textSecondary)
                }
            }.tint(p.accent)
            HStack {
                Text("间隔 \(Int(theme.autoPageTurnInterval)) 秒").font(.caption).foregroundColor(p.textSecondary).frame(width: 78, alignment: .leading)
                Slider(value: $theme.autoPageTurnInterval, in: 3...30, step: 1).tint(p.accent)
            }
        }.surfaceCard(p)
    }
}

// MARK: - 小说书架（搜索 + 上传本地 TXT / EPUB）

struct BookshelfSheet: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    let onSelect: (NovelProject) -> Void
    @State private var searchText = ""
    @State private var isImporterPresented = false
    @State private var isImporting = false
    @State private var importMessage: String?
    @State private var isImportError = false

    private var filtered: [NovelProject] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return q.isEmpty ? connection.projects : connection.projects.filter { $0.name.lowercased().contains(q) }
    }

    var body: some View {
        let p = theme.palette
        NavigationStack {
            VStack(spacing: 0) {
                SearchFieldBar(text: $searchText, placeholder: "搜索书架中的小说...", palette: p).padding(.horizontal, 16).padding(.vertical, 10)
                if isImporting {
                    HStack(spacing: 8) { ProgressView().scaleEffect(0.8); Text("正在上传并解析分章...").font(.caption).foregroundColor(p.textSecondary) }.padding(.vertical, 6)
                } else if let msg = importMessage {
                    Text(msg).font(.caption).foregroundColor(isImportError ? p.danger : .green).padding(.horizontal, 16).padding(.vertical, 6).frame(maxWidth: .infinity, alignment: .leading)
                }
                if filtered.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: searchText.isEmpty ? "books.vertical" : "magnifyingglass").font(.title2).foregroundColor(p.textSecondary)
                        Text(searchText.isEmpty ? "书架为空，点击右上角上传本地 TXT 或 EPUB" : "未找到匹配「\(searchText)」的小说").font(.subheadline).foregroundColor(p.textSecondary).multilineTextAlignment(.center).padding(.horizontal, 24)
                        Spacer()
                    }
                } else {
                    List(filtered) { proj in
                        Button { onSelect(proj); dismiss() } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(proj.name).font(.headline).foregroundColor(p.textPrimary)
                                    Text("共 \(proj.chapterCount) 章").font(.caption).foregroundColor(p.textSecondary)
                                }
                                Spacer()
                                if proj.id == connection.selectedProjectId { Image(systemName: "checkmark.circle.fill").foregroundColor(p.accent) }
                            }
                        }.listRowBackground(p.bgSurface)
                    }.scrollContentBackground(.hidden)
                }
            }
            .background(p.bgCanvas.ignoresSafeArea()).navigationTitle("小说书架").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button { isImporterPresented = true } label: { Label("上传", systemImage: "doc.badge.plus") }.disabled(isImporting) }
            }
            .sheet(isPresented: $isImporterPresented) { BookDocumentPicker { handlePicked($0) } }
        }.preferredColorScheme(theme.preferredColorScheme)
    }

    private func handlePicked(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        guard ext == "txt" || ext == "epub" else { importMessage = "仅支持导入 .txt 或 .epub 格式"; isImportError = true; return }
        isImporting = true; importMessage = nil; isImportError = false
        Task {
            defer { isImporting = false }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url); try? FileManager.default.removeItem(at: url)
                let res = try await connection.importBook(fileName: url.lastPathComponent, data: data)
                importMessage = "已导入《\(res.project.name)》，共 \(res.importedChapters) 章"; onSelect(res.project); dismiss()
            } catch { importMessage = "导入失败：\(error.localizedDescription)"; isImportError = true }
        }
    }
}

struct BookDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        p.allowsMultipleSelection = false; p.shouldShowFileExtensions = true; p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_ c: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { if let u = urls.first { onPick(u) } }
    }
}
