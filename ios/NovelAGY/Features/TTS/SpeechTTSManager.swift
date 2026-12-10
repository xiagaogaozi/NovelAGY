import AVFoundation
import CryptoKit
import Foundation
import MediaPlayer

struct TTSSegment: Identifiable, Equatable {
    let id: Int
    let text: String
    let globalRange: NSRange
}

enum TTSSleepTimerOption: String, CaseIterable, Identifiable {
    case off = "关闭"
    case endOfChapter = "播完本章"
    case min15 = "15 分钟"
    case min30 = "30 分钟"
    case min45 = "45 分钟"
    case min60 = "60 分钟"

    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .off, .endOfChapter: return nil
        case .min15: return 15 * 60
        case .min30: return 30 * 60
        case .min45: return 45 * 60
        case .min60: return 60 * 60
        }
    }
}

enum SpeechTTSError: LocalizedError {
    case invalidEndpoint
    case missingAPIKey
    case httpError(Int, String)
    case emptyAudio

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "朗读接口地址无效，请在朗读引擎设置中检查"
        case .missingAPIKey:
            return "请先在朗读引擎设置中填写 Fish Studio API Key"
        case .httpError(let code, let body):
            if code == 402 {
                return "HTTP 402（余额不足）：Fish Studio 账户 API 额度不足或所选模型需付费，请在朗读引擎设置中切换免费模型 s3-pro-free、充值余额，或改用系统语音/自建接口"
            }
            if code == 401 {
                return "HTTP 401（鉴权失败）：请检查 Fish Studio API Key 是否填写正确"
            }
            return body.isEmpty ? "朗读服务返回 HTTP \(code)" : "HTTP \(code)：\(body)"
        case .emptyAudio:
            return "朗读接口返回空音频"
        }
    }
}

@MainActor
final class SpeechTTSManager: NSObject, ObservableObject {
    @Published var config: TTSConfig {
        didSet { persistConfig(markUpdated: !isApplyingRemoteConfig) }
    }
    @Published var isActive: Bool = false
    @Published var isPlaying: Bool = false
    @Published var isSynthesizing: Bool = false
    @Published var lastError: String?

    @Published var currentProjectId: String = ""
    @Published var currentChapterId: String = ""
    @Published var currentChapterTitle: String = ""
    @Published var currentSegmentIndex: Int = 0
    @Published var totalSegments: Int = 0
    @Published var currentSegmentRange: NSRange?
    @Published var sleepTimerOption: TTSSleepTimerOption = .off
    @Published var sleepRemainingSeconds: Int?
    @Published var isPlayingOfflineAudio: Bool = false
    @Published var offlineVoiceName: String = ""

    /// 章节播完时由阅读器提供下一章正文（带可选离线配音），实现锁屏/后台自动切章续播
    var onRequestNextChapter: (() async -> (chapter: ChapterDetail, offline: (AudiobookManifest, URL)?)?)?
    /// 配置变更回调，供 ConnectionManager 防抖同步至服务端（跨重装不丢）
    var onConfigChanged: ((TTSConfig, Double) -> Void)?

    private let configKey = "novelagy.ttsConfig.v1"
    private let configUpdatedAtKey = "novelagy.ttsConfig.updatedAt.v1"
    private let configKeychainKey = "tts.config.json.v1"
    private let officialKeychainKey = "tts.fishOfficialApiKey"
    private let selfHostedKeychainKey = "tts.fishSelfHostedApiKey"
    private var isApplyingRemoteConfig = false
    private(set) var configUpdatedAt: Double = 0

    private let session: URLSession
    private var segments: [TTSSegment] = []
    private var offlineSegments: [AudiobookSegment] = []
    private var offlineTrackTask: Task<Void, Never>?
    private var audioPlayer: AVAudioPlayer?
    private var _speechSynthesizer: AVSpeechSynthesizer?
    private var speechGenerationId: Int = 0
    private var isTestSpeakingSystemVoice = false
    private var isAudioSessionConfigured = false

    private var speechSynthesizer: AVSpeechSynthesizer {
        if let existing = _speechSynthesizer {
            return existing
        }
        let synth = AVSpeechSynthesizer()
        synth.delegate = self
        _speechSynthesizer = synth
        return synth
    }

