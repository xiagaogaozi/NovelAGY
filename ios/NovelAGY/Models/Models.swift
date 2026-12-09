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

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .systemOffline: return "系统语音"
        case .fishOfficial: return "Fish 官方"
        case .fishSelfHosted: return "自建接口"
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
    var format: String
    var speed: Double
    var volume: Double
    var normalizeLoudness: Bool
    var temperature: Double
    var topP: Double
    var presets: [TTSVoicePreset]

    static let defaultModels: [String] = ["s3-pro-free", "s3-pro", "s2-pro", "s1", "speech-1.6"]

    static let `default` = TTSConfig(
        mode: .systemOffline,
        systemVoiceIdentifier: "",
        officialBaseURL: "https://api.fish.audio",
        selfHostedBaseURL: "",
        officialModel: "s3-pro",
        referenceId: "",
        format: "mp3",
        speed: 1.0,
        volume: 0.0,
        normalizeLoudness: true,
        temperature: 0.7,
        topP: 0.7,
        presets: []
    )

    var activeEndpointURL: URL? {
        let raw = (mode == .fishOfficial ? officialBaseURL : selfHostedBaseURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let trimmed = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        if trimmed.lowercased().hasSuffix("/v1/tts") {
            return URL(string: trimmed)
        }
        return URL(string: trimmed + "/v1/tts")
    }

    var activeReferencesListURL: URL? {
        let raw = officialBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        var base = raw.hasSuffix("/") ? String(raw.dropLast()) : raw
        if base.lowercased().hasSuffix("/v1/tts") {
            base = String(base.dropLast("/v1/tts".count))
        }
        return URL(string: base + "/model?self=true&page_size=50")
    }
}
