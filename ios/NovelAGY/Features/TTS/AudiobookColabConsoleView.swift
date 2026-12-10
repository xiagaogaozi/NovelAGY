import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class VoiceSampleAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var activeTag: String?
    @Published var isPlaying: Bool = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0

    private var player: AVAudioPlayer?
    private var stopAtTime: Double?
    private var timerTask: Task<Void, Never>?

    func loadLocalFile(url: URL, tag: String) {
        stop()
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url)
            p.delegate = self
            p.prepareToPlay()
            self.player = p
            self.activeTag = tag
            self.duration = max(0, p.duration)
            self.currentTime = 0
            self.isPlaying = false
            self.stopAtTime = nil
        } catch {
            stop()
        }
    }

    func play(url: URL, tag: String, startAt: Double? = nil, stopAt: Double? = nil) {
        if activeTag != tag || player == nil {
            loadLocalFile(url: url, tag: tag)
        }
        guard let p = player else { return }
        if let startAt {
            p.currentTime = max(0, min(startAt, max(0, p.duration - 0.1)))
            currentTime = p.currentTime
        }
        self.stopAtTime = stopAt
        p.play()
        isPlaying = true
        startTimer()
    }

    func togglePlayPause(url: URL, tag: String) {
        if activeTag == tag, let p = player {
            if p.isPlaying {
                p.pause()
                isPlaying = false
                timerTask?.cancel()
            } else {
                stopAtTime = nil
                p.play()
                isPlaying = true
                startTimer()
            }
        } else {
            play(url: url, tag: tag)
        }
    }

    func seek(to time: Double) {
        guard let p = player else { return }
        let clamped = max(0, min(time, max(0, p.duration - 0.05)))
        p.currentTime = clamped
        currentTime = clamped
    }

    func stop() {
        timerTask?.cancel()
        timerTask = nil
        player?.stop()
        player = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        activeTag = nil
        stopAtTime = nil
    }

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self, let p = self.player else { break }
                self.currentTime = p.currentTime
                if let limit = self.stopAtTime, p.currentTime >= limit {
                    p.pause()
                    self.isPlaying = false
                    self.stopAtTime = nil
                    break
                }
                if !p.isPlaying {
                    self.isPlaying = false
                    break
                }
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.isPlaying = false
            self?.stopAtTime = nil
            self?.currentTime = 0
            self?.timerTask?.cancel()
        }
    }
}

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

    // 音色工坊（上传 MP3 自动炼音色 + 起止秒数裁剪 + 本地/云端试听）
    @StateObject private var samplePlayer = VoiceSampleAudioPlayer()
    @State private var customVoices: [CustomVoiceItem] = []
    @State private var isRefreshingVoices = false
    @State private var voiceSearchText: String = ""
    @State private var isVoicePickerPresented = false
    @State private var pickedVoiceURL: URL?
    @State private var pickedVoiceFileName: String = ""
    @State private var pickedVoiceDuration: Double = 0
    @State private var cloneVoiceId: String = ""
    @State private var cloneStartSecText: String = ""
    @State private var cloneEndSecText: String = ""
    @State private var cloneTranscriptText: String = ""
    @State private var isCloningVoice = false
    @State private var voiceStudioFeedback: String?
    @State private var isVoiceStudioError = false
    @State private var loadingSampleVoiceId: String?
    @State private var cachedRemoteVoiceURLs: [String: URL] = [:]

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
                    voiceCloningStudioCard(p: p)
                    offlineLibraryAndUploadCard(p: p)
                }
                .padding(16)
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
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
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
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
            .sheet(isPresented: $isVoicePickerPresented) {
                BookDocumentPicker { pickedURL in
                    handlePickVoiceAudioFile(pickedURL)
                }
            }
            .onDisappear {
                samplePlayer.stop()
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }

    // MARK: - 1. 家宽沙盒 Colab 开关机 & 真实额度卡片

    @ViewBuilder
    private func colabControlCard(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Colab 云端 GPU", systemImage: "cpu")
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
                        Text(colabStatus?.online == true ? "已开机" : "开机")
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

                let quickVoices = mergedQuickVoices()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(quickVoices, id: \.self) { v in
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
                Text("Colab 离线时自动远程开机")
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
                        Label("开始离线配音（\(selectedScope.rawValue)）", systemImage: "sparkles.tv")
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

    // MARK: - 3. 音色工坊（上传 MP3 自动炼音色 + 起止秒数 + 音频试听）

    @ViewBuilder
    private func voiceCloningStudioCard(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("音色工坊（上传 MP3 自动炼音色）", systemImage: "waveform.and.mic")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(p.textPrimary)
                Spacer()
                Text("已存 \(customVoices.count) 个")
                    .font(.caption)
                    .foregroundColor(p.accent)
                Button {
                    Task { await refreshSandboxVoices(syncFromColab: true) }
                } label: {
                    HStack(spacing: 4) {
                        if isRefreshingVoices {
                            ProgressView().scaleEffect(0.65)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption2.weight(.semibold))
                        }
                        Text("刷新")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundColor(p.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(p.accent.opacity(0.14))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isRefreshingVoices)
            }

            // 1. 选择本地音频 & 试听打点
            Button {
                isVoicePickerPresented = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: pickedVoiceURL == nil ? "doc.badge.plus" : "music.note")
                    Text(pickedVoiceURL == nil ? "选择参考音频（MP3 / WAV / M4A）" : pickedVoiceFileName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    if pickedVoiceDuration > 0 {
                        Text(formatSeconds(pickedVoiceDuration))
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(p.textSecondary)
                    }
                }
                .foregroundColor(p.textPrimary)
                .padding(.horizontal, 12)
                .frame(height: 40)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)

            // 本地待上传音频试听器 + 一键设起止秒数
            if let localURL = pickedVoiceURL {
                let isLocalActive = (samplePlayer.activeTag == "__picked_local__")
                let totalDur = max(0.1, isLocalActive && samplePlayer.duration > 0 ? samplePlayer.duration : pickedVoiceDuration)
                let curPos = isLocalActive ? samplePlayer.currentTime : 0

                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Button {
                            samplePlayer.togglePlayPause(url: localURL, tag: "__picked_local__")
                        } label: {
                            Image(systemName: (isLocalActive && samplePlayer.isPlaying) ? "pause.circle.fill" : "play.circle.fill")
                                .font(.title2)
                                .foregroundColor(p.accent)
                        }
                        .buttonStyle(.plain)

                        Slider(
                            value: Binding(
                                get: { curPos },
                                set: { newVal in
                                    if !isLocalActive {
                                        samplePlayer.loadLocalFile(url: localURL, tag: "__picked_local__")
                                    }
                                    samplePlayer.seek(to: newVal)
                                }
                            ),
                            in: 0...totalDur
                        )
                        .tint(p.accent)

                        Text("\(formatSeconds(curPos)) / \(formatSeconds(totalDur))")
                            .font(.caption2.monospacedDigit())
                            .foregroundColor(p.textSecondary)
                    }

                    HStack(spacing: 8) {
                        Button {
                            cloneStartSecText = String(format: "%.1f", curPos)
                        } label: {
                            Text("当前设为起点")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(p.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(p.bgSurface)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            cloneEndSecText = String(format: "%.1f", curPos)
                        } label: {
                            Text("当前设为终点")
                                .font(.caption2.weight(.medium))
                                .foregroundColor(p.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(p.bgSurface)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        if let sVal = parsedDouble(cloneStartSecText) {
                            let eVal = parsedDouble(cloneEndSecText) ?? min(totalDur, sVal + 18.0)
                            Button {
                                samplePlayer.play(url: localURL, tag: "__picked_local__", startAt: sVal, stopAt: eVal)
                            } label: {
                                Label("试听区间", systemImage: "ear")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(p.accent)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(10)
                .background(p.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            // 2. 自定义音色 ID + 可选起止秒数
            VStack(alignment: .leading, spacing: 8) {
                configField(title: "自定义音色 ID（英文/数字/下划线，例如 fangyuan）", text: $cloneVoiceId, placeholder: "输入音色 ID", p: p)

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("开始秒（可选）").font(.caption2).foregroundColor(p.textSecondary)
                        TextField("留空自动去静音", text: $cloneStartSecText)
                            .keyboardType(.decimalPad)
                            .font(.caption)
                            .padding(9)
                            .background(p.bgElevated)
                            .foregroundColor(p.textPrimary)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("结束秒（可选，最长 22 秒）").font(.caption2).foregroundColor(p.textSecondary)
                        TextField("默认截 18 秒", text: $cloneEndSecText)
                            .keyboardType(.decimalPad)
                            .font(.caption)
                            .padding(9)
                            .background(p.bgElevated)
                            .foregroundColor(p.textPrimary)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }

                configField(title: "参考台词（可选，留空由 VPS 离线自动识别）", text: $cloneTranscriptText, placeholder: "留空自动转写，也可手动输入该片段原话", p: p)
            }

            if let voiceStudioFeedback {
                Text(voiceStudioFeedback)
                    .font(.caption)
                    .foregroundColor(isVoiceStudioError ? p.danger : .green)
            }

            Button {
                triggerCloneVoice()
            } label: {
                HStack(spacing: 6) {
                    if isCloningVoice {
                        ProgressView().scaleEffect(0.75).tint(.white)
                    } else {
                        Image(systemName: "wand.and.stars")
                    }
                    Text(isCloningVoice ? "正在提纯音频并自动转写炼制中..." : "上传并自动炼制音色")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background((pickedVoiceURL == nil || cloneVoiceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCloningVoice) ? p.accent.opacity(0.45) : p.accent)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(pickedVoiceURL == nil || cloneVoiceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCloningVoice)

            // 3. 已永久保存的沙盒全量音色列表（最大 5 块高度 + 滚动条，独立视图防点击选用回顶）
            let filteredVoices: [CustomVoiceItem] = {
                let q = voiceSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !q.isEmpty else { return customVoices }
                return customVoices.filter {
                    $0.voiceId.lowercased().contains(q)
                        || $0.effectiveDisplayName.lowercased().contains(q)
                        || $0.sourceLabel.contains(q)
                }
            }()

            if !customVoices.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("沙盒已保存音色（共 \(customVoices.count) 个 · 点击可试听原声）")
                            .font(.caption2)
                            .foregroundColor(p.textSecondary)
                        Spacer()
                        if filteredVoices.count > 5 {
                            Text("上下滑动查看更多")
                                .font(.system(size: 10))
                                .foregroundColor(p.textSecondary.opacity(0.8))
                        }
                    }

                    if customVoices.count > 5 {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption2)
                                .foregroundColor(p.textSecondary)
                            TextField("搜索音色名 / ID / 分类（如 内置 / 自建）", text: $voiceSearchText)
                                .font(.caption)
                                .foregroundColor(p.textPrimary)
                            if !voiceSearchText.isEmpty {
                                Button { voiceSearchText = "" } label: {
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
                    }

                    SandboxVoiceListScrollBox(
                        voices: filteredVoices,
                        selectedVoice: selectedVoice,
                        activeSampleTag: samplePlayer.activeTag,
                        isSamplePlaying: samplePlayer.isPlaying,
                        loadingSampleVoiceId: loadingSampleVoiceId,
                        palette: p,
                        onPlayToggle: { vid in
                            togglePlayRemoteVoice(vid)
                        },
                        onSelect: { vid in
                            // 直接更新选中态，不增删上方兄弟节点，杜绝触发外层/内层 ScrollView 重排回顶
                            selectedVoice = vid
                        },
                        onDelete: { vid in
                            deleteCustomVoiceItem(vid)
                        }
                    )
                }
            }
        }
        .padding(14)
        .background(p.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 14))
    }

    // MARK: - 4. 手动上传离线配音包 & 已就绪章节卡片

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
                        tts.config.mode = .offlineAudiobook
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

    private func formatSeconds(_ sec: Double) -> String {
        let total = max(0, Int(sec.rounded(.down)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func parsedDouble(_ text: String) -> Double? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        return Double(s)
    }

    private func mergedQuickVoices() -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for v in (colabStatus?.voices ?? []) + customVoices.map(\.voiceId) + ["mucheng", "mucheng_drama"] {
            if !v.isEmpty && !seen.contains(v) {
                seen.insert(v)
                result.append(v)
            }
        }
        return result
    }

    private func reloadAll() async {
        isLoadingStatus = true
        defer { isLoadingStatus = false }
        await refreshColabOnly()
        await refreshSandboxVoices(syncFromColab: false, silent: true)
        if let pid = connection.selectedProjectId {
            if let ab = try? await connection.fetchAudiobookStatus(projectId: pid) {
                readyChapters = ab.readyChapters
            }
        }
    }

    private func refreshSandboxVoices(syncFromColab: Bool, silent: Bool = false) async {
        isRefreshingVoices = true
        defer { isRefreshingVoices = false }
        do {
            let res = try await connection.fetchCustomVoices(sync: syncFromColab)
            customVoices = res.voices
            if !silent {
                let extra = res.syncedFromColab ? "（已从在线 Colab 同步）" : ""
                voiceStudioFeedback = "已刷新，共获取 \(res.voices.count) 个沙盒保存音色\(extra)"
                isVoiceStudioError = false
            }
        } catch {
            if !silent {
                voiceStudioFeedback = "刷新沙盒音色失败：\(error.localizedDescription)"
                isVoiceStudioError = true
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

    // MARK: - 音色工坊交互方法

    private func handlePickVoiceAudioFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        guard ["mp3", "wav", "m4a", "aac", "flac", "ogg", "mp4"].contains(ext) else {
            voiceStudioFeedback = "请选择 MP3 / WAV / M4A / FLAC 等常见音频文件"
            isVoiceStudioError = true
            return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("novelagy_picked_voice", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
            let data = try Data(contentsOf: url)
            try data.write(to: dest, options: .atomic)
            try? FileManager.default.removeItem(at: url)

            pickedVoiceURL = dest
            pickedVoiceFileName = url.lastPathComponent
            samplePlayer.loadLocalFile(url: dest, tag: "__picked_local__")
            pickedVoiceDuration = samplePlayer.duration
            cloneStartSecText = ""
            cloneEndSecText = ""
            voiceStudioFeedback = nil

            // 若音色 ID 为空，尝试按文件名生成一个干净建议 ID
            if cloneVoiceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let rawStem = url.deletingPathExtension().lastPathComponent
                let cleaned = rawStem.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
                if cleaned.count >= 2 {
                    cloneVoiceId = String(cleaned.prefix(32))
                }
            }
        } catch {
            voiceStudioFeedback = "读取本地音频失败：\(error.localizedDescription)"
            isVoiceStudioError = true
        }
    }

    private func triggerCloneVoice() {
        guard let localURL = pickedVoiceURL else { return }
        let vid = cloneVoiceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !vid.isEmpty else {
            voiceStudioFeedback = "请先输入自定义音色 ID"
            isVoiceStudioError = true
            return
        }
        let sVal = parsedDouble(cloneStartSecText)
        let eVal = parsedDouble(cloneEndSecText)
        if let sVal, let eVal, eVal <= sVal {
            voiceStudioFeedback = "结束秒数必须大于开始秒数"
            isVoiceStudioError = true
            return
        }

        samplePlayer.stop()
        isCloningVoice = true
        voiceStudioFeedback = nil
        Task {
            defer { isCloningVoice = false }
            do {
                let data = try Data(contentsOf: localURL)
                let res = try await connection.cloneCustomVoice(
                    voiceId: vid,
                    fileName: pickedVoiceFileName.isEmpty ? "voice.mp3" : pickedVoiceFileName,
                    data: data,
                    transcript: cloneTranscriptText,
                    startSec: sVal,
                    endSec: eVal
                )
                customVoices = res.voices
                selectedVoice = res.voice.voiceId
                cachedRemoteVoiceURLs.removeValue(forKey: res.voice.voiceId)
                cloneTranscriptText = res.voice.transcript
                voiceStudioFeedback = res.message
                isVoiceStudioError = false
                await refreshColabOnly()
            } catch {
                voiceStudioFeedback = "炼制音色失败：\(error.localizedDescription)"
                isVoiceStudioError = true
            }
        }
    }

    private func togglePlayRemoteVoice(_ voiceId: String) {
        let tag = "remote:\(voiceId)"
        if let cached = cachedRemoteVoiceURLs[voiceId], FileManager.default.fileExists(atPath: cached.path) {
            samplePlayer.togglePlayPause(url: cached, tag: tag)
            return
        }
        loadingSampleVoiceId = voiceId
        Task {
            defer { loadingSampleVoiceId = nil }
            do {
                let fileURL = try await connection.downloadCustomVoiceAudio(voiceId: voiceId)
                cachedRemoteVoiceURLs[voiceId] = fileURL
                samplePlayer.play(url: fileURL, tag: tag)
            } catch {
                voiceStudioFeedback = "加载音色试听失败：\(error.localizedDescription)"
                isVoiceStudioError = true
            }
        }
    }

    private func deleteCustomVoiceItem(_ voiceId: String) {
        if samplePlayer.activeTag == "remote:\(voiceId)" {
            samplePlayer.stop()
        }
        Task {
            do {
                customVoices = try await connection.deleteCustomVoice(voiceId: voiceId)
                cachedRemoteVoiceURLs.removeValue(forKey: voiceId)
                voiceStudioFeedback = "已删除音色「\(voiceId)」"
                isVoiceStudioError = false
                await refreshColabOnly()
            } catch {
                voiceStudioFeedback = "删除音色失败：\(error.localizedDescription)"
                isVoiceStudioError = true
            }
        }
    }
}

/// 独立封装的沙盒音色滚动容器：最大高度精确锁定为 5 个列表块高度，超出显示滚动条，
/// 并保持 UIScrollView 身份稳定，彻底避免点击「选用」或试听时列表跳回顶部。
private struct SandboxVoiceListScrollBox: View {
    let voices: [CustomVoiceItem]
    let selectedVoice: String
    let activeSampleTag: String?
    let isSamplePlaying: Bool
    let loadingSampleVoiceId: String?
    let palette: AntigravityPalette
    let onPlayToggle: (String) -> Void
    let onSelect: (String) -> Void
    let onDelete: (String) -> Void

    private static let rowHeight: CGFloat = 62
    private static let rowSpacing: CGFloat = 6
    private static let maxVisibleRows: Int = 5

    private var containerHeight: CGFloat {
        let visibleCount = min(max(1, voices.count), Self.maxVisibleRows)
        return CGFloat(visibleCount) * Self.rowHeight + CGFloat(max(0, visibleCount - 1)) * Self.rowSpacing
    }

    var body: some View {
        if voices.isEmpty {
            Text("未找到匹配的沙盒音色")
                .font(.caption)
                .foregroundColor(palette.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(palette.bgElevated)
                .clipShape(RoundedRectangle(cornerRadius: 9))
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: Self.rowSpacing) {
                    ForEach(voices) { v in
                        SandboxVoiceRowView(
                            voice: v,
                            isSelected: selectedVoice == v.voiceId,
                            isPlaying: activeSampleTag == "remote:\(v.voiceId)" && isSamplePlaying,
                            isLoading: loadingSampleVoiceId == v.voiceId,
                            palette: palette,
                            rowHeight: Self.rowHeight,
                            onPlayToggle: { onPlayToggle(v.voiceId) },
                            onSelect: { onSelect(v.voiceId) },
                            onDelete: { onDelete(v.voiceId) }
                        )
                        .id(v.voiceId)
                    }
                }
                .padding(.trailing, voices.count > Self.maxVisibleRows ? 4 : 0)
            }
            .scrollIndicators(voices.count > Self.maxVisibleRows ? .visible : .hidden)
            .scrollDisabled(voices.count <= Self.maxVisibleRows)
            .frame(height: containerHeight)
        }
    }
}

private struct SandboxVoiceRowView: View {
    let voice: CustomVoiceItem
    let isSelected: Bool
    let isPlaying: Bool
    let isLoading: Bool
    let palette: AntigravityPalette
    let rowHeight: CGFloat
    let onPlayToggle: () -> Void
    let onSelect: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onPlayToggle) {
                if isLoading {
                    ProgressView().scaleEffect(0.7).frame(width: 28, height: 28)
                } else {
                    Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.title3)
                        .foregroundColor(palette.accent)
                        .frame(width: 28, height: 28)
                }
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(voice.effectiveDisplayName)
                        .font(.caption.weight(.semibold))
                        .foregroundColor(palette.textPrimary)
                        .lineLimit(1)
                    Text(voice.sourceLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(palette.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(palette.accent.opacity(0.14))
                        .clipShape(Capsule())
                    Text(String(format: "%.1fs", voice.durationSec))
                        .font(.caption2.monospacedDigit())
                        .foregroundColor(palette.textSecondary)
                }
                if voice.effectiveDisplayName != voice.voiceId {
                    Text(voice.voiceId)
                        .font(.caption2.monospaced())
                        .foregroundColor(palette.textSecondary)
                        .lineLimit(1)
                } else if !voice.transcript.isEmpty {
                    Text(voice.transcript)
                        .font(.caption2)
                        .foregroundColor(palette.textSecondary)
                        .lineLimit(1)
                }
                if voice.effectiveDisplayName != voice.voiceId && !voice.transcript.isEmpty {
                    Text(voice.transcript)
                        .font(.caption2)
                        .foregroundColor(palette.textSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button(action: onSelect) {
                Text(isSelected ? "已选" : "选用")
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(isSelected ? .white : palette.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(isSelected ? palette.accent : palette.accent.opacity(0.14))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.caption)
                    .foregroundColor(palette.danger.opacity(0.85))
                    .padding(6)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .frame(height: rowHeight)
        .background(palette.bgElevated)
        .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}
