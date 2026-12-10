import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
private final class VoiceSampleAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var activeTag: String?
    @Published var isPlaying = false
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
            p.delegate = self; p.prepareToPlay()
            player = p; activeTag = tag; duration = max(0, p.duration)
        } catch { stop() }
    }

    func play(url: URL, tag: String, startAt: Double? = nil, stopAt: Double? = nil) {
        if activeTag != tag || player == nil { loadLocalFile(url: url, tag: tag) }
        guard let p = player else { return }
        if let startAt { p.currentTime = max(0, min(startAt, max(0, p.duration - 0.1))); currentTime = p.currentTime }
        stopAtTime = stopAt; p.play(); isPlaying = true; startTimer()
    }

    func togglePlayPause(url: URL, tag: String) {
        if activeTag == tag, let p = player {
            if p.isPlaying { p.pause(); isPlaying = false; timerTask?.cancel() }
            else { stopAtTime = nil; p.play(); isPlaying = true; startTimer() }
        } else { play(url: url, tag: tag) }
    }

    func seek(to time: Double) {
        guard let p = player else { return }
        let clamped = max(0, min(time, max(0, p.duration - 0.05)))
        p.currentTime = clamped; currentTime = clamped
    }

    func stop() {
        timerTask?.cancel(); timerTask = nil
        player?.stop(); player = nil
        isPlaying = false; currentTime = 0; duration = 0; activeTag = nil; stopAtTime = nil
    }

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self, let p = self.player else { break }
                self.currentTime = p.currentTime
                if let limit = self.stopAtTime, p.currentTime >= limit {
                    p.pause(); self.isPlaying = false; self.stopAtTime = nil; break
                }
                if !p.isPlaying { self.isPlaying = false; break }
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.isPlaying = false; self?.stopAtTime = nil; self?.currentTime = 0; self?.timerTask?.cancel()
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

    enum BatchScope: String, CaseIterable, Identifiable, Hashable {
        case currentOnly = "仅当前章", next10 = "后 10 章", next30 = "后 30 章", wholeBook = "整本书"
        var id: String { rawValue }
    }

    @StateObject private var colab = ColabControlModel()
    @StateObject private var samplePlayer = VoiceSampleAudioPlayer()

    @State private var readyChapters: [AudiobookChapterSummary] = []
    @State private var isLoadingStatus = false
    @State private var actionFeedback: String?
    @State private var isActionError = false

    @State private var selectedScope: BatchScope = .currentOnly
    @State private var selectedVoice = "mucheng"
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

    // 音色工坊状态
    @State private var customVoices: [CustomVoiceItem] = []
    @State private var isRefreshingVoices = false
    @State private var voiceSearchText = ""
    @State private var isVoicePickerPresented = false
    @State private var pickedVoiceURL: URL?
    @State private var pickedVoiceFileName = ""
    @State private var pickedVoiceDuration: Double = 0
    @State private var cloneVoiceId = ""
    @State private var cloneStartSecText = ""
    @State private var cloneEndSecText = ""
    @State private var cloneTranscriptText = ""
    @State private var isCloningVoice = false
    @State private var voiceStudioFeedback: String?
    @State private var isVoiceStudioError = false
    @State private var loadingSampleVoiceId: String?
    @State private var cachedRemoteVoiceURLs: [String: URL] = [:]

    private var activeJob: AudiobookJobProgress? {
        guard let j = connection.activeAudiobookJob, j.projectId == connection.selectedProjectId else { return nil }
        return j
    }

    var body: some View {
        let p = theme.palette
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    colabSection(p: p)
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
                ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await reloadAll() } } label: { Image(systemName: "arrow.clockwise") }.disabled(isLoadingStatus)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
                }
            }
            .task { await reloadAll() }
            .task(id: colab.status?.powerState) {
                guard colab.status?.powerState == "starting" else { return }
                while !Task.isCancelled && colab.status?.powerState == "starting" {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { break }
                    await refreshColabOnly()
                }
            }
            .sheet(isPresented: $isImporterPresented) { BookDocumentPicker { handleUploadAudioFile($0) } }
            .sheet(isPresented: $isVoicePickerPresented) { BookDocumentPicker { handlePickVoiceAudioFile($0) } }
            .onDisappear { samplePlayer.stop() }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }

    // MARK: - 1. Colab GPU 控制卡片（复用共享 ColabStatusCardView + 折叠连接配置）

    @ViewBuilder
    private func colabSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ColabStatusCardView(model: colab, connection: connection, palette: p, compact: false)

            DisclosureGroup(isExpanded: $isConfigExpanded) {
                VStack(alignment: .leading, spacing: 10) {
                    configField("Drama 3 公网地址", text: $cfgTtsBaseUrl, placeholder: "https://claude.lunemys5.org/tts", p: p)
                    configField("Drama 3 API Key（留空保持不变）", text: $cfgTtsApiKey, placeholder: colab.status?.config.apiKeyMasked ?? "输入 api_key", p: p)
                    configField("默认音色名", text: $cfgDefaultVoice, placeholder: "mucheng", p: p)
                    configField("Colab 笔记本链接", text: $cfgNotebookUrl, placeholder: "https://colab.research.google.com/drive/...", p: p)
                    Button("保存 Colab 配置到沙盒", action: saveColabConfig)
                        .font(.caption.weight(.semibold)).foregroundColor(.white)
                        .frame(maxWidth: .infinity).frame(height: 36).background(p.accent).clipShape(RoundedRectangle(cornerRadius: 8))
                }.padding(.top, 8)
            } label: {
                Text("配置 Colab 笔记本与 Drama 3 接口").font(.caption).foregroundColor(p.textSecondary)
            }
            .surfaceCard(p, radius: 12, padding: 12)
        }
    }

    // MARK: - 2. 一键批量离线配音工坊卡片

    @ViewBuilder
    private func batchGenerationCard(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("批量生成离线配音（跑完离线逐句高亮跟读）", systemImage: "waveform.badge.plus")
                .font(.subheadline.weight(.semibold)).foregroundColor(p.textPrimary)

            SegmentedPillBar(items: BatchScope.allCases, selection: $selectedScope, title: \.rawValue, palette: p)

            VStack(alignment: .leading, spacing: 6) {
                Text("配音音色").font(.caption).foregroundColor(p.textSecondary)
                TextField("例如 mucheng", text: $selectedVoice)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().foregroundColor(p.textPrimary).elevatedField(p, radius: 8)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(mergedQuickVoices(), id: \.self) { v in
                            let chosen = selectedVoice == v
                            Button { selectedVoice = v } label: {
                                Text(v).font(.caption2.weight(chosen ? .semibold : .regular))
                                    .foregroundColor(chosen ? .white : p.textSecondary)
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(chosen ? p.accent : p.bgElevated).clipShape(Capsule())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }

            Toggle("Colab 离线时自动远程开机", isOn: $autoStartColab).font(.caption).foregroundColor(p.textPrimary).tint(p.accent)
            Toggle("全部配音完成后自动关闭 Colab 省额度", isOn: $autoShutdownColab).font(.caption).foregroundColor(p.textPrimary).tint(p.accent)
            Toggle("覆盖重新生成已有配音的章节", isOn: $overwriteExisting).font(.caption).foregroundColor(p.textSecondary).tint(p.accent)

            if let job = activeJob {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(job.message.isEmpty ? "任务状态：\(job.status)" : job.message)
                            .font(.caption.weight(.medium)).foregroundColor(job.status == "failed" ? p.danger : p.textPrimary)
                        Spacer()
                        Text("\(job.completedChapters)/\(max(1, job.totalChapters)) 章").font(.caption2.monospacedDigit()).foregroundColor(p.textSecondary)
                    }
                    if job.isRunning {
                        ProgressView(value: Double(job.completedChapters), total: Double(max(1, job.totalChapters))).tint(p.accent)
                        if job.currentTotalSegments > 0 {
                            Text("当前章进度：\(job.currentSegment) / \(job.currentTotalSegments) 句（手机锁屏/关机不中断）")
                                .font(.caption2).foregroundColor(p.textSecondary)
                        }
                    }
                }.elevatedField(p)
            }

            if let actionFeedback { Text(actionFeedback).font(.caption).foregroundColor(isActionError ? p.danger : .green) }

            if activeJob?.isRunning == true {
                Button(action: cancelBatchJob) {
                    Label("取消配音任务", systemImage: "stop.circle.fill").font(.subheadline.weight(.semibold)).foregroundColor(.white)
                        .frame(maxWidth: .infinity).frame(height: 42).background(p.danger).clipShape(RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain)
            } else {
                Button(action: startBatchJob) {
                    Label("开始离线配音（\(selectedScope.rawValue)）", systemImage: "sparkles.tv").font(.subheadline.weight(.semibold)).foregroundColor(.white)
                        .frame(maxWidth: .infinity).frame(height: 42).background(p.accent).clipShape(RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain)
            }
        }.surfaceCard(p)
    }

    // MARK: - 3. 音色工坊（上传 MP3 自动炼音色 + 起止打点 + 刷新 + 最大 5 块滚动列表防回顶）

    @ViewBuilder
    private func voiceCloningStudioCard(p: AntigravityPalette) -> some View {
        let filteredVoices: [CustomVoiceItem] = {
            let q = voiceSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !q.isEmpty else { return customVoices }
            return customVoices.filter {
                $0.voiceId.lowercased().contains(q) || $0.effectiveDisplayName.lowercased().contains(q) || $0.sourceLabel.contains(q)
            }
        }()
        let canClone = pickedVoiceURL != nil && !cloneVoiceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isCloningVoice

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("音色工坊（上传 MP3 自动炼音色）", systemImage: "waveform.and.mic").font(.subheadline.weight(.semibold)).foregroundColor(p.textPrimary)
                Spacer()
                Text("已存 \(customVoices.count) 个").font(.caption).foregroundColor(p.accent)
                Button { Task { await refreshSandboxVoices(syncFromColab: true) } } label: {
                    HStack(spacing: 4) {
                        if isRefreshingVoices { ProgressView().scaleEffect(0.65) } else { Image(systemName: "arrow.clockwise").font(.caption2.weight(.semibold)) }
                        Text("刷新").font(.caption2.weight(.semibold))
                    }
                    .foregroundColor(p.accent).padding(.horizontal, 8).padding(.vertical, 4)
                    .background(p.accent.opacity(0.14)).clipShape(Capsule())
                }.buttonStyle(.plain).disabled(isRefreshingVoices)
            }

            Button { isVoicePickerPresented = true } label: {
                HStack(spacing: 8) {
                    Image(systemName: pickedVoiceURL == nil ? "doc.badge.plus" : "music.note")
                    Text(pickedVoiceURL == nil ? "选择参考音频（MP3 / WAV / M4A）" : pickedVoiceFileName).font(.caption.weight(.semibold)).lineLimit(1)
                    Spacer()
                    if pickedVoiceDuration > 0 { Text(formatSeconds(pickedVoiceDuration)).font(.caption2.monospacedDigit()).foregroundColor(p.textSecondary) }
                }.foregroundColor(p.textPrimary).elevatedField(p)
            }.buttonStyle(.plain)

            if let localURL = pickedVoiceURL {
                let isLocal = samplePlayer.activeTag == "__picked_local__"
                let totalDur = max(0.1, isLocal && samplePlayer.duration > 0 ? samplePlayer.duration : pickedVoiceDuration)
                let curPos = isLocal ? samplePlayer.currentTime : 0
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Button { samplePlayer.togglePlayPause(url: localURL, tag: "__picked_local__") } label: {
                            Image(systemName: (isLocal && samplePlayer.isPlaying) ? "pause.circle.fill" : "play.circle.fill").font(.title2).foregroundColor(p.accent)
                        }.buttonStyle(.plain)
                        Slider(value: Binding(get: { curPos }, set: {
                            if !isLocal { samplePlayer.loadLocalFile(url: localURL, tag: "__picked_local__") }
                            samplePlayer.seek(to: $0)
                        }), in: 0...totalDur).tint(p.accent)
                        Text("\(formatSeconds(curPos)) / \(formatSeconds(totalDur))").font(.caption2.monospacedDigit()).foregroundColor(p.textSecondary)
                    }
                    HStack(spacing: 8) {
                        Button("当前设为起点") { cloneStartSecText = String(format: "%.1f", curPos) }
                            .font(.caption2.weight(.medium)).foregroundColor(p.textPrimary)
                            .padding(.horizontal, 10).padding(.vertical, 5).background(p.bgSurface).clipShape(Capsule()).buttonStyle(.plain)
                        Button("当前设为终点") { cloneEndSecText = String(format: "%.1f", curPos) }
                            .font(.caption2.weight(.medium)).foregroundColor(p.textPrimary)
                            .padding(.horizontal, 10).padding(.vertical, 5).background(p.bgSurface).clipShape(Capsule()).buttonStyle(.plain)
                        Spacer()
                        if let sVal = parsedDouble(cloneStartSecText) {
                            Button { samplePlayer.play(url: localURL, tag: "__picked_local__", startAt: sVal, stopAt: parsedDouble(cloneEndSecText) ?? min(totalDur, sVal + 18.0)) } label: {
                                Label("试听区间", systemImage: "ear").font(.caption2.weight(.semibold)).foregroundColor(p.accent)
                            }.buttonStyle(.plain)
                        }
                    }
                }.elevatedField(p)
            }

            VStack(alignment: .leading, spacing: 8) {
                configField("自定义音色 ID（英文/数字/下划线，例如 fangyuan）", text: $cloneVoiceId, placeholder: "输入音色 ID", p: p)
                HStack(spacing: 10) {
                    configField("开始秒（可选）", text: $cloneStartSecText, placeholder: "留空自动去静音", numeric: true, p: p)
                    configField("结束秒（可选，最长 22 秒）", text: $cloneEndSecText, placeholder: "默认截 18 秒", numeric: true, p: p)
                }
                configField("参考台词（可选，留空由沙盒离线自动识别）", text: $cloneTranscriptText, placeholder: "留空自动转写，也可手动输入原话", p: p)
            }

            if let voiceStudioFeedback { Text(voiceStudioFeedback).font(.caption).foregroundColor(isVoiceStudioError ? p.danger : .green) }

            Button(action: triggerCloneVoice) {
                HStack(spacing: 6) {
                    if isCloningVoice { ProgressView().scaleEffect(0.75).tint(.white) } else { Image(systemName: "wand.and.stars") }
                    Text(isCloningVoice ? "正在提纯音频并自动转写炼制中..." : "上传并自动炼制音色").font(.subheadline.weight(.semibold))
                }
                .foregroundColor(.white).frame(maxWidth: .infinity).frame(height: 40)
                .background(canClone ? p.accent : p.accent.opacity(0.45)).clipShape(RoundedRectangle(cornerRadius: 10))
            }.buttonStyle(.plain).disabled(!canClone)

            if !customVoices.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("沙盒已保存音色（共 \(customVoices.count) 个 · 点击可试听原声）").font(.caption2).foregroundColor(p.textSecondary)
                        Spacer()
                        if filteredVoices.count > 5 { Text("上下滑动查看更多").font(.system(size: 10)).foregroundColor(p.textSecondary.opacity(0.8)) }
                    }
                    if customVoices.count > 5 {
                        SearchFieldBar(text: $voiceSearchText, placeholder: "搜索音色名 / ID / 分类（如 内置 / 自建）", palette: p)
                    }
                    SandboxVoiceListScrollBox(
                        voices: filteredVoices, selectedVoice: selectedVoice,
                        activeSampleTag: samplePlayer.activeTag, isSamplePlaying: samplePlayer.isPlaying,
                        loadingSampleVoiceId: loadingSampleVoiceId, palette: p,
                        onPlayToggle: togglePlayRemoteVoice,
                        onSelect: { selectedVoice = $0 },
                        onDelete: deleteCustomVoiceItem
                    )
                }
            }
        }.surfaceCard(p)
    }

    // MARK: - 4. 手动上传离线配音包 & 已就绪章节卡片

    @ViewBuilder
    private func offlineLibraryAndUploadCard(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("本书离线配音库", systemImage: "headphones.circle").font(.subheadline.weight(.semibold)).foregroundColor(p.textPrimary)
                Spacer()
                Text("已就绪 \(readyChapters.count) / \(connection.chapters.count) 章").font(.caption).foregroundColor(p.accent)
            }
            HStack(spacing: 10) {
                Button { isImporterPresented = true } label: {
                    HStack(spacing: 6) {
                        if isUploadingAudio { ProgressView().scaleEffect(0.75) } else { Image(systemName: "square.and.arrow.up") }
                        Text(isUploadingAudio ? "上传中..." : "上传单章 MP3 / 整本 ZIP").font(.caption.weight(.semibold))
                    }
                    .foregroundColor(p.textPrimary).frame(maxWidth: .infinity).frame(height: 40)
                    .background(p.bgElevated).clipShape(RoundedRectangle(cornerRadius: 10))
                }.buttonStyle(.plain).disabled(isUploadingAudio)

                if let curId = currentChapterId, connection.readyAudiobookChapterIds.contains(curId) {
                    Button {
                        tts.config.mode = .offlineAudiobook; dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onPlayOfflineCurrentChapter() }
                    } label: {
                        Label("离线听本章", systemImage: "play.fill").font(.caption.weight(.semibold)).foregroundColor(.white)
                            .padding(.horizontal, 14).frame(height: 40).background(Color.green).clipShape(RoundedRectangle(cornerRadius: 10))
                    }.buttonStyle(.plain)
                }
            }

            if !readyChapters.isEmpty {
                VStack(spacing: 6) {
                    ForEach(readyChapters.prefix(15)) { item in
                        HStack {
                            Image(systemName: "headphones").font(.caption).foregroundColor(p.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.chapterTitle.isEmpty ? item.chapterId : item.chapterTitle).font(.caption.weight(.medium)).foregroundColor(p.textPrimary).lineLimit(1)
                                Text("\(item.voice) · \(formatSeconds(Double(item.durationMs) / 1000.0)) · \(item.sizeBytes / 1024) KB").font(.caption2).foregroundColor(p.textSecondary)
                            }
                            Spacer()
                        }.elevatedField(p, radius: 8)
                    }
                }
            } else {
                Text("暂无已生成的离线配音。可直接点上方「开始离线配音」，或从文件上传已配好的 MP3 / ZIP 包。")
                    .font(.caption2).foregroundColor(p.textSecondary)
            }
        }.surfaceCard(p)
    }

    // MARK: - 辅助方法与交互动作

    @ViewBuilder
    private func configField(_ title: String, text: Binding<String>, placeholder: String, numeric: Bool = false, p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption2).foregroundColor(p.textSecondary)
            TextField(placeholder, text: text)
                .keyboardType(numeric ? .decimalPad : .default)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.caption).foregroundColor(p.textPrimary).elevatedField(p, radius: 8)
        }
    }

    private func formatSeconds(_ sec: Double) -> String {
        let t = max(0, Int(sec.rounded(.down)))
        return String(format: "%d:%02d", t / 60, t % 60)
    }

    private func parsedDouble(_ text: String) -> Double? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : Double(s)
    }

    private func mergedQuickVoices() -> [String] {
        var seen = Set<String>()
        return ((colab.status?.voices ?? []) + customVoices.map(\.voiceId) + ["mucheng", "mucheng_drama"]).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private func reloadAll() async {
        isLoadingStatus = true; defer { isLoadingStatus = false }
        await refreshColabOnly()
        await refreshSandboxVoices(syncFromColab: false, silent: true)
        if let pid = connection.selectedProjectId, let ab = try? await connection.fetchAudiobookStatus(projectId: pid) {
            readyChapters = ab.readyChapters
        }
    }

    private func refreshColabOnly() async {
        await colab.refresh(using: connection)
        if let st = colab.status, cfgNotebookUrl.isEmpty {
            cfgNotebookUrl = st.config.notebookUrl; cfgTtsBaseUrl = st.config.ttsBaseUrl
            cfgDefaultVoice = st.config.defaultVoice; selectedVoice = st.config.defaultVoice
        }
    }

    private func refreshSandboxVoices(syncFromColab: Bool, silent: Bool = false) async {
        isRefreshingVoices = true; defer { isRefreshingVoices = false }
        do {
            let res = try await connection.fetchCustomVoices(sync: syncFromColab)
            customVoices = res.voices
            if !silent {
                voiceStudioFeedback = "已刷新，共获取 \(res.voices.count) 个沙盒保存音色\(res.syncedFromColab ? "（已从在线 Colab 同步）" : "")"
                isVoiceStudioError = false
            }
        } catch {
            if !silent { voiceStudioFeedback = "刷新沙盒音色失败：\(error.localizedDescription)"; isVoiceStudioError = true }
        }
    }

    private func saveColabConfig() {
        Task {
            do {
                colab.status = try await connection.updateColabConfig(
                    notebookUrl: cfgNotebookUrl, ttsBaseUrl: cfgTtsBaseUrl,
                    ttsApiKey: cfgTtsApiKey.isEmpty ? nil : cfgTtsApiKey, defaultVoice: cfgDefaultVoice, keepBrowserAlive: true
                )
                cfgTtsApiKey = ""; actionFeedback = "已保存 Colab 配置到沙盒"; isActionError = false
            } catch { actionFeedback = "保存失败：\(error.localizedDescription)"; isActionError = true }
        }
    }

    private func startBatchJob() {
        guard let pid = connection.selectedProjectId else { return }
        let allIds = connection.chapters.map(\.id)
        let start = max(0, min(currentChapterIndex, max(0, allIds.count - 1)))
        let targetIds: [String]? = switch selectedScope {
        case .currentOnly: currentChapterId.map { [$0] } ?? allIds.first.map { [$0] }
        case .next10: Array(allIds[start..<min(allIds.count, start + 10)])
        case .next30: Array(allIds[start..<min(allIds.count, start + 30)])
        case .wholeBook: nil
        }
        Task {
            do {
                _ = try await connection.startAudiobookGeneration(
                    projectId: pid, chapterIds: targetIds, voice: selectedVoice.trimmingCharacters(in: .whitespacesAndNewlines),
                    speed: tts.config.speed, overwrite: overwriteExisting, autoStartColab: autoStartColab, autoShutdownColab: autoShutdownColab
                )
                actionFeedback = "后台配音任务已启动，可随时锁屏或切回阅读"; isActionError = false
            } catch { actionFeedback = "启动失败：\(error.localizedDescription)"; isActionError = true }
        }
    }

    private func cancelBatchJob() {
        guard let pid = connection.selectedProjectId else { return }
        Task { try? await connection.cancelAudiobookGeneration(projectId: pid) }
    }

    private func handleUploadAudioFile(_ url: URL) {
        guard let pid = connection.selectedProjectId else { return }
        let ext = url.pathExtension.lowercased()
        guard ["mp3", "m4a", "wav", "zip"].contains(ext) else {
            actionFeedback = "仅支持上传 .mp3 / .m4a / .wav 单章音频或 .zip 离线配音包"; isActionError = true; return
        }
        isUploadingAudio = true; actionFeedback = nil
        Task {
            defer { isUploadingAudio = false }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                try? FileManager.default.removeItem(at: url)
                let count = try await connection.importAudiobookFile(
                    projectId: pid, chapterId: ext == "zip" ? nil : currentChapterId,
                    fileName: url.lastPathComponent, data: data, voice: selectedVoice.isEmpty ? "imported" : selectedVoice
                )
                actionFeedback = "成功导入 \(count) 章离线配音，可直接带文字跟随离线收听！"; isActionError = false
                if let ab = try? await connection.fetchAudiobookStatus(projectId: pid) { readyChapters = ab.readyChapters }
            } catch { actionFeedback = "上传导入失败：\(error.localizedDescription)"; isActionError = true }
        }
    }

    private func handlePickVoiceAudioFile(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        guard ["mp3", "wav", "m4a", "aac", "flac", "ogg", "mp4"].contains(ext) else {
            voiceStudioFeedback = "请选择 MP3 / WAV / M4A / FLAC 等常见音频文件"; isVoiceStudioError = true; return
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("novelagy_picked_voice", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
            try Data(contentsOf: url).write(to: dest, options: .atomic)
            try? FileManager.default.removeItem(at: url)

            pickedVoiceURL = dest; pickedVoiceFileName = url.lastPathComponent
            samplePlayer.loadLocalFile(url: dest, tag: "__picked_local__")
            pickedVoiceDuration = samplePlayer.duration
            cloneStartSecText = ""; cloneEndSecText = ""; voiceStudioFeedback = nil

            if cloneVoiceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let cleaned = url.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
                if cleaned.count >= 2 { cloneVoiceId = String(cleaned.prefix(32)) }
            }
        } catch { voiceStudioFeedback = "读取本地音频失败：\(error.localizedDescription)"; isVoiceStudioError = true }
    }

    private func triggerCloneVoice() {
        guard let localURL = pickedVoiceURL else { return }
        let vid = cloneVoiceId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !vid.isEmpty else { voiceStudioFeedback = "请先输入自定义音色 ID"; isVoiceStudioError = true; return }
        let sVal = parsedDouble(cloneStartSecText), eVal = parsedDouble(cloneEndSecText)
        if let sVal, let eVal, eVal <= sVal { voiceStudioFeedback = "结束秒数必须大于开始秒数"; isVoiceStudioError = true; return }

        samplePlayer.stop(); isCloningVoice = true; voiceStudioFeedback = nil
        Task {
            defer { isCloningVoice = false }
            do {
                let res = try await connection.cloneCustomVoice(
                    voiceId: vid, fileName: pickedVoiceFileName.isEmpty ? "voice.mp3" : pickedVoiceFileName,
                    data: try Data(contentsOf: localURL), transcript: cloneTranscriptText, startSec: sVal, endSec: eVal
                )
                customVoices = res.voices; selectedVoice = res.voice.voiceId
                cachedRemoteVoiceURLs.removeValue(forKey: res.voice.voiceId)
                cloneTranscriptText = res.voice.transcript
                voiceStudioFeedback = res.message; isVoiceStudioError = false
                await refreshColabOnly()
            } catch { voiceStudioFeedback = "炼制音色失败：\(error.localizedDescription)"; isVoiceStudioError = true }
        }
    }

    private func togglePlayRemoteVoice(_ voiceId: String) {
        let tag = "remote:\(voiceId)"
        if let cached = cachedRemoteVoiceURLs[voiceId], FileManager.default.fileExists(atPath: cached.path) {
            samplePlayer.togglePlayPause(url: cached, tag: tag); return
        }
        loadingSampleVoiceId = voiceId
        Task {
            defer { loadingSampleVoiceId = nil }
            do {
                let url = try await connection.downloadCustomVoiceAudio(voiceId: voiceId)
                cachedRemoteVoiceURLs[voiceId] = url
                samplePlayer.play(url: url, tag: tag)
            } catch { voiceStudioFeedback = "加载音色试听失败：\(error.localizedDescription)"; isVoiceStudioError = true }
        }
    }

    private func deleteCustomVoiceItem(_ voiceId: String) {
        if samplePlayer.activeTag == "remote:\(voiceId)" { samplePlayer.stop() }
        Task {
            do {
                customVoices = try await connection.deleteCustomVoice(voiceId: voiceId)
                cachedRemoteVoiceURLs.removeValue(forKey: voiceId)
                voiceStudioFeedback = "已删除音色「\(voiceId)」"; isVoiceStudioError = false
                await refreshColabOnly()
            } catch { voiceStudioFeedback = "删除音色失败：\(error.localizedDescription)"; isVoiceStudioError = true }
        }
    }
}

