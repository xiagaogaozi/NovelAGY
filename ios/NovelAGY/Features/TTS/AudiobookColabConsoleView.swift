import SwiftUI
import UniformTypeIdentifiers

struct AudiobookColabConsoleView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var theme: ThemeManager
    @EnvironmentObject var tts: SpeechTTSManager
    @Environment(\.dismiss) private var dismiss

    let currentChapterId: String?
    let currentChapterIndex: Int
    let onPlayOfflineCurrentChapter: () -> Void

    enum BatchScope: String, CaseIterable, Identifiable {
        case currentOnly = "仅当前章"
        case next10 = "后 10 章"
        case next30 = "后 30 章"
        case wholeBook = "整本书"
        var id: String { rawValue }
    }

    @State private var colabStatus: ColabStatusResponse?
    @State private var readyChapters: [AudiobookChapterSummary] = []
    @State private var isLoadingStatus = false
    @State private var isPowerActionBusy = false
    @State private var isQuotaBusy = false
    @State private var actionFeedback: String?
    @State private var isActionError = false

    @State private var selectedScope: BatchScope = .currentOnly
    @State private var selectedVoice: String = "mucheng"
    @State private var autoStartColab = true
    @State private var autoShutdownColab = true
    @State private var overwriteExisting = false

    @State private var isConfigExpanded = false
    @State private var cfgNotebookUrl = ""
    @State private var cfgTtsBaseUrl = ""
    @State private var cfgTtsApiKey = ""
    @State private var cfgDefaultVoice = "mucheng"

    @State private var isImporterPresented = false
    @State private var isUploadingAudio = false

    private var activeJob: AudiobookJobProgress? {
        guard let j = connection.activeAudiobookJob,
              j.projectId == connection.selectedProjectId else { return nil }
        return j
    }

    var body: some View {
        let p = theme.palette
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    colabControlCard(p: p)
                    batchGenerationCard(p: p)
                    offlineLibraryAndUploadCard(p: p)
                }
                .padding(16)
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .navigationTitle("离线配音与 Colab 控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await reloadAll() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoadingStatus)
                }
            }
            .task {
                await reloadAll()
            }
            .task(id: colabStatus?.powerState) {
                // 开机启动过程中每 5 秒自动轮询一次状态直到上线
                guard colabStatus?.powerState == "starting" else { return }
                while !Task.isCancelled && colabStatus?.powerState == "starting" {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { break }
                    await refreshColabOnly()
                }
            }
            .sheet(isPresented: $isImporterPresented) {
                BookDocumentPicker { pickedURL in
                    handleUploadAudioFile(pickedURL)
                }
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }

    // MARK: - 1. 家宽沙盒 Colab 开关机 & 真实额度卡片

    @ViewBuilder
    private func colabControlCard(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Colab 云端 GPU（家宽沙盒控制）", systemImage: "cpu")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(p.textPrimary)
                Spacer()
                statusBadge(p: p)
            }

            if let st = colabStatus {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        metricChip(
                            title: "计算单元余额",
                            value: quotaDisplayText(st),
                            highlight: true,
                            p: p
                        )
                        metricChip(
                            title: "本次运行时长",
                            value: st.online ? formatUptime(st.uptimeSec) : "未开机",
                            highlight: false,
                            p: p
                        )
                    }

                    if st.online {
                        HStack(spacing: 12) {
                            metricChip(
                                title: "GPU / 显存",
                                value: st.vramTotalMb > 0
                                    ? "\(shortGpuName(st.gpuName)) · \(st.vramUsedMb/1024)/\(st.vramTotalMb/1024)G"
                                    : shortGpuName(st.gpuName),
                                highlight: false,
                                p: p
                            )
                            metricChip(
                                title: "本次估算消耗",
                                value: String(format: "%.2f CU", st.estimatedSessionCu),
                                highlight: false,
                                p: p
                            )
                        }
                    }

                    if !st.powerMessage.isEmpty {
                        Text(st.powerMessage)
                            .font(.caption)
                            .foregroundColor(st.powerState == "needs_login" || st.powerState == "error" ? p.danger : p.textSecondary)
                            .padding(.top, 2)
                    }
                }
            } else if isLoadingStatus {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text("正在探测家宽沙盒与 Colab 状态...")
                        .font(.caption)
                        .foregroundColor(p.textSecondary)
                }
            }

            HStack(spacing: 10) {
                Button {
                    triggerColabStart()
                } label: {
                    HStack(spacing: 6) {
                        if isPowerActionBusy || colabStatus?.powerState == "starting" {
                            ProgressView().scaleEffect(0.75).tint(.white)
                        } else {
                            Image(systemName: "power")
                        }
                        Text(colabStatus?.online == true ? "已开机" : "沙盒开机")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(colabStatus?.online == true ? Color.green : p.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isPowerActionBusy || colabStatus?.online == true)

                Button {
                    triggerColabShutdown()
                } label: {
                    Label("一键关机", systemImage: "power.dotted")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(p.danger)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(p.danger.opacity(0.14))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isPowerActionBusy)

                Button {
                    triggerRefreshQuota()
                } label: {
                    HStack(spacing: 4) {
                        if isQuotaBusy { ProgressView().scaleEffect(0.7) }
                        else { Image(systemName: "gauge.with.dots.needle.67percent") }
                        Text("查额度")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundColor(p.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isQuotaBusy)
            }

            // 折叠式 Colab / Drama 3 连接配置
            DisclosureGroup(isExpanded: $isConfigExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    configField(title: "Drama 3 公网地址", text: $cfgTtsBaseUrl, placeholder: "https://claude.lunemys5.org/tts", p: p)
                    configField(title: "Drama 3 API Key（留空保持不变）", text: $cfgTtsApiKey, placeholder: colabStatus?.config.apiKeyMasked ?? "输入 api_key", p: p)
                    configField(title: "默认音色名", text: $cfgDefaultVoice, placeholder: "mucheng", p: p)
                    configField(title: "Colab 笔记本链接", text: $cfgNotebookUrl, placeholder: "https://colab.research.google.com/drive/...", p: p)
                    Button("保存 Colab 配置到 VPS") {
                        saveColabConfig()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(p.accent)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .padding(.top, 8)
            } label: {
                Text("配置 Colab 笔记本与 Drama 3 接口")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)
            }
        }
        .padding(14)
        .background(p.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 2. 一键批量离线配音工坊卡片

    @ViewBuilder
    private func batchGenerationCard(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("批量生成离线配音（跑完离线逐句高亮跟读）", systemImage: "waveform.badge.plus")
                .font(.subheadline.weight(.semibold))
                .foregroundColor(p.textPrimary)

            // 范围选择
            HStack(spacing: 4) {
                ForEach(BatchScope.allCases) { scope in
                    let active = (selectedScope == scope)
                    Button {
                        selectedScope = scope
                    } label: {
                        Text(scope.rawValue)
                            .font(.caption.weight(active ? .semibold : .regular))
                            .foregroundColor(active ? (theme.mode == .dark ? .black : .white) : p.textSecondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(active ? p.textPrimary : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(p.bgElevated)
            .clipShape(RoundedRectangle(cornerRadius: 9))

            // 音色选择
            VStack(alignment: .leading, spacing: 6) {
                Text("配音音色")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)
                TextField("例如 mucheng", text: $selectedVoice)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(p.bgElevated)
                    .foregroundColor(p.textPrimary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                let quickVoices = (colabStatus?.voices.isEmpty == false) ? colabStatus!.voices : ["mucheng", "mucheng_drama"]
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(quickVoices.prefix(12), id: \.self) { v in
                            let chosen = (selectedVoice == v)
                            Button {
                                selectedVoice = v
                            } label: {
                                Text(v)
                                    .font(.caption2.weight(chosen ? .semibold : .regular))
                                    .foregroundColor(chosen ? .white : p.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(chosen ? p.accent : p.bgElevated)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Toggle(isOn: $autoStartColab) {
                Text("Colab 离线时自动由家宽沙盒开机")
                    .font(.caption)
                    .foregroundColor(p.textPrimary)
            }
            .tint(p.accent)

            Toggle(isOn: $autoShutdownColab) {
                Text("全部配音完成后自动关闭 Colab 省额度")
                    .font(.caption)
                    .foregroundColor(p.textPrimary)
            }
            .tint(p.accent)

            Toggle(isOn: $overwriteExisting) {
                Text("覆盖重新生成已有配音的章节")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)
            }
            .tint(p.accent)

            if let job = activeJob {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(job.message.isEmpty ? "任务状态：\(job.status)" : job.message)
                            .font(.caption.weight(.medium))
                            .foregroundColor(job.status == "failed" ? p.danger : p.textPrimary)
                        Spacer()
                        Text("\(job.completedChapters)/\(max(1, job.totalChapters)) 章")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(p.textSecondary)
                    }
                    if job.isRunning {
                        ProgressView(
                            value: Double(job.completedChapters),
                            total: Double(max(1, job.totalChapters))
                        )
                        .tint(p.accent)
                        if job.currentTotalSegments > 0 {
                            Text("当前章进度：\(job.currentSegment) / \(job.currentTotalSegments) 句（手机锁屏/关机不中断）")
                                .font(.caption2)
                                .foregroundColor(p.textSecondary)
                        }
                    }
                }
                .padding(10)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            if let actionFeedback {
                Text(actionFeedback)
                    .font(.caption)
                    .foregroundColor(isActionError ? p.danger : .green)
            }

            HStack(spacing: 10) {
                if activeJob?.isRunning == true {
                    Button {
                        cancelBatchJob()
                    } label: {
                        Label("取消配音任务", systemImage: "stop.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(p.danger)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        startBatchJob()
                    } label: {
                        Label("开始后台离线配音", systemImage: "sparkles.tv")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 42)
                            .background(p.accent)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .background(p.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 3. 手动上传离线配音包 & 已就绪章节卡片

    @ViewBuilder
    private func offlineLibraryAndUploadCard(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("本书离线配音库", systemImage: "headphones.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(p.textPrimary)
                Spacer()
                Text("已就绪 \(readyChapters.count) / \(connection.chapters.count) 章")
                    .font(.caption)
                    .foregroundColor(p.accent)
            }

            HStack(spacing: 10) {
                Button {
                    isImporterPresented = true
                } label: {
                    HStack(spacing: 6) {
                        if isUploadingAudio { ProgressView().scaleEffect(0.75) }
                        else { Image(systemName: "square.and.arrow.up") }
                        Text(isUploadingAudio ? "上传中..." : "上传单章 MP3 / 整本 ZIP")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundColor(p.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(isUploadingAudio)

                if let curId = currentChapterId, connection.readyAudiobookChapterIds.contains(curId) {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            onPlayOfflineCurrentChapter()
                        }
                    } label: {
                        Label("离线听本章", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .background(Color.green)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
            }

            if !readyChapters.isEmpty {
                VStack(spacing: 6) {
                    ForEach(readyChapters.prefix(15)) { item in
                        HStack {
                            Image(systemName: "headphones")
                                .font(.caption)
                                .foregroundColor(p.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.chapterTitle.isEmpty ? item.chapterId : item.chapterTitle)
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(p.textPrimary)
                                    .lineLimit(1)
                                Text("\(item.voice) · \(formatDuration(item.durationMs)) · \(item.sizeBytes / 1024) KB")
                                    .font(.caption2)
                                    .foregroundColor(p.textSecondary)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(p.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            } else {
                Text("暂无已生成的离线配音。你可以直接点上方「开始后台离线配音」，或从文件上传已配好的 MP3 / ZIP 包。")
                    .font(.caption2)
                    .foregroundColor(p.textSecondary)
            }
        }
        .padding(14)
        .background(p.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 辅助视图组件与交互动作

    @ViewBuilder
    private func statusBadge(p: AntigravityPalette) -> some View {
        let online = colabStatus?.online ?? false
        let state = colabStatus?.powerState ?? "idle"
        let text: String = online ? "在线" : (state == "starting" ? "开机中" : (state == "needs_login" ? "需登录" : "已关机"))
        let color: Color = online ? .green : (state == "starting" ? .orange : (state == "needs_login" ? p.danger : p.textSecondary))
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption.weight(.semibold)).foregroundColor(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.14))
        .clipShape(Capsule())
    }

    @ViewBuilder
    private func metricChip(title: String, value: String, highlight: Bool, p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundColor(p.textSecondary)
            Text(value)
                .font(.caption.weight(.semibold))
                .foregroundColor(highlight ? p.accent : p.textPrimary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(p.bgElevated)
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func configField(title: String, text: Binding<String>, placeholder: String, p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundColor(p.textSecondary)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.caption)
                .padding(9)
                .background(p.bgElevated)
                .foregroundColor(p.textPrimary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private func quotaDisplayText(_ st: ColabStatusResponse) -> String {
        if let rem = st.estimatedRemainingCu {
            let tier = st.subscriptionTier.isEmpty ? "" : " (\(st.subscriptionTier))"
            return String(format: "%.1f CU%@", rem, tier)
        }
        if let bal = st.cuBalance {
            return String(format: "%.1f CU", bal)
        }
        return "点「查额度」读取"
    }

    private func shortGpuName(_ raw: String) -> String {
        let s = raw.replacingOccurrences(of: "NVIDIA ", with: "")
        return s.isEmpty ? "L4" : s
    }

    private func formatUptime(_ secs: Double) -> String {
        let total = max(0, Int(secs))
        let h = total / 3600
        let m = (total % 3600) / 60
        return h > 0 ? "\(h)时\(m)分" : "\(m)分钟"
    }

    private func formatDuration(_ ms: Int) -> String {
        let total = max(0, ms / 1000)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func reloadAll() async {
        isLoadingStatus = true
        defer { isLoadingStatus = false }
        await refreshColabOnly()
        if let pid = connection.selectedProjectId {
            if let ab = try? await connection.fetchAudiobookStatus(projectId: pid) {
                readyChapters = ab.readyChapters
            }
        }
    }

    private func refreshColabOnly() async {
        if let st = try? await connection.fetchColabStatus() {
            colabStatus = st
            if cfgNotebookUrl.isEmpty {
                cfgNotebookUrl = st.config.notebookUrl
                cfgTtsBaseUrl = st.config.ttsBaseUrl
                cfgDefaultVoice = st.config.defaultVoice
                selectedVoice = st.config.defaultVoice
            }
        }
    }

    private func triggerColabStart() {
        isPowerActionBusy = true
        actionFeedback = nil
        Task {
            defer { isPowerActionBusy = false }
            do {
                colabStatus = try await connection.startColabRemote()
                actionFeedback = "已向家宽沙盒发送开机指令，约 1~2 分钟上线"
                isActionError = false
            } catch {
                actionFeedback = "开机请求失败：\(error.localizedDescription)"
                isActionError = true
            }
        }
    }

    private func triggerColabShutdown() {
        isPowerActionBusy = true
        actionFeedback = nil
        Task {
            defer { isPowerActionBusy = false }
            do {
                colabStatus = try await connection.shutdownColabRemote()
                actionFeedback = "已发送关机指令释放 Colab GPU"
                isActionError = false
            } catch {
                actionFeedback = "关机请求失败：\(error.localizedDescription)"
                isActionError = true
            }
        }
    }

    private func triggerRefreshQuota() {
        isQuotaBusy = true
        actionFeedback = nil
        Task {
            defer { isQuotaBusy = false }
            do {
                let res = try await connection.refreshColabQuotaRemote()
                if let st = res.status { colabStatus = st }
                actionFeedback = res.ok ? "已刷新 Colab 真实计算单元额度" : (res.message ?? "刷新额度失败")
                isActionError = !res.ok
            } catch {
                actionFeedback = "查询额度失败：\(error.localizedDescription)"
                isActionError = true
            }
        }
    }

    private func saveColabConfig() {
        Task {
            do {
                colabStatus = try await connection.updateColabConfig(
                    notebookUrl: cfgNotebookUrl,
                    ttsBaseUrl: cfgTtsBaseUrl,
                    ttsApiKey: cfgTtsApiKey.isEmpty ? nil : cfgTtsApiKey,
                    defaultVoice: cfgDefaultVoice,
                    keepBrowserAlive: true
                )
                cfgTtsApiKey = ""
                actionFeedback = "已保存 Colab 配置到家宽沙盒"
                isActionError = false
            } catch {
                actionFeedback = "保存失败：\(error.localizedDescription)"
                isActionError = true
            }
        }
    }

    private func startBatchJob() {
        guard let pid = connection.selectedProjectId else { return }
        let allIds = connection.chapters.map { $0.id }
        let targetIds: [String]?
        switch selectedScope {
        case .currentOnly:
            if let cid = currentChapterId { targetIds = [cid] }
            else { targetIds = allIds.first.map { [$0] } }
        case .next10:
            let start = max(0, min(currentChapterIndex, max(0, allIds.count - 1)))
            let end = min(allIds.count, start + 10)
            targetIds = Array(allIds[start..<end])
        case .next30:
            let start = max(0, min(currentChapterIndex, max(0, allIds.count - 1)))
            let end = min(allIds.count, start + 30)
            targetIds = Array(allIds[start..<end])
        case .wholeBook:
            targetIds = nil
        }

        Task {
            do {
                _ = try await connection.startAudiobookGeneration(
                    projectId: pid,
                    chapterIds: targetIds,
                    voice: selectedVoice.trimmingCharacters(in: .whitespacesAndNewlines),
                    speed: tts.config.speed,
                    overwrite: overwriteExisting,
                    autoStartColab: autoStartColab,
                    autoShutdownColab: autoShutdownColab
                )
                actionFeedback = "后台配音任务已启动，可随时锁屏或切回阅读"
                isActionError = false
            } catch {
                actionFeedback = "启动失败：\(error.localizedDescription)"
                isActionError = true
            }
        }
    }

    private func cancelBatchJob() {
        guard let pid = connection.selectedProjectId else { return }
        Task {
            try? await connection.cancelAudiobookGeneration(projectId: pid)
        }
    }

    private func handleUploadAudioFile(_ url: URL) {
        guard let pid = connection.selectedProjectId else { return }
        let ext = url.pathExtension.lowercased()
        guard ["mp3", "m4a", "wav", "zip"].contains(ext) else {
            actionFeedback = "仅支持上传 .mp3 / .m4a / .wav 单章音频或 .zip 离线配音包"
            isActionError = true
            return
        }
        isUploadingAudio = true
        actionFeedback = nil
        Task {
            defer { isUploadingAudio = false }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                try? FileManager.default.removeItem(at: url)
                let count = try await connection.importAudiobookFile(
                    projectId: pid,
                    chapterId: ext == "zip" ? nil : currentChapterId,
                    fileName: url.lastPathComponent,
                    data: data,
                    voice: selectedVoice.isEmpty ? "imported" : selectedVoice
                )
                actionFeedback = "成功导入 \(count) 章离线配音，可直接带文字跟随离线收听！"
                isActionError = false
                if let ab = try? await connection.fetchAudiobookStatus(projectId: pid) {
                    readyChapters = ab.readyChapters
                }
            } catch {
                actionFeedback = "上传导入失败：\(error.localizedDescription)"
                isActionError = true
            }
        }
    }
}
