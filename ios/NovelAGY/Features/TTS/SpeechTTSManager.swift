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
    case off = "关闭", endOfChapter = "播完本章", min15 = "15 分钟", min30 = "30 分钟", min45 = "45 分钟", min60 = "60 分钟"
    var id: String { rawValue }
    var seconds: TimeInterval? {
        switch self {
        case .off, .endOfChapter: return nil
        case .min15: return 900; case .min30: return 1800; case .min45: return 2700; case .min60: return 3600
        }
    }
}

enum SpeechTTSError: LocalizedError {
    case invalidEndpoint, missingAPIKey, httpError(Int, String), emptyAudio

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "朗读接口地址无效，请在朗读引擎设置中检查"
        case .missingAPIKey: return "请先在朗读引擎设置中填写 Fish Studio API Key"
        case .httpError(402, _): return "HTTP 402（余额不足）：请切换免费模型 s3-pro-free、充值余额，或改用系统语音/自建接口"
        case .httpError(401, _): return "HTTP 401（鉴权失败）：请检查 Fish Studio API Key 是否填写正确"
        case .httpError(let code, let body): return body.isEmpty ? "朗读服务返回 HTTP \(code)" : "HTTP \(code)：\(body)"
        case .emptyAudio: return "朗读接口返回空音频"
        }
    }
}

@MainActor
final class SpeechTTSManager: NSObject, ObservableObject {
    @Published var config: TTSConfig { didSet { persistConfig(markUpdated: !isApplyingRemoteConfig) } }
    @Published var isActive = false
    @Published var isPlaying = false
    @Published var isSynthesizing = false
    @Published var lastError: String?
    @Published var currentProjectId = ""
    @Published var currentChapterId = ""
    @Published var currentChapterTitle = ""
    @Published var currentSegmentIndex = 0
    @Published var totalSegments = 0
    @Published var currentSegmentRange: NSRange?
    @Published var sleepTimerOption: TTSSleepTimerOption = .off
    @Published var sleepRemainingSeconds: Int?
    @Published var isPlayingOfflineAudio = false
    @Published var offlineVoiceName = ""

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
    private let cacheDir: URL
    private var segments: [TTSSegment] = []
    private var offlineSegments: [AudiobookSegment] = []
    private var audioPlayer: AVAudioPlayer?
    private var _speechSynthesizer: AVSpeechSynthesizer?
    private var speechGenerationId = 0
    private var isTestSpeakingSystemVoice = false
    private var isAudioSessionConfigured = false
    private var shouldResumeAfterInterruption = false

    private var playbackTask, offlineTrackTask, sleepTimerTask: Task<Void, Never>?
    private var prefetchTasks: [Int: Task<URL, Error>] = [:]
    private var audioSessionObservers: [NSObjectProtocol] = []

    private var speechSynthesizer: AVSpeechSynthesizer {
        if let existing = _speechSynthesizer { return existing }
        let synth = AVSpeechSynthesizer()
        synth.delegate = self
        _speechSynthesizer = synth
        return synth
    }

