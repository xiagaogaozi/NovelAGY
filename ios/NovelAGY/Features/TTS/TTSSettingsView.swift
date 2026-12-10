import AVFoundation
import SwiftUI

struct TTSSettingsView: View {
    @EnvironmentObject var connection: ConnectionManager
    @EnvironmentObject var tts: SpeechTTSManager
    @EnvironmentObject var theme: ThemeManager
    @Environment(\.dismiss) private var dismiss

    var currentChapterId: String? = nil
    var onPlayOfflineChapter: ((String) -> Void)? = nil
    var onOpenAudiobookConsole: (() -> Void)? = nil

    @State private var officialKeyInput: String = ""
    @State private var selfHostedKeyInput: String = ""
    @State private var newPresetName: String = ""
    @State private var newPresetRefId: String = ""

    @State private var isTesting = false
    @State private var isLoadingVoices = false
    @State private var isLoadingOfflineList = false
    @State private var offlineChapters: [AudiobookChapterSummary] = []
    @State private var statusText: String?
    @State private var isError = false
    @State private var systemVoices: [SpeechTTSManager.SystemVoiceOption] = []
    @State private var isLoadingSystemVoices = false

    var body: some View {
        let p = theme.palette
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    modePickerSection(p: p)

                    if tts.config.mode == .systemOffline {
                        systemVoiceSection(p: p)
                    } else if tts.config.mode == .fishOfficial {
                        fishOfficialSection(p: p)
                        fishVoicePresetsSection(p: p)
                    } else if tts.config.mode == .fishSelfHosted {
                        fishSelfHostedSection(p: p)
                        fishVoicePresetsSection(p: p)
                    } else {
                        offlineAudiobookSection(p: p)
                    }

                    prosodySection(p: p)

                    if let statusText {
                        Text(statusText)
                            .font(.caption)
                            .foregroundColor(isError ? p.danger : .green)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(p.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    if tts.config.mode != .offlineAudiobook {
                        testSpeakButton(p: p)
                    }
                }
                .padding(18)
            }
            .background(p.bgCanvas.ignoresSafeArea())
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("朗读引擎配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起键盘") {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    }
                }
            }
            .onAppear {
                officialKeyInput = tts.officialAPIKey
                selfHostedKeyInput = tts.selfHostedAPIKey
                offlineChapters = connection.readyAudiobookChapters
            }
            .task {
                if systemVoices.isEmpty {
                    isLoadingSystemVoices = true
                    systemVoices = await SpeechTTSManager.loadChineseSystemVoicesAsync()
                    isLoadingSystemVoices = false
                }
                await refreshOfflineAudiobooks()
            }
            .onChange(of: tts.config.mode) { newMode in
                if newMode == .offlineAudiobook {
                    Task { await refreshOfflineAudiobooks() }
                }
            }
        }
        .preferredColorScheme(theme.preferredColorScheme)
    }

    @ViewBuilder
    private func modePickerSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("朗读引擎模式")
                .font(.caption.weight(.semibold))
                .foregroundColor(p.textSecondary)

            HStack(spacing: 4) {
                ForEach(TTSProviderMode.allCases) { mode in
                    let active = (tts.config.mode == mode)
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            tts.config.mode = mode
                            statusText = nil
                            newPresetName = ""
                            newPresetRefId = ""
                        }
                    } label: {
                        Text(mode.displayName)
                            .font(.caption.weight(active ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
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
        }
    }

    @ViewBuilder
    private func systemVoiceSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("系统中文发音人（离线免费，无需配置 Key）")
                .font(.caption.weight(.semibold))
                .foregroundColor(p.textSecondary)

            VStack(spacing: 6) {
                systemVoiceRow(identifier: "", title: "系统默认中文语音", subtitle: "自动跟随 iOS 语音设置", p: p)
                if isLoadingSystemVoices {
                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.75)
                        Text("正在加载系统中文发音人...")
                            .font(.caption)
                            .foregroundColor(p.textSecondary)
                    }
                    .padding(.vertical, 8)
                } else {
                    ForEach(systemVoices.prefix(12)) { voice in
                        systemVoiceRow(
                            identifier: voice.id,
                            title: "\(voice.name)\(voice.qualityTag)",
                            subtitle: voice.language,
                            p: p
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func systemVoiceRow(identifier: String, title: String, subtitle: String, p: AntigravityPalette) -> some View {
        let selected = (tts.config.systemVoiceIdentifier == identifier)
        Button {
            tts.config.systemVoiceIdentifier = identifier
        } label: {
            HStack {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(selected ? p.accent : p.textSecondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline)
                        .foregroundColor(p.textPrimary)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundColor(p.textSecondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(p.bgElevated)
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func fishOfficialSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            labeledField(title: "Fish Studio API 地址", p: p) {
                TextField("https://api.fish.audio", text: $tts.config.officialBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }

            labeledField(title: "API Key（安全存储于系统钥匙串）", p: p) {
                SecureField("填写 Fish Studio API Key", text: $officialKeyInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: officialKeyInput) { val in
                        tts.officialAPIKey = val
                    }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("模型（model Header）")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(p.textSecondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(TTSConfig.defaultModels, id: \.self) { m in
                            let selected = (tts.config.officialModel == m)
                            Button {
                                tts.config.officialModel = m
                            } label: {
                                Text(m)
                                    .font(.caption.weight(selected ? .semibold : .regular))
                                    .foregroundColor(selected ? .white : p.textSecondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(selected ? p.accent : p.bgElevated)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func fishSelfHostedSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            labeledField(title: "自建 / 中转服务地址（自动拼接 /v1/tts）", p: p) {
                TextField("例如 http://192.168.1.50:8080", text: $tts.config.selfHostedBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
            }

            labeledField(title: "访问密钥 API Key（可选）", p: p) {
                SecureField("若自建服务无鉴权可留空", text: $selfHostedKeyInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: selfHostedKeyInput) { val in
                        tts.selfHostedAPIKey = val
                    }
            }
        }
    }

    @ViewBuilder
    private func fishVoicePresetsSection(p: AntigravityPalette) -> some View {
        let isSelfHosted = (tts.config.mode == .fishSelfHosted)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(isSelfHosted ? "自建接口音色 ID（reference_id）" : "Fish 官方音色 ID（reference_id）")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(p.textSecondary)
                Spacer()
                if !isSelfHosted {
                    Button {
                        loadOfficialVoices()
                    } label: {
                        HStack(spacing: 4) {
                            if isLoadingVoices { ProgressView().scaleEffect(0.7) }
                            Text("同步官方音色列表")
                                .font(.caption.weight(.medium))
                                .foregroundColor(p.accent)
                        }
                    }
                    .disabled(isLoadingVoices)
                }
            }

            TextField(
                isSelfHosted ? "例如 mucheng / mucheng_drama（留空使用默认）" : "32 位官方音色 ID（可留空使用默认音色）",
                text: $tts.config.activeReferenceId
            )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(p.bgElevated)
                .foregroundColor(p.textPrimary)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 8) {
                TextField("预设名", text: $newPresetName)
                    .padding(10)
                    .background(p.bgElevated)
                    .foregroundColor(p.textPrimary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .frame(width: 96)
                TextField(isSelfHosted ? "自建音色 ID" : "官方 reference_id", text: $newPresetRefId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(10)
                    .background(p.bgElevated)
                    .foregroundColor(p.textPrimary)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Button("保存") {
                    let name = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let ref = newPresetRefId.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, !ref.isEmpty else { return }
                    let modelTag = isSelfHosted ? "self-hosted" : tts.config.officialModel
                    tts.config.activePresets.insert(TTSVoicePreset(name: name, referenceId: ref, model: modelTag), at: 0)
                    tts.config.activeReferenceId = ref
                    newPresetName = ""
                    newPresetRefId = ""
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(p.accent)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            if !tts.config.activePresets.isEmpty {
                VStack(spacing: 6) {
                    ForEach(tts.config.activePresets) { preset in
                        let selected = (tts.config.activeReferenceId == preset.referenceId)
                        HStack {
                            Button {
                                tts.config.activeReferenceId = preset.referenceId
                            } label: {
                                HStack {
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .foregroundColor(selected ? p.accent : p.textSecondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(preset.name)
                                            .font(.subheadline)
                                            .foregroundColor(p.textPrimary)
                                        Text(preset.referenceId)
                                            .font(.caption2)
                                            .foregroundColor(p.textSecondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                            }
                            .buttonStyle(.plain)

                            Button {
                                tts.config.activePresets.removeAll { $0.id == preset.id }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundColor(p.textSecondary)
                                    .padding(6)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(p.bgElevated)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func offlineAudiobookSection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("已生成的离线配音章节")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(p.textSecondary)
                    Text("切换到此模式后，开始朗读将直接使用已生成的离线配音逐句跟读")
                        .font(.caption2)
                        .foregroundColor(p.textSecondary.opacity(0.85))
                }
                Spacer()
                Button {
                    Task { await refreshOfflineAudiobooks(showFeedback: true) }
                } label: {
                    HStack(spacing: 4) {
                        if isLoadingOfflineList {
                            ProgressView().scaleEffect(0.7)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.caption)
                        }
                        Text("刷新")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundColor(p.accent)
                }
                .disabled(isLoadingOfflineList)
            }

            if let pid = connection.selectedProjectId {
                HStack {
                    Text("当前书籍：\(pid)")
                        .font(.caption2)
                        .foregroundColor(p.textSecondary)
                    Spacer()
                    Text("已就绪 \(offlineChapters.count) / \(connection.chapters.count) 章")
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(p.accent)
                }

                if offlineChapters.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "headphones.circle")
                            .font(.title2)
                            .foregroundColor(p.textSecondary)
                        Text("本书暂无已完成的离线配音")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(p.textPrimary)
                        Text("可在「离线配音与 Colab 控制台」批量生成整本或单章配音，完成后会自动出现在这里。")
                            .font(.caption)
                            .foregroundColor(p.textSecondary)
                            .multilineTextAlignment(.center)
                        if let onOpenAudiobookConsole {
                            Button {
                                dismiss()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                    onOpenAudiobookConsole()
                                }
                            } label: {
                                Label("前往批量离线配音", systemImage: "waveform.badge.plus")
                                    .font(.caption.weight(.semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .background(p.accent)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(18)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                } else {
                    VStack(spacing: 6) {
                        ForEach(offlineChapters) { item in
                            let isCur = (item.chapterId == currentChapterId)
                            let isCached = connection.loadLocalOfflineAudiobook(projectId: pid, chapterId: item.chapterId) != nil
                            HStack(spacing: 10) {
                                Image(systemName: isCur ? "waveform.circle.fill" : "headphones")
                                    .font(.subheadline)
                                    .foregroundColor(isCur ? p.accent : p.textSecondary)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.chapterTitle.isEmpty ? item.chapterId : item.chapterTitle)
                                            .font(.subheadline.weight(isCur ? .semibold : .regular))
                                            .foregroundColor(p.textPrimary)
                                            .lineLimit(1)
                                        if isCached {
                                            Text("已缓存")
                                                .font(.caption2)
                                                .foregroundColor(.green)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.green.opacity(0.14))
                                                .clipShape(Capsule())
                                        }
                                    }
                                    Text("\(item.voice) · \(formatOfflineDuration(item.durationMs)) · \(item.sizeBytes / 1024) KB")
                                        .font(.caption2)
                                        .foregroundColor(p.textSecondary)
                                }

                                Spacer()

                                if let onPlayOfflineChapter {
                                    Button {
                                        tts.config.mode = .offlineAudiobook
                                        dismiss()
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                                            onPlayOfflineChapter(item.chapterId)
                                        }
                                    } label: {
                                        Text("播放")
                                            .font(.caption.weight(.semibold))
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(p.accent)
                                            .clipShape(Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(p.bgElevated)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    if let onOpenAudiobookConsole {
                        Button {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                onOpenAudiobookConsole()
                            }
                        } label: {
                            HStack {
                                Image(systemName: "waveform.badge.plus")
                                    .foregroundColor(p.accent)
                                Text("管理或批量生成更多离线配音")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(p.textPrimary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundColor(p.textSecondary)
                            }
                            .padding(11)
                            .background(p.bgSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                Text("请先选择一本小说，再查看该书已生成的离线配音章节。")
                    .font(.caption)
                    .foregroundColor(p.textSecondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(p.bgElevated)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private func formatOfflineDuration(_ ms: Int) -> String {
        let total = max(0, ms / 1000)
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func refreshOfflineAudiobooks(showFeedback: Bool = false) async {
        guard let pid = connection.selectedProjectId else {
            offlineChapters = []
            return
        }
        isLoadingOfflineList = true
        defer { isLoadingOfflineList = false }
        do {
            let st = try await connection.fetchAudiobookStatus(projectId: pid)
            let orderIndex = Dictionary(uniqueKeysWithValues: connection.chapters.enumerated().map { ($0.element.id, $0.offset) })
            offlineChapters = st.readyChapters.sorted { a, b in
                let ia = orderIndex[a.chapterId] ?? Int.max
                let ib = orderIndex[b.chapterId] ?? Int.max
                if ia != ib { return ia < ib }
                return a.chapterTitle < b.chapterTitle
            }
            if showFeedback {
                statusText = "已刷新，当前书籍共有 \(offlineChapters.count) 章已就绪离线配音。"
                isError = false
            }
        } catch {
            if showFeedback {
                statusText = "刷新离线配音列表失败：\(error.localizedDescription)"
                isError = true
            }
        }
    }

    @ViewBuilder
    private func prosodySection(p: AntigravityPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("语音参数")
                .font(.caption.weight(.semibold))
                .foregroundColor(p.textSecondary)

            HStack {
                Text("语速 \(String(format: "%.2fx", tts.config.speed))")
                    .font(.subheadline)
                    .foregroundColor(p.textPrimary)
                    .frame(width: 96, alignment: .leading)
                Slider(value: $tts.config.speed, in: 0.6...1.8, step: 0.05)
                    .tint(p.accent)
            }

            if tts.config.mode == .fishOfficial || tts.config.mode == .fishSelfHosted {
                HStack {
                    Text("音量 \(Int(tts.config.volume)) dB")
                        .font(.subheadline)
                        .foregroundColor(p.textPrimary)
                        .frame(width: 96, alignment: .leading)
                    Slider(value: $tts.config.volume, in: -10...10, step: 1)
                        .tint(p.accent)
                }

                Toggle(isOn: $tts.config.normalizeLoudness) {
                    Text("自动响度归一化")
                        .font(.subheadline)
                        .foregroundColor(p.textPrimary)
                }
                .tint(p.accent)
            }
        }
        .padding(14)
        .background(p.bgSurface)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private func testSpeakButton(p: AntigravityPalette) -> some View {
        Button {
            runTestSpeak()
        } label: {
            HStack {
                if isTesting { ProgressView().tint(.white) }
                Label(isTesting ? "合成试听中..." : "试听当前配置", systemImage: "play.circle.fill")
                    .font(.headline)
            }
            .foregroundColor(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(p.accent)
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .disabled(isTesting)
    }

    @ViewBuilder
    private func labeledField<Content: View>(title: String, p: AntigravityPalette, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundColor(p.textSecondary)
            content()
                .padding(12)
                .background(p.bgElevated)
                .foregroundColor(p.textPrimary)
                .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    private func runTestSpeak() {
        isTesting = true
        statusText = nil
        isError = false
        Task {
            defer { isTesting = false }
            do {
                try await tts.testSpeak()
                statusText = "试听播放成功！"
                isError = false
            } catch {
                statusText = "试听失败：\(error.localizedDescription)"
                isError = true
            }
        }
    }

    private func loadOfficialVoices() {
        isLoadingVoices = true
        statusText = nil
        isError = false
        Task {
            defer { isLoadingVoices = false }
            do {
                let fetched = try await tts.fetchOfficialVoiceModels()
                if fetched.isEmpty {
                    statusText = "未查询到账户音色，你可以直接在 Fish Studio 网页复制 32 位音色 ID 填入。"
                    isError = false
                } else {
                    let existingRefs = Set(tts.config.presets.map { $0.referenceId })
                    let added = fetched.filter { !existingRefs.contains($0.referenceId) }
                    tts.config.presets.append(contentsOf: added)
                    statusText = "已同步 \(fetched.count) 个官方音色（新增 \(added.count) 个）。"
                    isError = false
                }
            } catch {
                statusText = "拉取音色失败：\(error.localizedDescription)"
                isError = true
            }
        }
    }
}
