import Foundation

// MARK: - 共享编解码器（统一消除冗余 snake_case CodingKeys）

extension JSONDecoder {
    static let snakeCase: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
}

extension JSONEncoder {
    static let snakeCase: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()
}

// MARK: - 连接配对与核心业务模型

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
        self.host = host; self.port = port; self.token = token
        self.name = name; self.scheme = scheme; self.basePath = basePath
    }

    var effectiveScheme: String { (scheme ?? "http").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "https" ? "https" : "http" }
    var wsScheme: String { effectiveScheme == "https" ? "wss" : "ws" }

    var normalizedBasePath: String {
        var raw = (basePath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while raw.hasSuffix("/") { raw.removeLast() }
        return raw.isEmpty ? "" : (raw.hasPrefix("/") ? raw : "/\(raw)")
    }

    private var portSuffix: String {
        ((effectiveScheme == "https" && port == 443) || (effectiveScheme == "http" && port == 80)) ? "" : ":\(port)"
    }

    var baseURLString: String { "\(effectiveScheme)://\(host)\(portSuffix)\(normalizedBasePath)" }
    var displayAddress: String { "\(host)\(portSuffix)\(normalizedBasePath)" }

    func wsURLString(token: String) -> String {
        let enc = token.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? token
        return "\(wsScheme)://\(host)\(portSuffix)\(normalizedBasePath)/ws?token=\(enc)"
    }
}

struct NovelProject: Codable, Identifiable, Hashable {
    let id, name: String
    let chapterCount: Int
    let hasLoreDir, hasStyleDir: Bool
    let updatedAt: Double
}

struct ChapterSummary: Codable, Identifiable, Hashable {
    let id, title, relPath: String
    let charCount: Int
    let updatedAt: Double
}

struct ChapterDetail: Codable, Identifiable, Hashable {
    let id, title, relPath: String
    let charCount: Int
    let updatedAt: Double
    let content: String
}

struct ConversationSummary: Codable, Identifiable, Hashable {
    let id: String
    var title: String
    let agyConversationId: String?
    let createdAt, updatedAt: Double
    let messageCount: Int
}

struct ExcerptContext: Codable, Hashable {
    let chapterId, chapterTitle, selectedText, contextBefore, contextAfter, instruction: String
}

struct ToolCallItem: Codable, Identifiable, Hashable {
    let id, name: String
    var argsSummary: String
    var isCompleted, isSuccess: Bool

    init(id: String, name: String, argsSummary: String = "", isCompleted: Bool = false, isSuccess: Bool = true) {
        self.id = id.isEmpty ? UUID().uuidString : id
        self.name = name; self.argsSummary = argsSummary
        self.isCompleted = isCompleted; self.isSuccess = isSuccess
    }
}

struct SubagentTaskItem: Codable, Identifiable, Hashable {
    let id: String
    var role, summary, status: String
}

struct ChatMessageItem: Identifiable, Hashable {
    let id, role: String
    var text, thought: String
    var toolCalls: [ToolCallItem]
    var subagents: [SubagentTaskItem]
    var excerptContext: ExcerptContext?
    var attachmentNames: [String]
    var isStreaming: Bool
    let timestamp: Double
}

struct AGYModelOption: Codable, Identifiable, Hashable { let id, name: String }

struct UploadedAttachment: Codable, Identifiable, Hashable {
    var id: String { path }
    let filename, originalName, path: String
    let size: Int
    let extractedPaths: [String]?
}

struct RewriteDraft: Identifiable, Equatable {
    let id = UUID()
    let projectId: String
    let excerpt: ExcerptContext
}

struct BookmarkItem: Codable, Identifiable, Hashable {
    let id, chapterId, chapterTitle: String
    let charOffset: Int
    let excerpt: String
    let createdAt: Double
}

struct SearchResultItem: Codable, Identifiable, Hashable {
    var id: String { "\(chapterId)#\(offset)" }
    let chapterId, chapterTitle: String
    let offset, length: Int
    let snippet: String
}

struct GlobalReplaceResult: Codable {
    let replacedCount: Int
    let modifiedChapters: [String]
}

struct SavedReadingPosition: Equatable {
    let chapterId: String
    let charOffset: Int
}

struct ImportedBookResponse: Codable {
    let project: NovelProject
    let importedChapters: Int
}

// MARK: - 朗读引擎配置模型（系统语音 / Fish 官方 / 自建接口 / 离线配音）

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
    var name, referenceId, model: String

    init(id: String = UUID().uuidString, name: String, referenceId: String, model: String = "s3-pro") {
        self.id = id; self.name = name; self.referenceId = referenceId; self.model = model
    }
}

struct TTSConfig: Codable, Equatable {
    var mode: TTSProviderMode
    var systemVoiceIdentifier, officialBaseURL, selfHostedBaseURL, officialModel: String
    var referenceId, selfHostedReferenceId, format: String
    var speed, volume: Double
    var normalizeLoudness: Bool
    var temperature, topP: Double
    var presets, selfHostedPresets: [TTSVoicePreset]