    override init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: cfg)

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("novelagy_tts_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        self.cacheDir = tmp

        // 优先读 UserDefaults；删 App 重装后自动从 Keychain 恢复完整预设与自建端口
        if let data = UserDefaults.standard.data(forKey: configKey),
           let decoded = try? JSONDecoder().decode(TTSConfig.self, from: data) {
            self.config = decoded
            self.configUpdatedAt = UserDefaults.standard.double(forKey: configUpdatedAtKey)
        } else if let kcData = KeychainStore.load(forKey: configKeychainKey).data(using: .utf8),
                  let env = try? JSONDecoder().decode(TTSConfigSyncEnvelope.self, from: kcData) {
            self.config = env.config
            self.configUpdatedAt = env.updatedAt
            if let cfgData = try? JSONEncoder().encode(env.config) {
                UserDefaults.standard.set(cfgData, forKey: configKey)
                UserDefaults.standard.set(env.updatedAt, forKey: configUpdatedAtKey)
            }
        } else if let kcData = KeychainStore.load(forKey: configKeychainKey).data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(TTSConfig.self, from: kcData) {
            self.config = decoded
            self.configUpdatedAt = 0
        } else {
            self.config = .default
            self.configUpdatedAt = 0
        }

        super.init()
        setupRemoteCommandCenter()
        setupAudioSessionNotifications()
    }

    deinit {
        audioSessionObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    // MARK: - Keychain 密钥与跨重装配置持久化

    var officialAPIKey: String {
        get { KeychainStore.load(forKey: officialKeychainKey) }
        set { KeychainStore.save(newValue, forKey: officialKeychainKey) }
    }

    var selfHostedAPIKey: String {
        get { KeychainStore.load(forKey: selfHostedKeychainKey) }
        set { KeychainStore.save(newValue, forKey: selfHostedKeychainKey) }
    }

    var activeAPIKey: String { config.mode == .fishOfficial ? officialAPIKey : selfHostedAPIKey }

    private func persistConfig(markUpdated: Bool) {
        let ts = markUpdated ? Date().timeIntervalSince1970 : configUpdatedAt
        if markUpdated { configUpdatedAt = ts }
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: configKey)
            UserDefaults.standard.set(ts, forKey: configUpdatedAtKey)
        }
        if let envData = try? JSONEncoder().encode(TTSConfigSyncEnvelope(config: config, updatedAt: ts)),
           let envStr = String(data: envData, encoding: .utf8) {
            KeychainStore.save(envStr, forKey: configKeychainKey)
        }
        if markUpdated { onConfigChanged?(config, ts) }
    }

    func applyRemoteConfig(_ remote: TTSConfig, updatedAt: Double) {
        isApplyingRemoteConfig = true
        configUpdatedAt = updatedAt
        config = remote
        isApplyingRemoteConfig = false
    }

    func seedSelfHostedBaseURLIfEmpty(_ url: String) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, config.selfHostedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        config.selfHostedBaseURL = trimmed
    }

    struct SystemVoiceOption: Identifiable, Hashable, Sendable {
        let id, name, language, qualityTag: String
    }

    private static var cachedSystemVoices: [SystemVoiceOption]?

    static func loadChineseSystemVoicesAsync() async -> [SystemVoiceOption] {
        if let cached = cachedSystemVoices { return cached }
        let voices: [SystemVoiceOption] = await Task.detached(priority: .userInitiated) {
            AVSpeechSynthesisVoice.speechVoices()
                .filter { $0.language.lowercased().hasPrefix("zh") }
                .sorted { a, b in
                    if a.quality.rawValue != b.quality.rawValue { return a.quality.rawValue > b.quality.rawValue }
                    if a.language != b.language { return a.language == "zh-CN" || (b.language != "zh-CN" && a.language < b.language) }
                    return a.name < b.name
                }
                .prefix(16)
                .map { v in
                    let tag = v.quality == .premium ? " · 优质" : (v.quality == .enhanced ? " · 增强" : "")
                    return SystemVoiceOption(id: v.identifier, name: v.name, language: v.language, qualityTag: tag)
                }
        }.value
        cachedSystemVoices = voices
        return voices
    }

    // MARK: - 启动与播放控制

    private func beginChapterSession(projectId: String, chapter: ChapterDetail, builtSegments: [TTSSegment], startCharOffset: Int) -> Int {
        currentProjectId = projectId; currentChapterId = chapter.id; currentChapterTitle = chapter.title
        segments = builtSegments; totalSegments = builtSegments.count
        let startIdx = segmentIndex(forCharOffset: startCharOffset)
        currentSegmentIndex = startIdx; currentSegmentRange = builtSegments[startIdx].globalRange
        isActive = true
        configureAudioSessionForBackgroundPlayback()
        return startIdx
    }

    func startReading(projectId: String, chapter: ChapterDetail, startCharOffset: Int = 0) {
        stopInternal(deactivateSession: false); lastError = nil
        let built = Self.buildSegments(from: chapter.content)
        guard !built.isEmpty else { lastError = "当前章节没有可朗读的文本"; return }
        let startIdx = beginChapterSession(projectId: projectId, chapter: chapter, builtSegments: built, startCharOffset: startCharOffset)
        playSegment(at: startIdx)
    }

    func startOfflineAudiobook(projectId: String, chapter: ChapterDetail, manifest: AudiobookManifest, audioURL: URL, startCharOffset: Int = 0) {
        stopInternal(deactivateSession: false); lastError = nil
        guard !manifest.segments.isEmpty else { lastError = "离线配音时间轴为空"; return }
        do {
            let player = try AVAudioPlayer(contentsOf: audioURL)
            player.delegate = self; player.enableRate = true
            player.rate = Float(max(0.5, min(2.0, config.speed))); player.prepareToPlay()

            offlineSegments = manifest.segments; isPlayingOfflineAudio = true
            offlineVoiceName = manifest.voice; audioPlayer = player; isSynthesizing = false
            let built = manifest.segments.map { TTSSegment(id: $0.id, text: $0.text ?? "", globalRange: $0.globalRange) }
            let startIdx = beginChapterSession(projectId: projectId, chapter: chapter, builtSegments: built, startCharOffset: startCharOffset)

            player.currentTime = Double(max(0, manifest.segments[startIdx].startMs)) / 1000.0
            player.play(); isPlaying = true
            startOfflineTimelineTracking(); updateNowPlayingInfo()
        } catch {
            isPlayingOfflineAudio = false; lastError = "离线音频加载失败：\(error.localizedDescription)"
        }
    }

    func jumpToOffset(_ charOffset: Int) {
        guard isActive, !segments.isEmpty else { return }
        let idx = segmentIndex(forCharOffset: charOffset)
        isPlayingOfflineAudio ? seekOfflineSegment(at: idx) : playSegment(at: idx)
    }

    private func seekOfflineSegment(at index: Int) {
        guard isPlayingOfflineAudio, offlineSegments.indices.contains(index), let player = audioPlayer else { return }
        let seg = offlineSegments[index]
        currentSegmentIndex = index; currentSegmentRange = seg.globalRange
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
                guard !Task.isCancelled, let self, self.isActive, self.isPlayingOfflineAudio, let player = self.audioPlayer else { break }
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

    /// O(log N) 二分查找当前毫秒命中的离线段落
    private func offlineSegmentIndex(forMs ms: Int) -> Int? {
        guard !offlineSegments.isEmpty else { return nil }
        var lo = 0, hi = offlineSegments.count - 1, ans = 0
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if offlineSegments[mid].startMs <= ms { ans = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        return ans
    }

    /// O(log N) 二分查找字符偏移所属或紧随其后的段落
    private func segmentIndex(forCharOffset offset: Int) -> Int {
        guard !segments.isEmpty else { return 0 }
        let target = max(0, offset)
        var lo = 0, hi = segments.count - 1, ans = segments.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if NSMaxRange(segments[mid].globalRange) > target { ans = mid; hi = mid - 1 } else { lo = mid + 1 }
        }
        return ans
    }

    private func pauseActiveEngine() {
        playbackTask?.cancel()
        if !isPlayingOfflineAudio && config.mode == .systemOffline {
            speechSynthesizer.pauseSpeaking(at: .immediate)
        } else {
            audioPlayer?.pause()
        }
        isPlaying = false
        updateNowPlayingInfo()
    }

    private func resumeActiveEngine(restartIfMissing: Bool) {
        configureAudioSessionForBackgroundPlayback()
        if !isPlayingOfflineAudio && config.mode == .systemOffline {
            if speechSynthesizer.isPaused {
                speechSynthesizer.continueSpeaking(); isPlaying = true; updateNowPlayingInfo()
            } else if restartIfMissing {
                playSegment(at: currentSegmentIndex)
            }
        } else if let player = audioPlayer {
            player.play(); isPlaying = true; updateNowPlayingInfo()
        } else if restartIfMissing && !isPlayingOfflineAudio {
            playSegment(at: currentSegmentIndex)
        }
    }

    func togglePlayPause() {
        guard isActive else { return }
        isPlaying ? pauseActiveEngine() : resumeActiveEngine(restartIfMissing: true)
    }

    func nextSegment() {
        guard isActive else { return }
        if currentSegmentIndex + 1 < segments.count {
            isPlayingOfflineAudio ? seekOfflineSegment(at: currentSegmentIndex + 1) : playSegment(at: currentSegmentIndex + 1)
        } else {
            advanceToNextChapterIfPossible()
        }
    }

    func previousSegment() {
        guard isActive else { return }
        let target = max(0, currentSegmentIndex - 1)
        isPlayingOfflineAudio ? seekOfflineSegment(at: target) : playSegment(at: target)
    }

    func updateSpeed(_ newSpeed: Double) {
        let clamped = max(0.5, min(2.0, newSpeed))
        config.speed = clamped
        if isPlayingOfflineAudio, let player = audioPlayer {
            player.enableRate = true; player.rate = Float(clamped); return
        }
        cancelAllPrefetch()
        if isActive && isPlaying {
            config.mode == .systemOffline ? playSegment(at: currentSegmentIndex) : prefetchAhead(from: currentSegmentIndex)
        }
    }

    func setSleepTimer(_ option: TTSSleepTimerOption) {
        sleepTimerOption = option
        sleepTimerTask?.cancel(); sleepTimerTask = nil; sleepRemainingSeconds = nil
        guard let totalSecs = option.seconds else { return }
        sleepRemainingSeconds = Int(totalSecs)
        sleepTimerTask = Task { [weak self] in
            var left = Int(totalSecs)
            while left > 0 && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                left -= 1
                self?.sleepRemainingSeconds = left
            }
            guard !Task.isCancelled, let self else { return }
            self.stop(); self.sleepTimerOption = .off; self.sleepRemainingSeconds = nil
        }
    }

    func stop() { stopInternal(deactivateSession: true) }

    private func stopInternal(deactivateSession: Bool) {
        playbackTask?.cancel(); playbackTask = nil
        offlineTrackTask?.cancel(); offlineTrackTask = nil
        cancelAllPrefetch()
        speechGenerationId &+= 1
        isTestSpeakingSystemVoice = false
        if let synth = _speechSynthesizer, synth.isSpeaking || synth.isPaused { synth.stopSpeaking(at: .immediate) }
        audioPlayer?.stop(); audioPlayer = nil
        offlineSegments = []; isPlayingOfflineAudio = false; offlineVoiceName = ""
        isPlaying = false; isSynthesizing = false; isActive = false; currentSegmentRange = nil

        if deactivateSession {
            sleepTimerTask?.cancel(); sleepTimerTask = nil; sleepRemainingSeconds = nil
            isAudioSessionConfigured = false
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            DispatchQueue.global(qos: .utility).async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    // MARK: - 试听与官方音色拉取

    func testSpeak(sampleText: String = "你好，这是 NovelAGY 朗读试听，当前语音引擎已就绪。") async throws {
        configureAudioSessionForBackgroundPlayback()
        if config.mode == .systemOffline {
            speechGenerationId &+= 1; isTestSpeakingSystemVoice = true
            if speechSynthesizer.isSpeaking || speechSynthesizer.isPaused { speechSynthesizer.stopSpeaking(at: .immediate) }
            speechSynthesizer.speak(makeSystemUtterance(text: sampleText))
            return
        }
        let fileURL = try await synthesizeFishAudioFile(for: sampleText)
        let player = try AVAudioPlayer(contentsOf: fileURL)
        audioPlayer?.stop(); audioPlayer = player
        player.prepareToPlay(); player.play()
    }

    func fetchOfficialVoiceModels() async throws -> [TTSVoicePreset] {
        guard let url = config.activeReferencesListURL else { throw SpeechTTSError.invalidEndpoint }
        let key = activeAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.mode == .fishOfficial && key.isEmpty { throw SpeechTTSError.missingAPIKey }

        var req = URLRequest(url: url)
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw SpeechTTSError.httpError(0, "无效响应") }
        guard (200...299).contains(http.statusCode) else {
            throw SpeechTTSError.httpError(http.statusCode, String((String(data: data, encoding: .utf8) ?? "").prefix(200)))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let items = (obj["items"] as? [[String: Any]]) ?? (obj["data"] as? [[String: Any]]) ?? []
        return items.compactMap { item in
            let refId = (item["_id"] as? String) ?? (item["id"] as? String) ?? ""
            guard !refId.isEmpty else { return nil }
            let title = (item["title"] as? String) ?? (item["name"] as? String) ?? "未命名音色"
            return TTSVoicePreset(id: refId, name: title, referenceId: refId, model: config.officialModel)
        }
    }

    // MARK: - 内部逐句播放、纯标点静默跳过与预取

    private func makeSystemUtterance(text: String) -> AVSpeechUtterance {
        let u = AVSpeechUtterance(string: text)
        if !config.systemVoiceIdentifier.isEmpty, let v = AVSpeechSynthesisVoice(identifier: config.systemVoiceIdentifier) { u.voice = v }
        else if let zh = AVSpeechSynthesisVoice(language: "zh-CN") { u.voice = zh }
        let mapped = Float(AVSpeechUtteranceDefaultSpeechRate) + Float(config.speed - 1.0) * 0.16
        u.rate = max(AVSpeechUtteranceMinimumSpeechRate, min(0.68, mapped))
        u.postUtteranceDelay = 0.08
        return u
    }

    /// 含汉字/字母/数字才发声；纯省略号、纯标点/分割线静默跳过，防止 TTS 模型瞎念
    static func hasSpeakableContent(_ text: String) -> Bool {
        let speakable = CharacterSet.letters.union(.decimalDigits)
        return text.unicodeScalars.contains { speakable.contains($0) }
    }

    private func playSegment(at index: Int) {
        guard segments.indices.contains(index) else { advanceToNextChapterIfPossible(); return }
        playbackTask?.cancel(); audioPlayer?.stop(); audioPlayer = nil
        speechGenerationId &+= 1; isTestSpeakingSystemVoice = false
        if let synth = _speechSynthesizer, synth.isSpeaking || synth.isPaused { synth.stopSpeaking(at: .immediate) }

        currentSegmentIndex = index; currentSegmentRange = segments[index].globalRange; lastError = nil

        if !Self.hasSpeakableContent(segments[index].text) {
            isSynthesizing = false; isPlaying = true; updateNowPlayingInfo()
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
            isSynthesizing = false; isPlaying = true
            configureAudioSessionForBackgroundPlayback()
            speechSynthesizer.speak(makeSystemUtterance(text: segments[index].text))
            updateNowPlayingInfo()
            return
        }

        isSynthesizing = true; updateNowPlayingInfo(); prefetchAhead(from: index)
        playbackTask = Task { [weak self] in
            guard let self else { return }
            do {
                let fileURL = try await self.audioFileForSegment(at: index)
                guard !Task.isCancelled else { return }
                let player = try AVAudioPlayer(contentsOf: fileURL)
                player.delegate = self; player.prepareToPlay()
                self.audioPlayer = player; self.isSynthesizing = false; self.isPlaying = true
                player.play(); self.updateNowPlayingInfo()
            } catch {
                guard !Task.isCancelled else { return }
                self.cancelAllPrefetch(); self.isSynthesizing = false; self.isPlaying = false
                self.lastError = error.localizedDescription; self.updateNowPlayingInfo()
            }
        }
    }

    private func prefetchAhead(from currentIndex: Int) {
        guard config.mode == .fishOfficial || config.mode == .fishSelfHosted else { return }
        var targets: [Int] = [], cursor = currentIndex + 1
        while cursor < segments.count && targets.count < 2 {
            if Self.hasSpeakableContent(segments[cursor].text) { targets.append(cursor) }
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
        if let task = prefetchTasks.removeValue(forKey: index) { return try await task.value }
        return try await synthesizeFishAudioFile(for: segments[index].text)
    }

    private func cancelAllPrefetch() {
        prefetchTasks.values.forEach { $0.cancel() }
        prefetchTasks.removeAll()
    }

    private func advanceToNextChapterIfPossible() {
        if sleepTimerOption == .endOfChapter { stop(); sleepTimerOption = .off; return }
        guard let nextProvider = onRequestNextChapter else { stop(); return }
        isSynthesizing = true
        playbackTask = Task { [weak self] in
            guard let self, let pack = await nextProvider(), !Task.isCancelled else { self?.stop(); return }
            if let (manifest, audioURL) = pack.offline {
                self.startOfflineAudiobook(projectId: self.currentProjectId, chapter: pack.chapter, manifest: manifest, audioURL: audioURL)
            } else if self.config.mode == .offlineAudiobook {
                self.stop(); self.lastError = "下一章尚未生成离线配音"
            } else {
                self.startReading(projectId: self.currentProjectId, chapter: pack.chapter)
            }
        }
    }

    // MARK: - Fish Studio / 自建 Fish Speech HTTP 合成

    private func synthesizeFishAudioFile(for text: String) async throws -> URL {
        guard let endpoint = config.activeEndpointURL else { throw SpeechTTSError.invalidEndpoint }
        let key = activeAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.mode == .fishOfficial && key.isEmpty { throw SpeechTTSError.missingAPIKey }

        let cacheKey = "\(config.mode.rawValue)|\(endpoint.absoluteString)|\(config.officialModel)|\(config.activeReferenceId)|\(String(format: "%.2f", config.speed))|\(String(format: "%.1f", config.volume))|\(config.normalizeLoudness)|\(text)"
        let digest = SHA256.hash(data: Data(cacheKey.utf8)).map { String(format: "%02x", $0) }.joined()
        let cachedFile = cacheDir.appendingPathComponent("\(digest).\(config.format)")
        if FileManager.default.fileExists(atPath: cachedFile.path),
           let size = (try? FileManager.default.attributesOfItem(atPath: cachedFile.path)[.size]) as? Int, size > 256 {
            return cachedFile
        }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        if config.mode == .fishOfficial {
            let m = config.officialModel.trimmingCharacters(in: .whitespacesAndNewlines)
            req.setValue(m.isEmpty ? "s3-pro" : m, forHTTPHeaderField: "model")
        }
        var body: [String: Any] = [
            "text": text, "format": config.format.isEmpty ? "mp3" : config.format,
            "temperature": config.temperature, "top_p": config.topP,
            "prosody": ["speed": config.speed, "volume": config.volume, "normalize_loudness": config.normalizeLoudness]
        ]
        let refId = config.activeReferenceId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !refId.isEmpty { body["reference_id"] = refId }
        if config.mode == .fishSelfHosted { body["streaming"] = false }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw SpeechTTSError.httpError(0, "无效的 HTTP 响应") }
        guard (200...299).contains(http.statusCode) else {
            throw SpeechTTSError.httpError(http.statusCode, String((String(data: data, encoding: .utf8) ?? "").prefix(240)))
        }
        guard data.count > 128 else { throw SpeechTTSError.emptyAudio }
        try data.write(to: cachedFile, options: .atomic)
        trimCacheIfNeeded()
        return cachedFile
    }

    private func trimCacheIfNeeded() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles),
              files.count > 60 else { return }
        let sorted = files.sorted {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        sorted.prefix(files.count - 40).forEach { try? FileManager.default.removeItem(at: $0) }
    }

    // MARK: - 文本切片（100% 保留原文 NSRange 对齐）

    static func buildSegments(from rawContent: String, maxChunkLength: Int = 220) -> [TTSSegment] {
        let ns = rawContent.replacingOccurrences(of: "\r\n", with: "\n") as NSString
        let breakers: Set<unichar> = [0x3002, 0xFF01, 0xFF1F, 0xFF1B, 0x002E, 0x0021, 0x003F]
        var result: [TTSSegment] = [], scanLoc = 0, segId = 0

        while scanLoc < ns.length {
            let lineRange = ns.lineRange(for: NSRange(location: scanLoc, length: 0))
            scanLoc = NSMaxRange(lineRange)
            let rawLine = ns.substring(with: lineRange)
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let inner = (rawLine as NSString).range(of: trimmed)
            let baseLoc = lineRange.location + (inner.location == NSNotFound ? 0 : inner.location)
            let tns = trimmed as NSString
            var subStart = 0
            while subStart < tns.length {
                let remain = tns.length - subStart
                var splitEnd = min(tns.length, subStart + maxChunkLength)
                if remain > maxChunkLength {
                    for idx in stride(from: splitEnd - 1, to: subStart + maxChunkLength / 2, by: -1) where breakers.contains(tns.character(at: idx)) {
                        splitEnd = idx + 1; break
                    }
                }
                let len = splitEnd - subStart
                let sub = tns.substring(with: NSRange(location: subStart, length: len)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !sub.isEmpty {
                    result.append(TTSSegment(id: segId, text: sub, globalRange: NSRange(location: baseLoc + subStart, length: len)))
                    segId += 1
                }
                subStart = splitEnd
            }
        }
        return result
    }

    // MARK: - 后台音频会话与锁屏控播

    private func configureAudioSessionForBackgroundPlayback() {
        guard !isAudioSessionConfigured else { return }
        isAudioSessionConfigured = true
        DispatchQueue.global(qos: .userInitiated).async {
            let s = AVAudioSession.sharedInstance()
            try? s.setCategory(.playback, mode: .spokenAudio, options: [])
            try? s.setActive(true)
        }
    }

    private func bindRemote(_ cmd: MPRemoteCommand, _ action: @escaping @MainActor (SpeechTTSManager) -> Void) {
        cmd.isEnabled = true
        cmd.addTarget { [weak self] _ in
            Task { @MainActor in if let self { action(self) } }
            return .success
        }
    }

    private func setupRemoteCommandCenter() {
        let c = MPRemoteCommandCenter.shared()
        bindRemote(c.playCommand) { if $0.isActive && !$0.isPlaying { $0.togglePlayPause() } }
        bindRemote(c.pauseCommand) { if $0.isActive && $0.isPlaying { $0.togglePlayPause() } }
        bindRemote(c.togglePlayPauseCommand) { $0.togglePlayPause() }
        bindRemote(c.nextTrackCommand) { $0.nextSegment() }
        bindRemote(c.previousTrackCommand) { $0.previousSegment() }
    }

    private func setupAudioSessionNotifications() {
        let nc = NotificationCenter.default
        let interruptObs = nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let info = note.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                switch type {
                case .began:
                    self.shouldResumeAfterInterruption = self.isPlaying
                    if self.isPlaying { self.pauseActiveEngine() }
                case .ended:
                    let opts = AVAudioSession.InterruptionOptions(rawValue: (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0)
                    if self.shouldResumeAfterInterruption && opts.contains(.shouldResume) && self.isActive {
                        self.resumeActiveEngine(restartIfMissing: false)
                    }
                    self.shouldResumeAfterInterruption = false
                @unknown default: break
                }
            }
        }
        let routeObs = nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            Task { @MainActor in if self.isPlaying { self.pauseActiveEngine() } }
        }
        audioSessionObservers = [interruptObs, routeObs]
    }

    private func updateNowPlayingInfo() {
        guard isActive else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        let label = isPlayingOfflineAudio ? "离线配音(\(offlineVoiceName))" : config.mode.displayName
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentChapterTitle.isEmpty ? currentProjectId : currentChapterTitle,
            MPMediaItemPropertyArtist: currentProjectId,
            MPMediaItemPropertyAlbumTitle: "第 \(currentSegmentIndex + 1) / \(max(1, totalSegments)) 段 · \(label)",
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let player = audioPlayer {
            info[MPMediaItemPropertyPlaybackDuration] = player.duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = player.currentTime
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    private func advanceAfterSegmentFinish() {
        currentSegmentIndex + 1 < segments.count ? playSegment(at: currentSegmentIndex + 1) : advanceToNextChapterIfPossible()
    }
}

extension SpeechTTSManager: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.isActive else { return }
            if self.isPlayingOfflineAudio { self.advanceToNextChapterIfPossible(); return }
            if self.config.mode != .systemOffline { self.advanceAfterSegmentFinish() }
        }
    }
}

extension SpeechTTSManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            if self.isTestSpeakingSystemVoice { self.isTestSpeakingSystemVoice = false; return }
            if self.isActive, self.config.mode == .systemOffline { self.advanceAfterSegmentFinish() }
        }
    }
}
