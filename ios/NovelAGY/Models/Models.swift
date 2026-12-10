import Foundation

struct ServerPairing: Codable, Equatable {
    let host: String
    let port: Int
    let token: String
    let name: String
    let scheme: String?
    let basePath: String?

    enum CodingKeys: String, CodingKey {
        case host, port, token, name, scheme
        case basePath = "base_path"
    }

    init(host: String, port: Int, token: String, name: String, scheme: String? = nil, basePath: String? = nil) {
        self.host = host
        self.port = port
        self.token = token
        self.name = name
        self.scheme = scheme
        self.basePath = basePath
    }

    var effectiveScheme: String {
        let s = (scheme ?? "http").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return s == "https" ? "https" : "http"
    }

    var wsScheme: String {
        effectiveScheme == "https" ? "wss" : "ws"
    }

    var normalizedBasePath: String {
        var raw = (basePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        if raw.isEmpty { return "" }
        return raw.hasPrefix("/") ? raw : "/\(raw)"
    }

    private var portSuffix: String {
        if (effectiveScheme == "https" && port == 443) || (effectiveScheme == "http" && port == 80) {
            return ""
        }
        return ":\(port)"
    }

    var baseURLString: String {
        "\(effectiveScheme)://\(host)\(portSuffix)\(normalizedBasePath)"
    }

    func wsURLString(token: String) -> String {
        let encodedToken = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        return "\(wsScheme)://\(host)\(portSuffix)\(normalizedBasePath)/ws?token=\(encodedToken)"
    }

    var displayAddress: String {
        "\(host)\(portSuffix)\(normalizedBasePath)"
    }
}

struct NovelProject: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let chapterCount: Int
    let hasLoreDir: Bool
    let hasStyleDir: Bool
    let updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case id, name
        case chapterCount = "chapter_count"
        case hasLoreDir = "has_lore_dir"
        case hasStyleDir = "has_style_dir"
        case updatedAt = "updated_at"
    }
}

struct ChapterSummary: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let relPath: String
    let charCount: Int
    let updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case id, title
        case relPath = "rel_path"
        case charCount = "char_count"
        case updatedAt = "updated_at"
    }
}

struct ChapterDetail: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let relPath: String
    let charCount: Int
    let updatedAt: Double
    let content: String

    enum CodingKeys: String, CodingKey {
        case id, title, content
        case relPath = "rel_path"
        case charCount = "char_count"
        case updatedAt = "updated_at"
    }
}

struct ConversationSummary: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    let agyConversationId: String?
    let createdAt: Double
    let updatedAt: Double
    let messageCount: Int

    enum CodingKeys: String, CodingKey {
        case id, title
        case agyConversationId = "agy_conversation_id"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case messageCount = "message_count"
    }
}

struct ExcerptContext: Codable, Hashable {
    let chapterId: String
    let chapterTitle: String
    let selectedText: String
    let contextBefore: String
    let contextAfter: String
    let instruction: String

    enum CodingKeys: String, CodingKey {
        case chapterId = "chapter_id"
        case chapterTitle = "chapter_title"
        case selectedText = "selected_text"
        case contextBefore = "context_before"
        case contextAfter = "context_after"
        case instruction
    }
}

struct ToolCallItem: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    var argsSummary: String
    var isCompleted: Bool
    var isSuccess: Bool

    init(id: String, name: String, argsSummary: String = "", isCompleted: Bool = false, isSuccess: Bool = true) {
        self.id = id.isEmpty ? UUID().uuidString : id
        self.name = name
        self.argsSummary = argsSummary
        self.isCompleted = isCompleted
        self.isSuccess = isSuccess
    }
}

struct SubagentTaskItem: Codable, Identifiable, Hashable {
    let id: String
    var role: String
    var summary: String
    var status: String // "running" | "completed" | "failed"
}

struct ChatMessageItem: Identifiable, Hashable {
    let id: String
    let role: String // "user" | "assistant"
    var text: String
    var thought: String
    var toolCalls: [ToolCallItem]
    var subagents: [SubagentTaskItem]
    var excerptContext: ExcerptContext?
    var attachmentNames: [String]
    var isStreaming: Bool
    let timestamp: Double
}

struct AGYModelOption: Codable, Identifiable, Hashable {
    let id: String
    let name: String
}

