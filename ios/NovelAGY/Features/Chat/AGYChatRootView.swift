import SwiftUI
import UniformTypeIdentifiers

struct AGYChatRootView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var pendingRewrite: RewriteDraft?
    let safeTop: CGFloat
    let safeBottom: CGFloat
    let onJumpToReader: (String) -> Void

    @State private var selectedEffort = "medium"
    @State private var isSubagentExpanded = false
    @FocusState private var isComposerFocused: Bool

    var body: some View {
        let p = theme.palette
        let topPad = max(safeTop, 10)
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                MessageListView(
                    onJumpToReader: onJumpToReader,
                    onTapCanvas: {
                        isComposerFocused = false
                    }
                )
                .padding(.top, topPad + (connection.currentSubagents.isEmpty ? 4 : 42))

                ChatComposerView(
                    selectedEffort: $selectedEffort,
                    pendingRewrite: $pendingRewrite,
                    isInputFocused: $isComposerFocused
                )
                .padding(.bottom, isComposerFocused ? 0 : max(safeBottom - 16, 4))
            }
            .background(p.bgCanvas.ignoresSafeArea())

            if !connection.currentSubagents.isEmpty {
                SubagentFloatingCapsule(
                    subagents: connection.currentSubagents,
                    isExpanded: $isSubagentExpanded,
                    palette: p
                )
                .padding(.top, topPad + 6)
                .padding(.horizontal, 14)
            }
        }
        .background(p.bgCanvas.ignoresSafeArea())
    }
}

private struct SubagentFloatingCapsule: View {
    let subagents: [SubagentTaskItem]
    @Binding var isExpanded: Bool
    let palette: AntigravityPalette