/// 独立沙盒音色滚动容器：最大高度锁定为 5 块高度，超出显示滚动条，保持 UIScrollView 身份稳定防点击选用回顶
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
    private static let maxVisibleRows = 5

    private var containerHeight: CGFloat {
        let n = min(max(1, voices.count), Self.maxVisibleRows)
        return CGFloat(n) * Self.rowHeight + CGFloat(max(0, n - 1)) * Self.rowSpacing
    }

    var body: some View {
        if voices.isEmpty {
            Text("未找到匹配的沙盒音色").font(.caption).foregroundColor(palette.textSecondary)
                .frame(maxWidth: .infinity, minHeight: 48).background(palette.bgElevated).clipShape(RoundedRectangle(cornerRadius: 9))
        } else {
            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(spacing: Self.rowSpacing) {
                    ForEach(voices) { v in
                        SandboxVoiceRowView(
                            voice: v, isSelected: selectedVoice == v.voiceId,
                            isPlaying: activeSampleTag == "remote:\(v.voiceId)" && isSamplePlaying,
                            isLoading: loadingSampleVoiceId == v.voiceId, palette: palette, rowHeight: Self.rowHeight,
                            onPlayToggle: { onPlayToggle(v.voiceId) }, onSelect: { onSelect(v.voiceId) }, onDelete: { onDelete(v.voiceId) }
                        ).id(v.voiceId)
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
    let isSelected, isPlaying, isLoading: Bool
    let palette: AntigravityPalette
    let rowHeight: CGFloat
    let onPlayToggle, onSelect, onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onPlayToggle) {
                if isLoading { ProgressView().scaleEffect(0.7).frame(width: 28, height: 28) }
                else { Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.title3).foregroundColor(palette.accent).frame(width: 28, height: 28) }
            }.buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(voice.effectiveDisplayName).font(.caption.weight(.semibold)).foregroundColor(palette.textPrimary).lineLimit(1)
                    Text(voice.sourceLabel).font(.system(size: 10, weight: .medium)).foregroundColor(palette.accent)
                        .padding(.horizontal, 5).padding(.vertical, 1).background(palette.accent.opacity(0.14)).clipShape(Capsule())
                    Text(String(format: "%.1fs", voice.durationSec)).font(.caption2.monospacedDigit()).foregroundColor(palette.textSecondary)
                }
                if voice.effectiveDisplayName != voice.voiceId {
                    Text(voice.voiceId).font(.caption2.monospaced()).foregroundColor(palette.textSecondary).lineLimit(1)
                }
                if !voice.transcript.isEmpty {
                    Text(voice.transcript).font(.caption2).foregroundColor(palette.textSecondary).lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button(action: onSelect) {
                Text(isSelected ? "已选" : "选用").font(.caption2.weight(.semibold))
                    .foregroundColor(isSelected ? .white : palette.accent)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(isSelected ? palette.accent : palette.accent.opacity(0.14)).clipShape(Capsule())
            }.buttonStyle(.plain)

            Button(action: onDelete) {
                Image(systemName: "trash").font(.caption).foregroundColor(palette.danger.opacity(0.85)).padding(6)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 10).frame(height: rowHeight)
        .background(palette.bgElevated).clipShape(RoundedRectangle(cornerRadius: 9))
    }
}