struct UploadedAttachment: Codable, Identifiable, Hashable {
    var id: String { path }
    let filename: String
    let originalName: String
    let path: String
    let size: Int
    let extractedPaths: [String]?

    enum CodingKeys: String, CodingKey {
        case filename, path, size
        case originalName = "original_name"
        case extractedPaths = "extracted_paths"
    }
}

struct RewriteDraft: Identifiable, Equatable {
    let id = UUID()
    let projectId: String
    let excerpt: ExcerptContext
}

struct BookmarkItem: Codable, Identifiable, Hashable {
    let id: String
    let chapterId: String
    let chapterTitle: String
    let charOffset: Int
    let excerpt: String
    let createdAt: Double
}

struct SearchResultItem: Codable, Identifiable, Hashable {
    var id: String { "\(chapterId)#\(offset)" }
    let chapterId: String
    let chapterTitle: String
    let offset: Int
    let length: Int
    let snippet: String

    enum CodingKeys: String, CodingKey {
        case offset, length, snippet
        case chapterId = "chapter_id"
        case chapterTitle = "chapter_title"
    }
}

struct GlobalReplaceResult: Codable {
    let replacedCount: Int
    let modifiedChapters: [String]

    enum CodingKeys: String, CodingKey {
        case replacedCount = "replaced_count"
        case modifiedChapters = "modified_chapters"
    }
}

struct SavedReadingPosition: Equatable {
    let chapterId: String
    let charOffset: Int
}

struct ImportedBookResponse: Codable {
    let project: NovelProject
    let importedChapters: Int

    enum CodingKeys: String, CodingKey {
        case project
        case importedChapters = "imported_chapters"
    }
}

// MARK: - 朗读引擎配置模型（支持系统离线语音 / Fish Studio 官方 / 自建 Fish Speech）

enum TTSProviderMode: String, Codable, CaseIterable, Identifiable {
    case systemOffline = "system_offline"
    case fishOfficial = "fish_official"
    case fishSelfHosted = "fish_self_hosted"
    case offlineAudiobook = "offline_audiobook"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .systemOffline: return "系统语音"
        case .fishOfficial: return "Fish 官方"
        case .fishSelfHosted: return "自建接口"
        case .offlineAudiobook: return "离线配音"
        }
    }
}

struct TTSVoicePreset: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var referenceId: String
    var model: String

    init(id: String = UUID().uuidString, name: String, referenceId: String, model: String = "s3-pro") {
        self.id = id
        self.name = name
        self.referenceId = referenceId
        self.model = model
    }
}

struct TTSConfig: Codable, Equatable {
    var mode: TTSProviderMode
    var systemVoiceIdentifier: String
    var officialBaseURL: String
    var selfHostedBaseURL: String
    var officialModel: String
    var referenceId: String
    var selfHostedReferenceId: String
    var format: String
    var speed: Double
    var volume: Double
    var normalizeLoudness: Bool
    var temperature: Double
    var topP: Double
    var presets: [TTSVoicePreset]
    var selfHostedPresets: [TTSVoicePreset]

    static let defaultModels: [String] = ["s3-pro-free", "s3-pro", "s2-pro", "s1", "speech-1.6"]

    static let `default` = TTSConfig(
        mode: .systemOffline,
        systemVoiceIdentifier: "",
        officialBaseURL: "https://api.fish.audio",
        selfHostedBaseURL: "",
        officialModel: "s3-pro",
        referenceId: "",
        selfHostedReferenceId: "",
        format: "mp3",
        speed: 1.0,
        volume: 0.0,
        normalizeLoudness: true,
        temperature: 0.7,
        topP: 0.7,
        presets: [],
        selfHostedPresets: []
    )