    private var runningCount: Int {
        subagents.filter { $0.status == "running" }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: runningCount > 0 ? "person.2.wave.2.fill" : "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundColor(runningCount > 0 ? palette.accent : .green)
                    Text(runningCount > 0 ? "子代理 · \(runningCount) 运行中" : "子代理 · \(subagents.count) 项已完成")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(palette.textPrimary)
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundColor(palette.textSecondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(palette.bgSurface.opacity(0.96))
                .overlay(Capsule().stroke(palette.borderSubtle, lineWidth: 1))
                .clipShape(Capsule())
                .shadow(color: .black.opacity(0.22), radius: 6, y: 2)
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(subagents) { sub in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: sub.status == "running" ? "circle.dotted" : (sub.status == "completed" ? "checkmark.circle.fill" : "xmark.circle.fill"))
                                .font(.caption)
                                .foregroundColor(sub.status == "running" ? palette.accent : (sub.status == "completed" ? .green : palette.danger))
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sub.role)
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(palette.textPrimary)
                                if !sub.summary.isEmpty {
                                    Text(sub.summary)
                                        .font(.caption2)
                                        .foregroundColor(palette.textSecondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(palette.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }
                .padding(10)
                .background(palette.bgSurface.opacity(0.98))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(palette.borderSubtle, lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

struct BottomBarActionButton: View {
    let icon: String
    let title: String
    let color: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .regular))
                    .frame(width: 24, height: 24, alignment: .center)
                Text(title)
                    .font(.system(size: 11, weight: .regular))
                    .lineLimit(1)
                    .frame(height: 14, alignment: .center)
            }
            .foregroundColor(color)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ProjectConversationDrawer: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager

    @Binding var isOpen: Bool
    let safeTop: CGFloat
    let safeBottom: CGFloat
    @State private var isNewProjectSheetOpen = false
    @State private var isNewIGSSheetOpen = false
    @State private var isImportingIGSCard = false
    @State private var igsImportMessage: String?
    @State private var isAGYSettingsOpen = false
    @State private var newProjectName = ""
    @State private var newIGSName = ""
    @State private var newIGSCharName = ""
    @State private var newIGSOpening = ""
    @State private var projectPendingDelete: NovelProject?
    @State private var igsSessionPendingDelete: IGSSessionSummary?
    @State private var convPendingDelete: ConversationSummary?

    var body: some View {
        let p = theme.palette
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(connection.appMode == .igs ? "IGS 模式" : "NovelAGY")
                    .font(.title3.weight(.bold))
                    .foregroundColor(p.textPrimary)
                Spacer()
                Button {
                    theme.toggleMode()
                } label: {
                    Image(systemName: theme.mode == .dark ? "sun.max" : "moon.stars")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(p.textSecondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    isAGYSettingsOpen = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundColor(p.textSecondary)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    if connection.appMode == .igs {
                        isNewIGSSheetOpen = true
                    } else {
                        isNewProjectSheetOpen = true
                    }
                } label: {
                    Image(systemName: connection.appMode == .igs ? "plus.rectangle.on.folder" : "folder.badge.plus")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundColor(p.accent)
                        .frame(width: 30, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, max(safeTop, 12) + 8)
            .padding(.bottom, 14)
            .background(p.bgSurface.ignoresSafeArea(edges: .top))

            Divider().background(p.borderSubtle)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if connection.appMode == .igs {
                        HStack {
                            Text("IGS 剧本（独立 igs/ 目录）")
                                .font(.caption.weight(.semibold))
                                .foregroundColor(p.textSecondary)
                            Spacer()
                            Button("导入角色卡") {
                                isImportingIGSCard = true
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.accent)
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)

                        if let igsImportMessage {
                            Text(igsImportMessage)
                                .font(.caption2)
                                .foregroundColor(p.accent)
                                .padding(.horizontal, 16)
                        }

                        if connection.igsSessions.isEmpty {
                            Text("暂无 IGS 剧本，点右上角新建或点击「导入角色卡」导入 PNG/JSON。")
                                .font(.caption)
                                .foregroundColor(p.textSecondary)
                                .padding(.horizontal, 16)
                        }

                        ForEach(connection.igsSessions) { sess in
                            let isSelected = (connection.selectedIGSSessionId == sess.id)
                            HStack(spacing: 4) {
                                Button {
                                    Task {
                                        await connection.selectIGSSession(sess.id)
                                    }
                                } label: {
                                    HStack {
                                        Image(systemName: isSelected ? "sparkles.tv.fill" : "sparkles.tv")
                                            .foregroundColor(isSelected ? p.accent : p.textSecondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(sess.name)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(p.textPrimary)
                                                .lineLimit(1)
                                            Text("\(sess.messageCount) 楼 · \(sess.worldCount) 设定")
                                                .font(.caption2)
                                                .foregroundColor(p.textSecondary)
                                        }
                                        Spacer()
                                    }
                                }
                                Button {
                                    igsSessionPendingDelete = sess
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundColor(p.textSecondary.opacity(0.75))
                                        .padding(6)
                                }
                            }
                            .padding(.leading, 14)
                            .padding(.trailing, 6)
                            .padding(.vertical, 6)
                            .background(isSelected ? p.bgElevated : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .padding(.horizontal, 8)
                        }
                    } else {
                        Text("小说项目（一本一项目）")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.textSecondary)
                            .padding(.horizontal, 16)
                            .padding(.top, 12)

                        ForEach(connection.projects) { proj in
                            HStack(spacing: 4) {
                                Button {
                                    connection.selectedProjectId = proj.id
                                    Task {
                                        await connection.refreshConversations(projectId: proj.id)
                                        await connection.refreshChapters(projectId: proj.id)
                                    }
                                } label: {
                                    HStack {
                                        Image(systemName: connection.selectedProjectId == proj.id ? "folder.fill" : "folder")
                                            .foregroundColor(connection.selectedProjectId == proj.id ? p.accent : p.textSecondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(proj.name)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundColor(p.textPrimary)
                                                .lineLimit(1)
                                            Text("\(proj.chapterCount) 章")
                                                .font(.caption2)
                                                .foregroundColor(p.textSecondary)
                                        }
                                        Spacer()
                                    }
                                }
                                Button {
                                    projectPendingDelete = proj
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                        .foregroundColor(p.textSecondary.opacity(0.75))
                                        .padding(6)
                                }
                            }
                            .padding(.leading, 14)
                            .padding(.trailing, 6)
                            .padding(.vertical, 6)
                            .background(connection.selectedProjectId == proj.id ? p.bgElevated : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .contextMenu {
                                Button(role: .destructive) {
                                    projectPendingDelete = proj
                                } label: {
                                    Label("删除小说项目", systemImage: "trash")
                                }
                            }
                            .padding(.horizontal, 8)
                        }
                    }

                    Divider().background(p.borderSubtle).padding(.vertical, 4)

                    HStack {
                        Text("历史对话")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.textSecondary)
                        Spacer()
                        if let pid = connection.selectedProjectId {
                            Button("+ 新建") {
                                Task {
                                    _ = await connection.createConversation(projectId: pid)
                                    withAnimation { isOpen = false }
                                }
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundColor(p.accent)
                        }
                    }
                    .padding(.horizontal, 16)

                    ForEach(connection.conversations) { conv in
                        HStack(spacing: 4) {
                            Button {
                                connection.activeConversationId = conv.id
                                if let pid = connection.selectedProjectId {
                                    Task { await connection.loadConversationHistory(projectId: pid, convId: conv.id) }
                                }
                                withAnimation { isOpen = false }
                            } label: {
                                HStack {
                                    Image(systemName: "bubble.left")
                                        .font(.caption)
                                        .foregroundColor(connection.activeConversationId == conv.id ? p.accent : p.textSecondary)
                                    Text(conv.title)
                                        .font(.subheadline)
                                        .foregroundColor(p.textPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                }
                            }
                            Button {
                                convPendingDelete = conv
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundColor(p.textSecondary.opacity(0.75))
                                    .padding(6)
                            }
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 6)
                        .padding(.vertical, 6)
                        .background(connection.activeConversationId == conv.id ? p.bgElevated : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .contextMenu {
                            Button(role: .destructive) {
                                convPendingDelete = conv
                            } label: {
                                Label("删除对话", systemImage: "trash")
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                }
            }

        }
        .background(p.bgSurface.ignoresSafeArea())
        .sheet(isPresented: $isAGYSettingsOpen) {
            AGYAppSettingsSheet(onDidDisconnect: {
                isOpen = false
            })
        }
        .sheet(isPresented: $isNewProjectSheetOpen) {
            NavigationStack {
                Form {
                    Section("小说名称（将自动创建正文、设定、文风文件夹）") {
                        TextField("例如：我的新书", text: $newProjectName)
                    }
                }
                .navigationTitle("新建小说项目")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { isNewProjectSheetOpen = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("创建") {
                            let name = newProjectName.trimmingCharacters(in: .whitespacesAndNewlines)
                            newProjectName = ""
                            isNewProjectSheetOpen = false
                            Task {
                                _ = try? await connection.createProject(name: name)
                            }
                        }
                        .disabled(newProjectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .alert("删除小说项目", isPresented: Binding(
            get: { projectPendingDelete != nil },
            set: { if !$0 { projectPendingDelete = nil } }
        ), presenting: projectPendingDelete) { proj in
            Button("取消", role: .cancel) { projectPendingDelete = nil }
            Button("确认删除", role: .destructive) {
                let targetId = proj.id
                projectPendingDelete = nil
                Task { try? await connection.deleteProject(projectId: targetId) }
            }
        } message: { proj in
            Text("确定永久删除《\(proj.name)》及其本地目录中的所有章节、设定与历史对话吗？此操作不可撤销。")
        }
        .sheet(isPresented: $isNewIGSSheetOpen) {
            NavigationStack {
                Form {
                    Section("剧本名称（存放在独立 igs/ 目录）") {
                        TextField("例如：冬日车站", text: $newIGSName)
                        TextField("主角色名（可选，默认同剧本名）", text: $newIGSCharName)
                    }
                    Section("开场白（支持 Markdown 与 IGS 标签，可选）") {
                        TextEditor(text: $newIGSOpening)
                            .frame(minHeight: 90)
                    }
                }
                .navigationTitle("新建 IGS 剧本")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { isNewIGSSheetOpen = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("创建") {
                            let name = newIGSName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let ch = newIGSCharName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let op = newIGSOpening.trimmingCharacters(in: .whitespacesAndNewlines)
                            newIGSName = ""
                            newIGSCharName = ""
                            newIGSOpening = ""
                            isNewIGSSheetOpen = false
                            Task {
                                _ = try? await connection.createIGSSession(name: name, characterName: ch, firstMessage: op)
                            }
                        }
                        .disabled(newIGSName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $isImportingIGSCard,
            allowedContentTypes: [.png, .json],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    igsImportMessage = "读取角色卡文件失败"
                    return
                }
                let fname = url.lastPathComponent
                igsImportMessage = "正在导入 \(fname)..."
                Task {
                    do {
                        let imported = try await connection.importIGSCharacterCard(fileName: fname, data: data)
                        igsImportMessage = "已导入《\(imported.name)》"
                    } catch {
                        igsImportMessage = "导入失败：\(error.localizedDescription)"
                    }
                }
            case .failure(let err):
                igsImportMessage = "选择文件失败：\(err.localizedDescription)"
            }
        }
        .alert("删除 IGS 剧本", isPresented: Binding(
            get: { igsSessionPendingDelete != nil },
            set: { if !$0 { igsSessionPendingDelete = nil } }
        ), presenting: igsSessionPendingDelete) { sess in
            Button("取消", role: .cancel) { igsSessionPendingDelete = nil }
            Button("确认删除", role: .destructive) {
                let sid = sess.id
                igsSessionPendingDelete = nil
                Task { try? await connection.deleteIGSSession(sessionId: sid) }
            }
        } message: { sess in
            Text("确定永久删除 IGS 剧本《\(sess.name)》及其 story/、world/ 与存档状态吗？此操作不可撤销。")
        }
        .alert("删除历史对话", isPresented: Binding(
            get: { convPendingDelete != nil },
            set: { if !$0 { convPendingDelete = nil } }
        ), presenting: convPendingDelete) { conv in
            Button("取消", role: .cancel) { convPendingDelete = nil }
            Button("删除", role: .destructive) {
                let targetConvId = conv.id
                convPendingDelete = nil
                if let pid = connection.selectedProjectId {
                    Task { try? await connection.deleteConversation(projectId: pid, convId: targetConvId) }
                }
            }
        } message: { conv in
            Text("确定删除对话“\(conv.title)”吗？")
        }
    }
}

/// AGY 专属独立设置页（与阅读页设置完全独立）：收纳防杀后台保活、主机信息、同步刷新与断开重扫
struct AGYAppSettingsSheet: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared
    @State private var isRefreshing = false
    @State private var refreshHint: String?
    @State private var igsSyncHint: String?
    @State private var igsSyncIsError = false

    let onDidDisconnect: () -> Void

    private var appVersionDisplay: String {
        let shortVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let buildNum = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1"
        return "v\(shortVer) (build \(buildNum))"
    }

    private var serverVersionDisplay: String {
        let ver = connection.serverPluginVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let commit = connection.serverGitCommit.trimmingCharacters(in: .whitespacesAndNewlines)
        if ver.isEmpty {
            return connection.isConnected ? "旧版服务端（未上报）" : "未获取"
        }
        return commit.isEmpty ? "v\(ver)" : "v\(ver) (\(commit))"
    }

    var body: some View {
        let p = theme.palette
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    // 运行模式切换区（小说创作模式 ⇄ IGS 沉浸式 Galgame 模式）
                    VStack(alignment: .leading, spacing: 12) {
                        Label("运行模式切换", systemImage: "rectangle.2.swap")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(p.textPrimary)

                        HStack(spacing: 4) {
                            ForEach(AppRunMode.allCases) { mode in
                                let active = (connection.appMode == mode)
                                Button {
                                    Task { await connection.switchAppMode(to: mode) }
                                } label: {
                                    Text(mode.shortName)
                                        .font(.subheadline.weight(active ? .semibold : .regular))
                                        .foregroundColor(active ? (theme.mode == .dark ? .black : .white) : p.textSecondary)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 36)
                                        .background(active ? p.textPrimary : Color.clear)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                        .background(p.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Text(connection.appMode == .igs
                             ? "当前为 IGS 模式：数据独立保存在 igs/ 目录（.md 剧情 + .json 状态），最右侧为原版 IGS 全屏舞台，与中间 AGY 对话双向同步。"
                             : "当前为小说创作模式：数据保存在 novels/ 目录，最右侧为纯文本仿真翻页小说阅读器。")
                            .font(.caption2)
                            .foregroundColor(p.textSecondary)

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("IGS 官方引擎版本")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(p.textPrimary)
                                if let st = connection.igsVersionStatus, st.installed {
                                    Text("已安装 v\(st.version)（稀疏同步自作者仓库）")
                                        .font(.caption2)
                                        .foregroundColor(.green)
                                } else {
                                    Text("尚未同步，点击右侧按钮拉取作者最新版")
                                        .font(.caption2)
                                        .foregroundColor(.orange)
                                }
                            }
                            Spacer()
                            Button {
                                igsSyncHint = nil
                                igsSyncIsError = false
                                Task {
                                    do {
                                        igsSyncHint = try await connection.syncIGSUpstream()
                                    } catch {
                                        igsSyncIsError = true
                                        igsSyncHint = error.localizedDescription
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    if connection.isSyncingIGS { ProgressView().scaleEffect(0.7) }
                                    Text(connection.isSyncingIGS ? "同步中..." : "同步作者更新")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(p.accent)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .disabled(connection.isSyncingIGS)
                        }
                        .padding(10)
                        .background(p.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                        if let igsSyncHint {
                            Text(igsSyncHint)
                                .font(.caption2)
                                .foregroundColor(igsSyncIsError ? p.danger : .green)
                        }
                    }
                    .padding(14)
                    .background(p.bgSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                    // 后台保活区
                    VStack(alignment: .leading, spacing: 10) {
                        Label("后台运行与锁屏保活", systemImage: "bolt.shield")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(p.textPrimary)

                        Toggle(isOn: Binding(
                            get: { keepAlive.isKeepAliveEnabled },
                            set: { keepAlive.toggleKeepAlive($0) }
                        )) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("防杀后台保活")
                                    .font(.subheadline)
                                    .foregroundColor(p.textPrimary)
                                Text("开启定位保活并在 iOS 通知中心/锁屏持续同步电脑端生成进度")
                                    .font(.caption2)
                                    .foregroundColor(p.textSecondary)
                            }
                        }
                        .tint(p.accent)
                    }
                    .padding(14)
                    .background(p.bgSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                    // 当前连接主机管理区
                    VStack(alignment: .leading, spacing: 12) {
                        Label("连接主机管理", systemImage: "desktopcomputer")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(p.textPrimary)

                        HStack(spacing: 10) {
                            Circle()
                                .fill(connection.isConnected ? Color.green : Color.orange)
                                .frame(width: 9, height: 9)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(connection.serverHostName.isEmpty ? "已连接主机" : connection.serverHostName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundColor(p.textPrimary)
                                Text(connection.pairing?.displayAddress ?? "未配置地址")
                                    .font(.caption)
                                    .foregroundColor(p.textSecondary)
                                Text("主机插件版本：\(serverVersionDisplay)")
                                    .font(.caption2)
                                    .foregroundColor(p.textSecondary)
                            }
                            Spacer()
                            Text(connection.isConnected ? "在线" : "重连中")
                                .font(.caption2.weight(.semibold))
                                .foregroundColor(connection.isConnected ? .green : .orange)
                        }
                        .padding(12)
                        .background(p.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                        if let refreshHint {
                            Text(refreshHint)
                                .font(.caption)
                                .foregroundColor(.green)
                        }

                        Button {
                            isRefreshing = true
                            refreshHint = nil
                            Task {
                                defer { isRefreshing = false }
                                refreshHint = await connection.syncServerAndRefreshAll()
                            }
                        } label: {
                            HStack {
                                if isRefreshing { ProgressView().scaleEffect(0.8) }
                                Label(isRefreshing ? "正在检查更新并同步..." : "同步刷新项目与模型", systemImage: "arrow.clockwise")
                                    .font(.subheadline.weight(.medium))
                            }
                            .foregroundColor(p.textPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(p.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(isRefreshing)

                        Button {
                            connection.disconnectAndClear()
                            dismiss()
                            onDidDisconnect()
                        } label: {
                            Label("断开连接并重新扫码", systemImage: "qrcode.viewfinder")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(p.danger)
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(p.danger.opacity(0.12))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(14)
                    .background(p.bgSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 14))

                    // App 客户端版本号
                    VStack(spacing: 4) {
                        Text("NovelAGY iOS \(appVersionDisplay)")
                            .font(.caption)
                            .foregroundColor(p.textSecondary)
                        Text("主机插件 \(serverVersionDisplay)")
                            .font(.caption2)
                            .foregroundColor(p.textSecondary.opacity(0.75))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 6)
                    .padding(.bottom, 12)
                }
                .padding(18)
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("NovelAGY 设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }
}