    private var playbackTask: Task<Void, Never>?
    private var prefetchTasks: [Int: Task<URL, Error>] = [:]
    private var sleepTimerTask: Task<Void, Never>?
    private var audioSessionObservers: [NSObjectProtocol] = []
    private var shouldResumeAfterInterruption = false

    private let cacheDir: URL

    override init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: cfg)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("novelagy_tts_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        self.cacheDir = tmp

        if let data = UserDefaults.standard.data(forKey: configKey),
           let decoded = try? JSONDecoder().decode(TTSConfig.self, from: data) {
            self.config = decoded
            self.configUpdatedAt = UserDefaults.standard.double(forKey: configUpdatedAtKey)
        } else {
            // 删 App 重装后 UserDefaults 会被清空，立即尝试从系统 Keychain 恢复完整朗读预设与自建端口地址
            let kcRaw = KeychainStore.load(forKey: configKeychainKey)
            if let kcData = kcRaw.data(using: .utf8),
               let env = try? JSONDecoder().decode(TTSConfigSyncEnvelope.self, from: kcData) {
                self.config = env.config
                self.configUpdatedAt = env.updatedAt
                if let cfgData = try? JSONEncoder().encode(env.config) {
                    UserDefaults.standard.set(cfgData, forKey: configKey)
                    UserDefaults.standard.set(env.updatedAt, forKey: configUpdatedAtKey)
                }
            } else if let kcData = kcRaw.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(TTSConfig.self, from: kcData) {
                self.config = decoded
                self.configUpdatedAt = 0
            } else {
                self.config = .default
                self.configUpdatedAt = 0
            }
        }

        super.init()
        setupRemoteCommandCenter()
        setupAudioSessionNotifications()
    }

    deinit {
        for obs in audioSessionObservers {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - API Key 安全存储（官方与自建独立保存在 Keychain）

    var officialAPIKey: String {
        get { KeychainStore.load(forKey: officialKeychainKey) }
        set { KeychainStore.save(newValue, forKey: officialKeychainKey) }
    }

    var selfHostedAPIKey: String {
        get { KeychainStore.load(forKey: selfHostedKeychainKey) }
        set { KeychainStore.save(newValue, forKey: selfHostedKeychainKey) }
    }

    var activeAPIKey: String {
        config.mode == .fishOfficial ? officialAPIKey : selfHostedAPIKey
    }

    private func persistConfig(markUpdated: Bool) {
        let ts = markUpdated ? Date().timeIntervalSince1970 : configUpdatedAt
        if markUpdated {
            configUpdatedAt = ts
        }
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: configKey)
            UserDefaults.standard.set(ts, forKey: configUpdatedAtKey)
        }
        let env = TTSConfigSyncEnvelope(config: config, updatedAt: ts)
        if let envData = try? JSONEncoder().encode(env),
           let envStr = String(data: envData, encoding: .utf8) {
            KeychainStore.save(envStr, forKey: configKeychainKey)
        }
        if markUpdated {
            onConfigChanged?(config, ts)
        }
    }

    func applyRemoteConfig(_ remote: TTSConfig, updatedAt: Double) {
        isApplyingRemoteConfig = true
        configUpdatedAt = updatedAt
        config = remote
        isApplyingRemoteConfig = false
    }

    /// 当本地尚未配置自建端口地址、但服务端已配置 Drama 3 地址时自动兜底补全，避免空白
    func seedSelfHostedBaseURLIfEmpty(_ url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              config.selfHostedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        config.selfHostedBaseURL = trimmed
    }

    struct SystemVoiceOption: Identifiable, Hashable, Sendable {
        let id: String
        let name: String
        let language: String
        let qualityTag: String
    }

    private static var cachedSystemVoices: [SystemVoiceOption]?

    static func loadChineseSystemVoicesAsync() async -> [SystemVoiceOption] {
        if let cached = cachedSystemVoices {
            return cached
        }
        let voices: [SystemVoiceOption] = await Task.detached(priority: .userInitiated) {
            let all = AVSpeechSynthesisVoice.speechVoices().filter {
                $0.language.lowercased().hasPrefix("zh")
            }
            let sorted = all.sorted { a, b in
                if a.quality.rawValue != b.quality.rawValue {
                    return a.quality.rawValue > b.quality.rawValue
                }
                if a.language != b.language {
                    if a.language == "zh-CN" { return true }
                    if b.language == "zh-CN" { return false }
                }
                return a.name < b.name
            }
            return sorted.prefix(16).map { v in
                let tag = v.quality == .premium ? " · 优质" : (v.quality == .enhanced ? " · 增强" : "")
                return SystemVoiceOption(id: v.identifier, name: v.name, language: v.language, qualityTag: tag)
            }
        }.value
        cachedSystemVoices = voices
        return voices
    }

    // MARK: - 启动与控制朗读

    func startReading(
        projectId: String,
        chapter: ChapterDetail,
        startCharOffset: Int = 0
    ) {
        stopInternal(deactivateSession: false)
        lastError = nil
        isPlayingOfflineAudio = false
        offlineVoiceName = ""

        let built = Self.buildSegments(from: chapter.content)
        guard !built.isEmpty else {
            lastError = "当前章节没有可朗读的文本"
            return
        }

        currentProjectId = projectId
        currentChapterId = chapter.id
        currentChapterTitle = chapter.title
        segments = built
        totalSegments = built.count

        let startIdx = segmentIndex(forCharOffset: startCharOffset)
        currentSegmentIndex = startIdx
        currentSegmentRange = built[startIdx].globalRange
        isActive = true

        configureAudioSessionForBackgroundPlayback()
        playSegment(at: startIdx)
    }

    /// 启动整章离线有声书播放（基于 manifest.json 毫秒时间轴，实现逐句蓝底高亮、自动翻页与 0ms 点击段落秒跳）
    func startOfflineAudiobook(
        projectId: String,
        chapter: ChapterDetail,
        manifest: AudiobookManifest,
        audioURL: URL,
        startCharOffset: Int = 0
    ) {
        stopInternal(deactivateSession: false)
        lastError = nil

        guard !manifest.segments.isEmpty else {
            lastError = "离线配音时间轴为空"
            return
        }

        do {
            let player = try AVAudioPlayer(contentsOf: audioURL)
            player.delegate = self
            player.enableRate = true
            player.rate = Float(max(0.5, min(2.0, config.speed)))
            player.prepareToPlay()

            currentProjectId = projectId
            currentChapterId = chapter.id
            currentChapterTitle = chapter.title
            offlineSegments = manifest.segments
            segments = manifest.segments.map {
                TTSSegment(id: $0.id, text: $0.text ?? "", globalRange: $0.globalRange)
            }
            totalSegments = segments.count
            isPlayingOfflineAudio = true
            offlineVoiceName = manifest.voice
            audioPlayer = player

            let startIdx = segmentIndex(forCharOffset: startCharOffset)
            let targetSeg = manifest.segments[startIdx]
            currentSegmentIndex = startIdx
            currentSegmentRange = targetSeg.globalRange
            isActive = true
            isSynthesizing = false

            configureAudioSessionForBackgroundPlayback()
            player.currentTime = Double(max(0, targetSeg.startMs)) / 1000.0
            player.play()
            isPlaying = true
            startOfflineTimelineTracking()
            updateNowPlayingInfo()
        } catch {
            isPlayingOfflineAudio = false
            lastError = "离线音频加载失败：\(error.localizedDescription)"
        }
    }

    /// 点击正文段落时直接定位并切换朗读到对应句/段
    func jumpToOffset(_ charOffset: Int) {
        guard isActive, !segments.isEmpty else { return }
        let idx = segmentIndex(forCharOffset: charOffset)
        if isPlayingOfflineAudio {
            seekOfflineSegment(at: idx)
        } else {
            playSegment(at: idx)
        }
    }

    private func seekOfflineSegment(at index: Int) {
        guard isPlayingOfflineAudio, index >= 0, index < offlineSegments.count, let player = audioPlayer else { return }
        let seg = offlineSegments[index]
        currentSegmentIndex = index
        currentSegmentRange = seg.globalRange
        player.currentTime = Double(max(0, seg.startMs)) / 1000.0
        if !player.isPlaying {
            configureAudioSessionForBackgroundPlayback()
            player.play()
            isPlaying = true
        }
        updateNowPlayingInfo()
    }

    private func startOfflineTimelineTracking() {
        offlineTrackTask?.cancel()
        offlineTrackTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled, let self else { break }
                guard self.isActive, self.isPlayingOfflineAudio, let player = self.audioPlayer else { break }
                guard player.isPlaying else { continue }
                let nowMs = Int(player.currentTime * 1000.0)
                if let hitIdx = self.offlineSegmentIndex(forMs: nowMs), hitIdx != self.currentSegmentIndex {
                    self.currentSegmentIndex = hitIdx
                    self.currentSegmentRange = self.offlineSegments[hitIdx].globalRange
                    self.updateNowPlayingInfo()
                }
            }
        }
    }

    private func offlineSegmentIndex(forMs ms: Int) -> Int? {
        guard !offlineSegments.isEmpty else { return nil }
        // 二分查找当前毫秒命中的段落
        var lo = 0
        var hi = offlineSegments.count - 1
        var ans = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if offlineSegments[mid].startMs <= ms {
                ans = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return ans
    }

    private func segmentIndex(forCharOffset offset: Int) -> Int {
        guard !segments.isEmpty else { return 0 }
        let safeOffset = max(0, offset)
        if let exact = segments.firstIndex(where: {
            safeOffset >= $0.globalRange.location && safeOffset < NSMaxRange($0.globalRange)
        }) {
            return exact
        }
        if let next = segments.firstIndex(where: { NSMaxRange($0.globalRange) > safeOffset }) {
            return next
        }
        return segments.count - 1
    }

    func togglePlayPause() {
        guard isActive else { return }
        if isPlayingOfflineAudio {
            if isPlaying {
                audioPlayer?.pause()
                isPlaying = false
                updateNowPlayingInfo()
            } else if let player = audioPlayer {
                configureAudioSessionForBackgroundPlayback()
                player.play()
                isPlaying = true
                updateNowPlayingInfo()
            }
            return
        }
        if config.mode == .systemOffline {
            if isPlaying {
                playbackTask?.cancel()
                speechSynthesizer.pauseSpeaking(at: .immediate)
                isPlaying = false
                updateNowPlayingInfo()
            } else if speechSynthesizer.isPaused {
                configureAudioSessionForBackgroundPlayback()
                speechSynthesizer.continueSpeaking()
                isPlaying = true
                updateNowPlayingInfo()
            } else {
                playSegment(at: currentSegmentIndex)
            }
            return
        }

        if isPlaying {
            playbackTask?.cancel()
            audioPlayer?.pause()
            isPlaying = false
            updateNowPlayingInfo()
        } else if let player = audioPlayer {
            configureAudioSessionForBackgroundPlayback()
            player.play()
            isPlaying = true
            updateNowPlayingInfo()
        } else {
            playSegment(at: currentSegmentIndex)
        }
    }

    func nextSegment() {
        guard isActive else { return }
        if currentSegmentIndex + 1 < segments.count {
            if isPlayingOfflineAudio {
                seekOfflineSegment(at: currentSegmentIndex + 1)
            } else {
                playSegment(at: currentSegmentIndex + 1)
            }
        } else {
            advanceToNextChapterIfPossible()
        }
    }

    func previousSegment() {
        guard isActive else { return }
        let target = max(0, currentSegmentIndex - 1)
        if isPlayingOfflineAudio {
            seekOfflineSegment(at: target)
        } else {
            playSegment(at: target)
        }
    }

    func updateSpeed(_ newSpeed: Double) {
        let clamped = max(0.5, min(2.0, newSpeed))
        config.speed = clamped
        if isPlayingOfflineAudio, let player = audioPlayer {
            player.enableRate = true
            player.rate = Float(clamped)
            return
        }
        cancelAllPrefetch()
        if isActive && isPlaying {
            if config.mode == .systemOffline {
                playSegment(at: currentSegmentIndex)
            } else {
                prefetchAhead(from: currentSegmentIndex)
            }
        }
    }

    func setSleepTimer(_ option: TTSSleepTimerOption) {
        sleepTimerOption = option
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepRemainingSeconds = nil

        guard let totalSecs = option.seconds else { return }
        sleepRemainingSeconds = Int(totalSecs)
        sleepTimerTask = Task { [weak self] in
            var left = Int(totalSecs)
            while left > 0 && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                left -= 1
                await MainActor.run {
                    self?.sleepRemainingSeconds = left
                }
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.stop()
                self?.sleepTimerOption = .off
                self?.sleepRemainingSeconds = nil
            }
        }
    }

    func stop() {
        stopInternal(deactivateSession: true)
    }

    private func stopInternal(deactivateSession: Bool) {
        playbackTask?.cancel()
        playbackTask = nil
        offlineTrackTask?.cancel()
        offlineTrackTask = nil
        cancelAllPrefetch()

        speechGenerationId &+= 1
        isTestSpeakingSystemVoice = false
        if let synth = _speechSynthesizer, (synth.isSpeaking || synth.isPaused) {
            synth.stopSpeaking(at: .immediate)
        }

        audioPlayer?.stop()
        audioPlayer = nil
        offlineSegments = []
        isPlayingOfflineAudio = false
        offlineVoiceName = ""
        isPlaying = false
        isSynthesizing = false
        isActive = false
        currentSegmentRange = nil

        if deactivateSession {
            sleepTimerTask?.cancel()
            sleepTimerTask = nil
            sleepRemainingSeconds = nil
            isAudioSessionConfigured = false
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            DispatchQueue.global(qos: .utility).async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    // MARK: - 试听与拉取 Fish 官方音色列表

    func testSpeak(sampleText: String = "你好，这是 NovelAGY 朗读试听，当前语音引擎已就绪。") async throws {
        configureAudioSessionForBackgroundPlayback()
        if config.mode == .systemOffline {
            speechGenerationId &+= 1
            isTestSpeakingSystemVoice = true
            if speechSynthesizer.isSpeaking || speechSynthesizer.isPaused {
                speechSynthesizer.stopSpeaking(at: .immediate)
            }
            let utterance = makeSystemUtterance(text: sampleText)
            speechSynthesizer.speak(utterance)
            return
        }

        let fileURL = try await synthesizeFishAudioFile(for: sampleText)
        let player = try AVAudioPlayer(contentsOf: fileURL)
        audioPlayer?.stop()
        audioPlayer = player
        player.prepareToPlay()
        player.play()
    }

    func fetchOfficialVoiceModels() async throws -> [TTSVoicePreset] {
        guard let url = config.activeReferencesListURL else {
            throw SpeechTTSError.invalidEndpoint
        }
        let key = activeAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.mode == .fishOfficial && key.isEmpty {
            throw SpeechTTSError.missingAPIKey
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw SpeechTTSError.httpError(0, "无效响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw SpeechTTSError.httpError(http.statusCode, String(msg.prefix(200)))
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let items = (obj["items"] as? [[String: Any]]) ?? (obj["data"] as? [[String: Any]]) ?? []
        var presets: [TTSVoicePreset] = []
        for item in items {
            let refId = (item["_id"] as? String) ?? (item["id"] as? String) ?? ""
            let title = (item["title"] as? String) ?? (item["name"] as? String) ?? "未命名音色"
            if !refId.isEmpty {
                presets.append(TTSVoicePreset(id: refId, name: title, referenceId: refId, model: config.officialModel))
            }
        }
        return presets
    }

    // MARK: - 内部播放与预取调度

    private func makeSystemUtterance(text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        if !config.systemVoiceIdentifier.isEmpty,
           let voice = AVSpeechSynthesisVoice(identifier: config.systemVoiceIdentifier) {
            utterance.voice = voice
        } else if let defaultZh = AVSpeechSynthesisVoice(language: "zh-CN") {
            utterance.voice = defaultZh
        }
        // 将 0.5x ~ 2.0x 映射为 iOS 自然的 AVSpeechUtterance 语速区间
        let base = Float(AVSpeechUtteranceDefaultSpeechRate) // 约 0.5
        let mapped = base + Float(config.speed - 1.0) * 0.16
        utterance.rate = max(AVSpeechUtteranceMinimumSpeechRate, min(0.68, mapped))
        utterance.postUtteranceDelay = 0.08
        return utterance
    }

    /// 判断一段文本是否包含可发声字符（汉字/各语种字母/数字）；纯省略号、纯标点、纯符号/分割线返回 false
    static func hasSpeakableContent(_ text: String) -> Bool {
        let speakable = CharacterSet.letters.union(.decimalDigits)
        for scalar in text.unicodeScalars {
            if speakable.contains(scalar) {
                return true
            }
        }
        return false
    }

    private func playSegment(at index: Int) {
        guard index >= 0 && index < segments.count else {
            advanceToNextChapterIfPossible()
            return
        }

        playbackTask?.cancel()
        audioPlayer?.stop()
        audioPlayer = nil
        speechGenerationId &+= 1
        isTestSpeakingSystemVoice = false
        if let synth = _speechSynthesizer, (synth.isSpeaking || synth.isPaused) {
            synth.stopSpeaking(at: .immediate)
        }

        currentSegmentIndex = index
        currentSegmentRange = segments[index].globalRange
        lastError = nil

        // 纯省略号 / 纯标点符号段落：绝不发给 TTS（防止神经模型瞎念乱叫），短暂静默停顿后自动跳过到下一段
        if !Self.hasSpeakableContent(segments[index].text) {
            isSynthesizing = false
            isPlaying = true
            updateNowPlayingInfo()
            prefetchAhead(from: index)
            let pauseSec = max(0.28, min(0.8, 0.5 / max(0.5, config.speed)))
            playbackTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(pauseSec * 1_000_000_000))
                guard !Task.isCancelled, let self, self.isActive, self.isPlaying else { return }
                self.playSegment(at: index + 1)
            }
            return
        }

        if config.mode == .systemOffline {
            isSynthesizing = false
            isPlaying = true
            configureAudioSessionForBackgroundPlayback()
            let utterance = makeSystemUtterance(text: segments[index].text)
            speechSynthesizer.speak(utterance)
            updateNowPlayingInfo()
            return
        }

        isSynthesizing = true
        updateNowPlayingInfo()
        prefetchAhead(from: index)

        playbackTask = Task { [weak self] in
            guard let self else { return }
            do {
                let fileURL = try await self.audioFileForSegment(at: index)
                guard !Task.isCancelled else { return }
                let player = try AVAudioPlayer(contentsOf: fileURL)
                player.delegate = self
                player.prepareToPlay()
                self.audioPlayer = player
                self.isSynthesizing = false
                self.isPlaying = true
                player.play()
                self.updateNowPlayingInfo()
            } catch {
                guard !Task.isCancelled else { return }
                self.cancelAllPrefetch()
                self.isSynthesizing = false
                self.isPlaying = false
                self.lastError = error.localizedDescription
                self.updateNowPlayingInfo()
            }
        }
    }

    private func prefetchAhead(from currentIndex: Int) {
        guard config.mode == .fishOfficial || config.mode == .fishSelfHosted else { return }
        var targets: [Int] = []
        var cursor = currentIndex + 1
        while cursor < segments.count && targets.count < 2 {
            if Self.hasSpeakableContent(segments[cursor].text) {
                targets.append(cursor)
            }
            cursor += 1
        }
        for idx in targets where prefetchTasks[idx] == nil {
            let text = segments[idx].text
            prefetchTasks[idx] = Task { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.synthesizeFishAudioFile(for: text)
            }
        }
    }

    private func audioFileForSegment(at index: Int) async throws -> URL {
        if let existingTask = prefetchTasks[index] {
            defer { prefetchTasks.removeValue(forKey: index) }
            return try await existingTask.value
        }
        return try await synthesizeFishAudioFile(for: segments[index].text)
    }

    private func cancelAllPrefetch() {
        for (_, task) in prefetchTasks {
            task.cancel()
        }
        prefetchTasks.removeAll()
    }

    private func advanceToNextChapterIfPossible() {
        if sleepTimerOption == .endOfChapter {
            stop()
            sleepTimerOption = .off
            return
        }
        guard let nextProvider = onRequestNextChapter else {
            stop()
            return
        }
        isSynthesizing = true
        playbackTask = Task { [weak self] in
            guard let self else { return }
            if let nextPack = await nextProvider() {
                guard !Task.isCancelled else { return }
                if let (manifest, audioURL) = nextPack.offline {
                    self.startOfflineAudiobook(
                        projectId: self.currentProjectId,
                        chapter: nextPack.chapter,
                        manifest: manifest,
                        audioURL: audioURL,
                        startCharOffset: 0
                    )
                } else if self.config.mode == .offlineAudiobook {
                    self.stop()
                    self.lastError = "下一章尚未生成离线配音"
                } else {
                    self.startReading(
                        projectId: self.currentProjectId,
                        chapter: nextPack.chapter,
                        startCharOffset: 0
                    )
                }
            } else {
                self.stop()
            }
        }
    }

    // MARK: - Fish Studio / 自建 Fish Speech HTTP 合成

    private func synthesizeFishAudioFile(for text: String) async throws -> URL {
        guard let endpoint = config.activeEndpointURL else {
            throw SpeechTTSError.invalidEndpoint
        }
        let key = activeAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.mode == .fishOfficial && key.isEmpty {
            throw SpeechTTSError.missingAPIKey
        }

        let cacheKey = "\(config.mode.rawValue)|\(endpoint.absoluteString)|\(config.officialModel)|\(config.activeReferenceId)|\(String(format: "%.2f", config.speed))|\(String(format: "%.1f", config.volume))|\(config.normalizeLoudness)|\(text)"
        let digest = SHA256.hash(data: Data(cacheKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let cachedFile = cacheDir.appendingPathComponent("\(digest).\(config.format)")
        if FileManager.default.fileExists(atPath: cachedFile.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: cachedFile.path),
           let size = attrs[.size] as? Int, size > 256 {
            return cachedFile
        }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        if config.mode == .fishOfficial {
            let model = config.officialModel.trimmingCharacters(in: .whitespacesAndNewlines)
            req.setValue(model.isEmpty ? "s3-pro" : model, forHTTPHeaderField: "model")
        }

        var bodyDict: [String: Any] = [
            "text": text,
            "format": config.format.isEmpty ? "mp3" : config.format,
            "temperature": config.temperature,
            "top_p": config.topP,
            "prosody": [
                "speed": config.speed,
                "volume": config.volume,
                "normalize_loudness": config.normalizeLoudness,
            ],
        ]
        let refId = config.activeReferenceId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !refId.isEmpty {
            bodyDict["reference_id"] = refId
        }
        if config.mode == .fishSelfHosted {
            bodyDict["streaming"] = false
        }

        req.httpBody = try JSONSerialization.data(withJSONObject: bodyDict)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw SpeechTTSError.httpError(0, "无效的 HTTP 响应")
        }
        guard (200...299).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? ""
            throw SpeechTTSError.httpError(http.statusCode, String(msg.prefix(240)))
        }
        guard data.count > 128 else {
            throw SpeechTTSError.emptyAudio
        }

        try data.write(to: cachedFile, options: .atomic)
        trimCacheIfNeeded()
        return cachedFile
    }

    private func trimCacheIfNeeded() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ), files.count > 60 else { return }

        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
        for url in sorted.prefix(files.count - 40) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - 文本切片（100% 保留原文 NSRange 对齐）

    static func buildSegments(from rawContent: String, maxChunkLength: Int = 220) -> [TTSSegment] {
        let normalized = rawContent.replacingOccurrences(of: "\r\n", with: "\n")
        let ns = normalized as NSString
        var result: [TTSSegment] = []
        var scanLoc = 0
        var segId = 0

        while scanLoc < ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: scanLoc, length: 0))
            scanLoc = NSMaxRange(lineRange)

            let rawLine = ns.substring(with: lineRange)
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let innerRange = (rawLine as NSString).range(of: trimmed)
            let baseGlobalLoc = lineRange.location + (innerRange.location == NSNotFound ? 0 : innerRange.location)
            let trimmedNS = trimmed as NSString

            if trimmedNS.length <= maxChunkLength {
                result.append(TTSSegment(
                    id: segId,
                    text: trimmed,
                    globalRange: NSRange(location: baseGlobalLoc, length: trimmedNS.length)
                ))
                segId += 1
            } else {
                var subStart = 0
                let breakers: Set<unichar> = [0x3002, 0xFF01, 0xFF1F, 0xFF1B, 0x002E, 0x0021, 0x003F]
                while subStart < trimmedNS.length {
                    let remain = trimmedNS.length - subStart
                    if remain <= maxChunkLength {
                        let sub = trimmedNS.substring(with: NSRange(location: subStart, length: remain))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !sub.isEmpty {
                            result.append(TTSSegment(
                                id: segId,
                                text: sub,
                                globalRange: NSRange(location: baseGlobalLoc + subStart, length: remain)
                            ))
                            segId += 1
                        }
                        break
                    }
                    var splitEnd = subStart + maxChunkLength
                    var idx = splitEnd - 1
                    while idx > subStart + maxChunkLength / 2 {
                        if breakers.contains(trimmedNS.character(at: idx)) {
                            splitEnd = idx + 1
                            break
                        }
                        idx -= 1
                    }
                    let chunkLen = splitEnd - subStart
                    let sub = trimmedNS.substring(with: NSRange(location: subStart, length: chunkLen))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !sub.isEmpty {
                        result.append(TTSSegment(
                            id: segId,
                            text: sub,
                            globalRange: NSRange(location: baseGlobalLoc + subStart, length: chunkLen)
                        ))
                        segId += 1
                    }
                    subStart = splitEnd
                }
            }
        }
        return result
    }

    // MARK: - 后台音频会话与锁屏控播

    private func configureAudioSessionForBackgroundPlayback() {
        guard !isAudioSessionConfigured else { return }
        isAudioSessionConfigured = true
        DispatchQueue.global(qos: .userInitiated).async {
            let audioSession = AVAudioSession.sharedInstance()
            do {
                try audioSession.setCategory(.playback, mode: .spokenAudio, options: [])
                try audioSession.setActive(true)
            } catch {
                // 静默容错
            }
        }
    }

    private func setupRemoteCommandCenter() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive else { return }
                if !self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isActive else { return }
                if self.isPlaying { self.togglePlayPause() }
            }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.togglePlayPause()
            }
            return .success
        }

        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.nextSegment()
            }
            return .success
        }

        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                self?.previousSegment()
            }
            return .success
        }
    }

    private func setupAudioSessionNotifications() {
        let nc = NotificationCenter.default
        let interruptObs = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let info = note.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            Task { @MainActor in
                switch type {
                case .began:
                    self.shouldResumeAfterInterruption = self.isPlaying
                    if self.isPlaying {
                        if self.config.mode == .systemOffline {
                            self.speechSynthesizer.pauseSpeaking(at: .immediate)
                        } else {
                            self.audioPlayer?.pause()
                        }
                        self.isPlaying = false
                        self.updateNowPlayingInfo()
                    }
                case .ended:
                    let optsVal = (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                    let opts = AVAudioSession.InterruptionOptions(rawValue: optsVal)
                    if self.shouldResumeAfterInterruption && opts.contains(.shouldResume) && self.isActive {
                        self.configureAudioSessionForBackgroundPlayback()
                        if self.config.mode == .systemOffline {
                            self.speechSynthesizer.continueSpeaking()
                        } else {
                            self.audioPlayer?.play()
                        }
                        self.isPlaying = true
                        self.updateNowPlayingInfo()
                    }
                    self.shouldResumeAfterInterruption = false
                @unknown default:
                    break
                }
            }
        }

        let routeObs = nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let info = note.userInfo,
                  let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal),
                  reason == .oldDeviceUnavailable else { return }
            Task { @MainActor in
                if self.isPlaying {
                    if self.config.mode == .systemOffline {
                        self.speechSynthesizer.pauseSpeaking(at: .immediate)
                    } else {
                        self.audioPlayer?.pause()
                    }
                    self.isPlaying = false
                    self.updateNowPlayingInfo()
                }
            }
        }
        audioSessionObservers = [interruptObs, routeObs]
    }

    private func updateNowPlayingInfo() {
        guard isActive else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        let engineLabel = isPlayingOfflineAudio ? "离线配音(\(offlineVoiceName))" : config.mode.displayName
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentChapterTitle.isEmpty ? currentProjectId : currentChapterTitle,
            MPMediaItemPropertyArtist: currentProjectId,
            MPMediaItemPropertyAlbumTitle: "第 \(currentSegmentIndex + 1) / \(max(1, totalSegments)) 段 · \(engineLabel)",
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let player = audioPlayer {
            info[MPMediaItemPropertyPlaybackDuration] = player.duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

extension SpeechTTSManager: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.isActive else { return }
            if self.isPlayingOfflineAudio {
                self.advanceToNextChapterIfPossible()
                return
            }
            guard self.config.mode != .systemOffline else { return }
            if self.currentSegmentIndex + 1 < self.segments.count {
                self.playSegment(at: self.currentSegmentIndex + 1)
            } else {
                self.advanceToNextChapterIfPossible()
            }
        }
    }
}

extension SpeechTTSManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if self.isTestSpeakingSystemVoice {
                self.isTestSpeakingSystemVoice = false
                return
            }
            guard self.isActive, self.config.mode == .systemOffline else { return }
            if self.currentSegmentIndex + 1 < self.segments.count {
                self.playSegment(at: self.currentSegmentIndex + 1)
            } else {
                self.advanceToNextChapterIfPossible()
            }
        }
    }
}