    static let defaultModels = ["s3-pro-free", "s3-pro", "s2-pro", "s1", "speech-1.6"]
    static let `default` = TTSConfig(
        mode: .systemOffline, systemVoiceIdentifier: "", officialBaseURL: "https://api.fish.audio",
        selfHostedBaseURL: "", officialModel: "s3-pro", referenceId: "", selfHostedReferenceId: "",
        format: "mp3", speed: 1.0, volume: 0.0, normalizeLoudness: true, temperature: 0.7, topP: 0.7,
        presets: [], selfHostedPresets: []
    )

    init(
        mode: TTSProviderMode, systemVoiceIdentifier: String, officialBaseURL: String, selfHostedBaseURL: String,
        officialModel: String, referenceId: String, selfHostedReferenceId: String = "", format: String,
        speed: Double, volume: Double, normalizeLoudness: Bool, temperature: Double, topP: Double,
        presets: [TTSVoicePreset], selfHostedPresets: [TTSVoicePreset] = []
    ) {
        self.mode = mode; self.systemVoiceIdentifier = systemVoiceIdentifier
        self.officialBaseURL = officialBaseURL; self.selfHostedBaseURL = selfHostedBaseURL
        self.officialModel = officialModel; self.referenceId = referenceId
        self.selfHostedReferenceId = selfHostedReferenceId; self.format = format
        self.speed = speed; self.volume = volume; self.normalizeLoudness = normalizeLoudness
        self.temperature = temperature; self.topP = topP
        self.presets = presets; self.selfHostedPresets = selfHostedPresets
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self), d = Self.default
        mode = (try? c.decode(TTSProviderMode.self, forKey: .mode)) ?? d.mode
        systemVoiceIdentifier = (try? c.decode(String.self, forKey: .systemVoiceIdentifier)) ?? d.systemVoiceIdentifier
        officialBaseURL = (try? c.decode(String.self, forKey: .officialBaseURL)) ?? d.officialBaseURL
        selfHostedBaseURL = (try? c.decode(String.self, forKey: .selfHostedBaseURL)) ?? d.selfHostedBaseURL
        officialModel = (try? c.decode(String.self, forKey: .officialModel)) ?? d.officialModel
        referenceId = (try? c.decode(String.self, forKey: .referenceId)) ?? d.referenceId
        selfHostedReferenceId = (try? c.decodeIfPresent(String.self, forKey: .selfHostedReferenceId)) ?? d.selfHostedReferenceId
        format = (try? c.decode(String.self, forKey: .format)) ?? d.format
        speed = (try? c.decode(Double.self, forKey: .speed)) ?? d.speed
        volume = (try? c.decode(Double.self, forKey: .volume)) ?? d.volume
        normalizeLoudness = (try? c.decode(Bool.self, forKey: .normalizeLoudness)) ?? d.normalizeLoudness
        temperature = (try? c.decode(Double.self, forKey: .temperature)) ?? d.temperature
        topP = (try? c.decode(Double.self, forKey: .topP)) ?? d.topP
        presets = (try? c.decode([TTSVoicePreset].self, forKey: .presets)) ?? d.presets
        selfHostedPresets = (try? c.decodeIfPresent([TTSVoicePreset].self, forKey: .selfHostedPresets)) ?? d.selfHostedPresets
    }

    var activeReferenceId: String {
        get { mode == .fishSelfHosted ? selfHostedReferenceId : referenceId }
        set { if mode == .fishSelfHosted { selfHostedReferenceId = newValue } else { referenceId = newValue } }
    }

    var activePresets: [TTSVoicePreset] {
        get { mode == .fishSelfHosted ? selfHostedPresets : presets }
        set { if mode == .fishSelfHosted { selfHostedPresets = newValue } else { presets = newValue } }
    }

    var activeEndpointURL: URL? {
        var base = (mode == .fishOfficial ? officialBaseURL : selfHostedBaseURL).trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { return nil }
        let low = base.lowercased()
        return URL(string: low.hasSuffix("/v1/tts") ? base : (low.hasSuffix("/v1") ? "\(base)/tts" : "\(base)/v1/tts"))
    }

    var activeReferencesListURL: URL? {
        var base = officialBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard !base.isEmpty else { return nil }
        if base.lowercased().hasSuffix("/v1/tts") { base = String(base.dropLast(7)) }
        else if base.lowercased().hasSuffix("/v1") { base = String(base.dropLast(3)) }
        return URL(string: "\(base)/model?self=true&page_size=50")
    }
}

// MARK: - 离线有声书与 Colab 控制台模型

struct AudiobookSegment: Codable, Identifiable, Equatable {
    let id, charStart, charLen, startMs, endMs: Int
    let text: String?
    var globalRange: NSRange { NSRange(location: max(0, charStart), length: max(0, charLen)) }
}

struct AudiobookManifest: Codable, Equatable {
    let version: Int
    let chapterId, chapterTitle: String
    let contentSha256: String?
    let voice: String
    let speed: Double
    let durationMs: Int
    let createdAt: Double?
    let segments: [AudiobookSegment]
}