    init(
        mode: TTSProviderMode,
        systemVoiceIdentifier: String,
        officialBaseURL: String,
        selfHostedBaseURL: String,
        officialModel: String,
        referenceId: String,
        selfHostedReferenceId: String = "",
        format: String,
        speed: Double,
        volume: Double,
        normalizeLoudness: Bool,
        temperature: Double,
        topP: Double,
        presets: [TTSVoicePreset],
        selfHostedPresets: [TTSVoicePreset] = []
    ) {
        self.mode = mode
        self.systemVoiceIdentifier = systemVoiceIdentifier
        self.officialBaseURL = officialBaseURL
        self.selfHostedBaseURL = selfHostedBaseURL
        self.officialModel = officialModel
        self.referenceId = referenceId
        self.selfHostedReferenceId = selfHostedReferenceId
        self.format = format
        self.speed = speed
        self.volume = volume
        self.normalizeLoudness = normalizeLoudness
        self.temperature = temperature
        self.topP = topP
        self.presets = presets
        self.selfHostedPresets = selfHostedPresets
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = TTSConfig.default
        self.mode = (try? c.decode(TTSProviderMode.self, forKey: .mode)) ?? def.mode
        self.systemVoiceIdentifier = (try? c.decode(String.self, forKey: .systemVoiceIdentifier)) ?? def.systemVoiceIdentifier
        self.officialBaseURL = (try? c.decode(String.self, forKey: .officialBaseURL)) ?? def.officialBaseURL
        self.selfHostedBaseURL = (try? c.decode(String.self, forKey: .selfHostedBaseURL)) ?? def.selfHostedBaseURL
        self.officialModel = (try? c.decode(String.self, forKey: .officialModel)) ?? def.officialModel
        self.referenceId = (try? c.decode(String.self, forKey: .referenceId)) ?? def.referenceId
        self.selfHostedReferenceId = (try? c.decodeIfPresent(String.self, forKey: .selfHostedReferenceId)) ?? def.selfHostedReferenceId
        self.format = (try? c.decode(String.self, forKey: .format)) ?? def.format
        self.speed = (try? c.decode(Double.self, forKey: .speed)) ?? def.speed
        self.volume = (try? c.decode(Double.self, forKey: .volume)) ?? def.volume
        self.normalizeLoudness = (try? c.decode(Bool.self, forKey: .normalizeLoudness)) ?? def.normalizeLoudness
        self.temperature = (try? c.decode(Double.self, forKey: .temperature)) ?? def.temperature
        self.topP = (try? c.decode(Double.self, forKey: .topP)) ?? def.topP
        self.presets = (try? c.decode([TTSVoicePreset].self, forKey: .presets)) ?? def.presets
        self.selfHostedPresets = (try? c.decodeIfPresent([TTSVoicePreset].self, forKey: .selfHostedPresets)) ?? def.selfHostedPresets
    }

    /// 按当前模式分流：Fish 官方与自建接口各自独立存储当前音色 ID 与预设列表
    var activeReferenceId: String {
        get { mode == .fishSelfHosted ? selfHostedReferenceId : referenceId }
        set {
            if mode == .fishSelfHosted {
                selfHostedReferenceId = newValue
            } else {
                referenceId = newValue
            }
        }
    }

    var activePresets: [TTSVoicePreset] {
        get { mode == .fishSelfHosted ? selfHostedPresets : presets }
        set {
            if mode == .fishSelfHosted {
                selfHostedPresets = newValue
            } else {
                presets = newValue
            }
        }
    }

    var activeEndpointURL: URL? {
        let raw = (mode == .fishOfficial ? officialBaseURL : selfHostedBaseURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        var trimmed = raw
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        let lower = trimmed.lowercased()
        if lower.hasSuffix("/v1/tts") {
            return URL(string: trimmed)
        }
        if lower.hasSuffix("/v1") {
            return URL(string: trimmed + "/tts")
        }
        return URL(string: trimmed + "/v1/tts")
    }

    var activeReferencesListURL: URL? {
        let raw = officialBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        var base = raw
        while base.hasSuffix("/") {
            base.removeLast()
        }
        if base.lowercased().hasSuffix("/v1/tts") {
            base = String(base.dropLast("/v1/tts".count))
        } else if base.lowercased().hasSuffix("/v1") {
            base = String(base.dropLast("/v1".count))
        }
        return URL(string: base + "/model?self=true&page_size=50")
    }
}

// MARK: - 离线有声书与家宽沙盒 Colab 控制台模型

struct AudiobookSegment: Codable, Identifiable, Equatable {
    let id: Int
    let charStart: Int
    let charLen: Int
    let startMs: Int
    let endMs: Int
    let text: String?

    enum CodingKeys: String, CodingKey {
        case id, text
        case charStart = "char_start"
        case charLen = "char_len"
        case startMs = "start_ms"
        case endMs = "end_ms"
    }

    var globalRange: NSRange {
        NSRange(location: max(0, charStart), length: max(0, charLen))
    }
}

struct AudiobookManifest: Codable, Equatable {
    let version: Int
    let chapterId: String
    let chapterTitle: String
    let contentSha256: String?
    let voice: String
    let speed: Double
    let durationMs: Int
    let createdAt: Double?
    let segments: [AudiobookSegment]