struct AudiobookChapterSummary: Codable, Identifiable, Hashable {
    var id: String { chapterId }
    let chapterId, chapterTitle, voice: String
    let durationMs, sizeBytes, segmentCount: Int
}

struct AudiobookJobProgress: Codable, Equatable {
    let jobId, projectId, voice: String
    let totalChapters, completedChapters: Int
    let currentChapterId, currentChapterTitle: String
    let currentSegment, currentTotalSegments: Int
    let autoShutdownColab: Bool
    let status, message, error: String
    var isRunning: Bool { status == "queued" || status == "starting_colab" || status == "running" }
}

struct AudiobookProjectStatus: Codable {
    let projectId: String
    let readyChapters: [AudiobookChapterSummary]
    let readyChapterIds: [String]
    let job: AudiobookJobProgress?
}

struct ColabPublicConfig: Codable, Equatable {
    let notebookUrl, ttsBaseUrl: String
    let hasApiKey: Bool
    let apiKeyMasked, defaultVoice: String
    let keepBrowserAlive: Bool
}

struct ColabStatusResponse: Codable, Equatable {
    let online: Bool
    let powerState, powerMessage, gpuName: String
    let vramUsedMb, vramTotalMb: Int
    let uptimeSec, estimatedSessionCu: Double
    let cuBalance, estimatedRemainingCu: Double?
    let subscriptionTier: String
    let quotaCheckedAt: Double
    let voices: [String]
    let browserActive, vncRunning: Bool
    let config: ColabPublicConfig
}

struct CustomVoiceItem: Codable, Identifiable, Equatable, Hashable {
    var id: String { voiceId }
    let voiceId: String
    let displayName, source: String?
    let filename, transcript: String
    let durationSec: Double
    let sizeBytes: Int
    let updatedAt: Double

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

struct CloneVoiceResponse: Codable {
    let ok: Bool
    let voice: CustomVoiceItem
    let autoTranscribed, hotReloaded: Bool
    let message: String
    let voices: [CustomVoiceItem]
}

// MARK: - 跨重装云端用户状态同步模型（保持与线上 user_state.json 字节级兼容）

struct ReaderProgressRecord: Codable, Equatable {
    let chapterId: String
    let page, charOffset: Int
    let updatedAt: Double
    enum CodingKeys: String, CodingKey { case page, chapterId = "chapter_id", charOffset = "char_offset", updatedAt = "updated_at" }
}

struct BookmarkSyncBucket: Codable, Equatable {
    let items: [BookmarkItem]
    let updatedAt: Double
    enum CodingKeys: String, CodingKey { case items, updatedAt = "updated_at" }
}

struct TTSConfigSyncEnvelope: Codable, Equatable {
    let config: TTSConfig
    let updatedAt: Double
    enum CodingKeys: String, CodingKey { case config, updatedAt = "updated_at" }
}

struct ReaderThemeSyncState: Codable, Equatable {
    let mode: String
    let fontSize, lineSpacing, paragraphSpacing: Double
    let firstLineIndent: Bool
    let horizontalPadding: Double
    let pageTransition: String
    let autoPageTurnInterval, updatedAt: Double
    enum CodingKeys: String, CodingKey {
        case mode, fontSize = "font_size", lineSpacing = "line_spacing", paragraphSpacing = "paragraph_spacing"
        case firstLineIndent = "first_line_indent", horizontalPadding = "horizontal_padding"
        case pageTransition = "page_transition", autoPageTurnInterval = "auto_page_turn_interval", updatedAt = "updated_at"
    }
}

struct RemoteUserState: Codable, Equatable {
    let ttsConfig: TTSConfigSyncEnvelope?
    let readerTheme: ReaderThemeSyncState?
    let readerProgress: [String: ReaderProgressRecord]?
    let bookmarks: [String: BookmarkSyncBucket]?
    let updatedAt: Double?
    enum CodingKeys: String, CodingKey {
        case bookmarks, ttsConfig = "tts_config", readerTheme = "reader_theme"
        case readerProgress = "reader_progress", updatedAt = "updated_at"
    }
}

// MARK: - IGS 沉浸式 Galgame 模型

enum AppRunMode: String, Codable, CaseIterable, Identifiable {
    case novel, igs
    var id: String { rawValue }
    var displayName: String { self == .novel ? "小说创作模式" : "IGS 沉浸式 Galgame" }
    var shortName: String { self == .novel ? "小说模式" : "IGS 模式" }
}

struct IGSSessionSummary: Codable, Identifiable, Equatable, Hashable {
    let id, name, characterName, userName: String
    let messageCount, worldCount: Int
    let updatedAt: Double
    let preview, avatarUrl: String
}

struct IGSVersionStatus: Codable, Equatable {
    let installed: Bool
    let version, name, entry, style, upstreamRepo: String
    let syncing: Bool
    let lastSyncedAt: Double
    let lastError: String
}