    enum CodingKeys: String, CodingKey {
        case version, voice, speed, segments
        case chapterId = "chapter_id"
        case chapterTitle = "chapter_title"
        case contentSha256 = "content_sha256"
        case durationMs = "duration_ms"
        case createdAt = "created_at"
    }
}

struct AudiobookChapterSummary: Codable, Identifiable, Hashable {
    var id: String { chapterId }
    let chapterId: String
    let chapterTitle: String
    let voice: String
    let durationMs: Int
    let sizeBytes: Int
    let segmentCount: Int

    enum CodingKeys: String, CodingKey {
        case voice
        case chapterId = "chapter_id"
        case chapterTitle = "chapter_title"
        case durationMs = "duration_ms"
        case sizeBytes = "size_bytes"
        case segmentCount = "segment_count"
    }
}

struct AudiobookJobProgress: Codable, Equatable {
    let jobId: String
    let projectId: String
    let voice: String
    let totalChapters: Int
    let completedChapters: Int
    let currentChapterId: String
    let currentChapterTitle: String
    let currentSegment: Int
    let currentTotalSegments: Int
    let autoShutdownColab: Bool
    let status: String
    let message: String
    let error: String

    enum CodingKeys: String, CodingKey {
        case voice, status, message, error
        case jobId = "job_id"
        case projectId = "project_id"
        case totalChapters = "total_chapters"
        case completedChapters = "completed_chapters"
        case currentChapterId = "current_chapter_id"
        case currentChapterTitle = "current_chapter_title"
        case currentSegment = "current_segment"
        case currentTotalSegments = "current_total_segments"
        case autoShutdownColab = "auto_shutdown_colab"
    }

    var isRunning: Bool {
        status == "queued" || status == "starting_colab" || status == "running"
    }
}

struct AudiobookProjectStatus: Codable {
    let projectId: String
    let readyChapters: [AudiobookChapterSummary]
    let readyChapterIds: [String]
    let job: AudiobookJobProgress?

    enum CodingKeys: String, CodingKey {
        case job
        case projectId = "project_id"
        case readyChapters = "ready_chapters"
        case readyChapterIds = "ready_chapter_ids"
    }
}

struct ColabPublicConfig: Codable, Equatable {
    let notebookUrl: String
    let ttsBaseUrl: String
    let hasApiKey: Bool
    let apiKeyMasked: String
    let defaultVoice: String
    let keepBrowserAlive: Bool

    enum CodingKeys: String, CodingKey {
        case notebookUrl = "notebook_url"
        case ttsBaseUrl = "tts_base_url"
        case hasApiKey = "has_api_key"
        case apiKeyMasked = "api_key_masked"
        case defaultVoice = "default_voice"
        case keepBrowserAlive = "keep_browser_alive"
    }
}

struct ColabStatusResponse: Codable, Equatable {
    let online: Bool
    let powerState: String
    let powerMessage: String
    let gpuName: String
    let vramUsedMb: Int
    let vramTotalMb: Int
    let uptimeSec: Double
    let estimatedSessionCu: Double
    let cuBalance: Double?
    let estimatedRemainingCu: Double?
    let subscriptionTier: String
    let quotaCheckedAt: Double
    let voices: [String]
    let browserActive: Bool
    let vncRunning: Bool
    let config: ColabPublicConfig

    enum CodingKeys: String, CodingKey {
        case online, voices, config
        case powerState = "power_state"
        case powerMessage = "power_message"
        case gpuName = "gpu_name"
        case vramUsedMb = "vram_used_mb"
        case vramTotalMb = "vram_total_mb"
        case uptimeSec = "uptime_sec"
        case estimatedSessionCu = "estimated_session_cu"
        case cuBalance = "cu_balance"
        case estimatedRemainingCu = "estimated_remaining_cu"
        case subscriptionTier = "subscription_tier"
        case quotaCheckedAt = "quota_checked_at"
        case browserActive = "browser_active"
        case vncRunning = "vnc_running"
    }
}

struct CustomVoiceItem: Codable, Identifiable, Equatable, Hashable {
    var id: String { voiceId }
    let voiceId: String
    let displayName: String?
    let source: String?
    let filename: String
    let transcript: String
    let durationSec: Double
    let sizeBytes: Int
    let updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case filename, transcript, source
        case voiceId = "voice_id"
        case displayName = "display_name"
        case durationSec = "duration_sec"
        case sizeBytes = "size_bytes"
        case updatedAt = "updated_at"
    }

    var effectiveDisplayName: String {
        let d = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return d.isEmpty ? voiceId : d
    }

    var sourceLabel: String {
        switch source ?? "custom" {
        case "builtin": return "内置"
        case "public": return "公共"
        case "private": return "私有"
        default: return "自建"
        }
    }
}

// MARK: - 跨重装/跨设备云端用户状态同步模型

struct ReaderProgressRecord: Codable, Equatable {
    let chapterId: String
    let page: Int
    let charOffset: Int
    let updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case page
        case chapterId = "chapter_id"
        case charOffset = "char_offset"
        case updatedAt = "updated_at"
    }
}

struct BookmarkSyncBucket: Codable, Equatable {
    let items: [BookmarkItem]
    let updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case items
        case updatedAt = "updated_at"
    }
}

struct TTSConfigSyncEnvelope: Codable, Equatable {
    let config: TTSConfig
    let updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case config
        case updatedAt = "updated_at"
    }
}

struct ReaderThemeSyncState: Codable, Equatable {
    let mode: String
    let fontSize: Double
    let lineSpacing: Double
    let paragraphSpacing: Double
    let firstLineIndent: Bool
    let horizontalPadding: Double
    let pageTransition: String
    let autoPageTurnInterval: Double
    let updatedAt: Double

    enum CodingKeys: String, CodingKey {
        case mode
        case fontSize = "font_size"
        case lineSpacing = "line_spacing"
        case paragraphSpacing = "paragraph_spacing"
        case firstLineIndent = "first_line_indent"
        case horizontalPadding = "horizontal_padding"
        case pageTransition = "page_transition"
        case autoPageTurnInterval = "auto_page_turn_interval"
        case updatedAt = "updated_at"
    }
}

struct RemoteUserState: Codable, Equatable {
    let ttsConfig: TTSConfigSyncEnvelope?
    let readerTheme: ReaderThemeSyncState?
    let readerProgress: [String: ReaderProgressRecord]?
    let bookmarks: [String: BookmarkSyncBucket]?
    let updatedAt: Double?

    enum CodingKeys: String, CodingKey {
        case bookmarks
        case ttsConfig = "tts_config"
        case readerTheme = "reader_theme"
        case readerProgress = "reader_progress"
        case updatedAt = "updated_at"
    }
}

struct CloneVoiceResponse: Codable {
    let ok: Bool
    let voice: CustomVoiceItem
    let autoTranscribed: Bool
    let hotReloaded: Bool
    let message: String
    let voices: [CustomVoiceItem]

    enum CodingKeys: String, CodingKey {
        case ok, voice, message, voices
        case autoTranscribed = "auto_transcribed"
        case hotReloaded = "hot_reloaded"
    }
}

// MARK: - IGS（Immersive Galgame System）独立模式模型

enum AppRunMode: String, Codable, CaseIterable, Identifiable {
    case novel = "novel"
    case igs = "igs"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .novel: return "小说创作模式"
        case .igs: return "IGS 沉浸式 Galgame"
        }
    }

    var shortName: String {
        switch self {
        case .novel: return "小说模式"
        case .igs: return "IGS 模式"
        }
    }
}

struct IGSSessionSummary: Codable, Identifiable, Equatable, Hashable {
    let id: String
    let name: String
    let characterName: String
    let userName: String
    let messageCount: Int
    let worldCount: Int
    let updatedAt: Double
    let preview: String
    let avatarUrl: String

    enum CodingKeys: String, CodingKey {
        case id, name, preview
        case characterName = "character_name"
        case userName = "user_name"
        case messageCount = "message_count"
        case worldCount = "world_count"
        case updatedAt = "updated_at"
        case avatarUrl = "avatar_url"
    }
}

struct IGSVersionStatus: Codable, Equatable {
    let installed: Bool
    let version: String
    let name: String
    let entry: String
    let style: String
    let upstreamRepo: String
    let syncing: Bool
    let lastSyncedAt: Double
    let lastError: String

    enum CodingKeys: String, CodingKey {
        case installed, version, name, entry, style, syncing
        case upstreamRepo = "upstream_repo"
        case lastSyncedAt = "last_synced_at"
        case lastError = "last_error"
    }
}
