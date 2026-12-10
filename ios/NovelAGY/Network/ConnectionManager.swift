import Foundation
import Combine

@MainActor
final class ConnectionManager: ObservableObject {
    @Published var appMode: AppRunMode = {
        let raw = UserDefaults.standard.string(forKey: "novelagy.appRunMode") ?? AppRunMode.novel.rawValue
        return AppRunMode(rawValue: raw) ?? .novel
    }() {
        didSet {
            UserDefaults.standard.set(appMode.rawValue, forKey: "novelagy.appRunMode")
        }
    }
    @Published var igsSessions: [IGSSessionSummary] = []
    @Published var selectedIGSSessionId: String? {
        didSet {
            if let sid = selectedIGSSessionId {
                UserDefaults.standard.set(sid, forKey: "novelagy.selectedIGSSessionId")
            }
        }
    }
    @Published var igsVersionStatus: IGSVersionStatus?
    @Published var isSyncingIGS: Bool = false

    @Published var pairing: ServerPairing?
    @Published var isConnected: Bool = false
    @Published var serverHostName: String = ""
    @Published var serverPluginVersion: String = ""
    @Published var serverGitCommit: String = ""
    @Published var projects: [NovelProject] = []
    @Published var selectedProjectId: String? {
        didSet {
            if let id = selectedProjectId {
                UserDefaults.standard.set(id, forKey: "novelagy.selectedProjectId")
            }
        }
    }
    @Published var conversations: [ConversationSummary] = []
    @Published var activeConversationId: String? {
        didSet {
            if let pid = selectedProjectId, let cid = activeConversationId {
                UserDefaults.standard.set(cid, forKey: "novelagy.lastConv.\(pid)")
            }
        }
    }
    @Published var messages: [ChatMessageItem] = []
    @Published var streamingConversationIds: Set<String> = []
    @Published var lastError: String?

    var isStreaming: Bool {
        guard let cid = activeConversationId else { return false }
        return streamingConversationIds.contains(cid)
    }

    var currentSubagents: [SubagentTaskItem] {
        for msg in messages.reversed() {
            if msg.role == "assistant" && !msg.subagents.isEmpty {
                return msg.subagents
            }
        }
        return []
    }

    private var liveMessagesByConv: [String: [ChatMessageItem]] = [:]
    private var draftAttachmentsByKey: [String: [UploadedAttachment]] = [:]
    private var cachedChaptersByProject: [String: [ChapterSummary]] = [:]
    private var cachedDetailByKey: [String: ChapterDetail] = [:]
    private let diskCacheQueue = DispatchQueue(label: "com.novelagy.readerDiskCache", qos: .utility)
    @Published var availableModels: [AGYModelOption] = [
        AGYModelOption(id: "gemini-4-neon-high", name: "Gemini 4 Neon (High)"),
        AGYModelOption(id: "gemini-4-neon-medium", name: "Gemini 4 Neon (Medium)"),
        AGYModelOption(id: "gemini-4-hydrogen-high", name: "Gemini 4 Hydrogen (High)"),
        AGYModelOption(id: "claude-sonnet-5-5-high", name: "Claude Sonnet 5.5 (High)"),
    ]
    @Published var selectedModel: String = UserDefaults.standard.string(forKey: "novelagy.selectedModel") ?? "gemini-4-neon-high" {
        didSet { UserDefaults.standard.set(selectedModel, forKey: "novelagy.selectedModel") }
    }
    @Published var chapters: [ChapterSummary] = []
    @Published var readyAudiobookChapterIds: Set<String> = []
    @Published var readyAudiobookChapters: [AudiobookChapterSummary] = []
    @Published var activeAudiobookJob: AudiobookJobProgress?

    /// 当电脑端正文文件更新时发布 `(projectId, chapterId)`
    let chapterUpdatedSubject = PassthroughSubject<(String, String), Never>()
    /// 当 IGS 剧本楼层更新时发布 `sessionId`
    let igsUpdatedSubject = PassthroughSubject<String, Never>()
    /// 当从服务端拉取并合并完成用户状态（阅读位置、书签、朗读配置）时发布，通知阅读器即时刷新
    let userStateSyncedSubject = PassthroughSubject<Void, Never>()

    private weak var boundTTS: SpeechTTSManager?
    private weak var boundTheme: ThemeManager?
    private var progressSyncTask: Task<Void, Never>?
    private var pendingProgressPatch: [String: ReaderProgressRecord] = [:]
    private var ttsSyncTask: Task<Void, Never>?
    private var themeSyncTask: Task<Void, Never>?
    private let pairingKeychainKey = "novelagy.pairing.json.v1"

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        self.session = URLSession(configuration: cfg)

        var restoredPairing: ServerPairing?
        if let data = UserDefaults.standard.data(forKey: "novelagy.pairing"),
           let saved = try? JSONDecoder().decode(ServerPairing.self, from: data) {
            restoredPairing = saved
        } else {
            // 删 App 重装时尝试从 Keychain 兜底恢复原主机配对信息
            let kcRaw = KeychainStore.load(forKey: pairingKeychainKey)
            if let kcData = kcRaw.data(using: .utf8),
               let saved = try? JSONDecoder().decode(ServerPairing.self, from: kcData) {
                restoredPairing = saved
                UserDefaults.standard.set(kcData, forKey: "novelagy.pairing")
            }
        }

        if let saved = restoredPairing {
            self.pairing = saved
            self.selectedIGSSessionId = UserDefaults.standard.string(forKey: "novelagy.selectedIGSSessionId")
            if self.appMode == .igs, let sid = self.selectedIGSSessionId {
                self.selectedProjectId = "igs:\(sid)"
            } else {
                self.selectedProjectId = UserDefaults.standard.string(forKey: "novelagy.selectedProjectId")
            }
            if let pid = self.selectedProjectId {
                self.activeConversationId = UserDefaults.standard.string(forKey: "novelagy.lastConv.\(pid)")
            }
            Task { await connectAndBootstrap() }
        }
    }

    func bindStateManagers(tts: SpeechTTSManager, theme: ThemeManager) {
        self.boundTTS = tts
        self.boundTheme = theme
        tts.onConfigChanged = { [weak self] cfg, ts in
            self?.scheduleSyncTTSConfig(cfg, updatedAt: ts)
        }
        theme.onThemeChanged = { [weak self] state in
            self?.scheduleSyncTheme(state)
        }
        if isConnected {
            Task { await pullAndMergeRemoteUserState() }
        }
    }

    func savePairing(_ newPairing: ServerPairing) async throws {
        let ok = try await verifyHealth(pairing: newPairing)
        guard ok else {
            throw NSError(domain: "NovelAGY", code: -1, userInfo: [NSLocalizedDescriptionKey: "无法连接到电脑端服务"])
        }
        self.pairing = newPairing
        if let encoded = try? JSONEncoder().encode(newPairing) {
            UserDefaults.standard.set(encoded, forKey: "novelagy.pairing")
            if let str = String(data: encoded, encoding: .utf8) {
                KeychainStore.save(str, forKey: pairingKeychainKey)
            }
        }
        await connectAndBootstrap()
    }

    func disconnectAndClear() {
        disconnectWebSocket()
        pairing = nil
        isConnected = false
        serverHostName = ""
        serverPluginVersion = ""
        serverGitCommit = ""
        projects = []
        conversations = []
        messages = []
        UserDefaults.standard.removeObject(forKey: "novelagy.pairing")
        KeychainStore.delete(forKey: pairingKeychainKey)
    }

    func connectAndBootstrap() async {
        guard let pairing else { return }
        do {
            let ok = try await verifyHealth(pairing: pairing)
            if ok {
                connectWebSocket(pairing: pairing)
                await pullAndMergeRemoteUserState()
                await refreshProjects()
                await refreshIGSSessions()
                await refreshModels(force: false)
                if appMode == .igs, let sid = selectedIGSSessionId {
                    selectedProjectId = "igs:\(sid)"
                    await refreshConversations(projectId: "igs:\(sid)")
                }
            }
        } catch {
            lastError = error.localizedDescription
            isConnected = false
        }
    }

    func refreshModels(force: Bool = true) async {
        do {
            let req = try authorizedRequest(path: "/api/models?refresh=\(force ? "true" : "false")")
            let (data, _) = try await session.data(for: req)
            struct Res: Codable {
                let models: [AGYModelOption]
                let default_model: String?
            }
            let decoded = try JSONDecoder().decode(Res.self, from: data)
            if !decoded.models.isEmpty {
                self.availableModels = decoded.models
                if !decoded.models.contains(where: { $0.id == selectedModel }) {
                    if let def = decoded.default_model, decoded.models.contains(where: { $0.id == def }) {
                        selectedModel = def
                    } else if let first = decoded.models.first {
                        selectedModel = first.id
                    }
                }
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func verifyHealth(pairing: ServerPairing) async throws -> Bool {
        guard let url = URL(string: "\(pairing.baseURLString)/api/health") else { return false }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            return false
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let hostName = json["host_name"] as? String {
                self.serverHostName = hostName
            }
            if let pluginVer = json["plugin_version"] as? String {
                self.serverPluginVersion = pluginVer
            }
            if let commit = json["git_commit"] as? String {
                self.serverGitCommit = commit
            }
        }
        return true
    }

    /// 联动检查并拉取主机插件更新（如有新提交则自动等待服务端平滑重启），随后刷新全部项目、IGS 与模型列表。
    func syncServerAndRefreshAll() async -> String {
        var serverNote = ""
        if let pairing {
            do {
                var req = try authorizedRequest(path: "/api/plugin/update", method: "POST")
                req.timeoutInterval = 45
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let updated = (json["updated"] as? Bool) ?? false
                    let restarting = (json["restarting"] as? Bool) ?? false
                    let msg = (json["message"] as? String) ?? ""
                    if let ver = json["version"] as? String, !ver.isEmpty {
                        self.serverPluginVersion = ver
                    }
                    if let commit = json["commit"] as? String {
                        self.serverGitCommit = commit
                    }
                    if updated && restarting {
                        // 等待服务端平滑重启并恢复响应（最多约 16 秒）
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        for _ in 0..<14 {
                            if (try? await verifyHealth(pairing: pairing)) == true {
                                break
                            }
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                        }
                        serverNote = "服务端已更新至 v\(self.serverPluginVersion)，"
                    } else if updated {
                        serverNote = msg.isEmpty ? "服务端已拉取更新，" : "\(msg)；"
                    } else if !msg.isEmpty {
                        serverNote = "\(msg)，"
                    }
                }
            } catch {
                // 旧版服务端未提供 /api/plugin/update 或网络波动时，不影响后续正常同步
            }
        }
        await connectAndBootstrap()
        await refreshModels(force: true)
        return "\(serverNote)已完成项目、对话与模型同步"
    }

    private func authorizedRequest(path: String, method: String = "GET", body: Data? = nil, contentType: String = "application/json") throws -> URLRequest {
        guard let pairing else {
            throw NSError(domain: "NovelAGY", code: 401, userInfo: [NSLocalizedDescriptionKey: "尚未连接电脑端"])
        }
        guard let url = URL(string: "\(pairing.baseURLString)\(path)") else {
            throw NSError(domain: "NovelAGY", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效请求地址"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    // MARK: - Projects & Chapters API

    func refreshProjects() async {
        do {
            let req = try authorizedRequest(path: "/api/projects")
            let (data, _) = try await session.data(for: req)
            struct Res: Codable { let projects: [NovelProject] }
            let decoded = try JSONDecoder().decode(Res.self, from: data)
            self.projects = decoded.projects
            if selectedProjectId == nil || !decoded.projects.contains(where: { $0.id == selectedProjectId }) {
                selectedProjectId = decoded.projects.first?.id
            }
            if let pid = selectedProjectId {
                await refreshConversations(projectId: pid)
                await refreshChapters(projectId: pid)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func refreshChapters(projectId: String) async {
        if let list = try? await fetchChapters(projectId: projectId) {
            self.chapters = list
        }
    }

    func createProject(name: String) async throws -> NovelProject {
        let body = try JSONSerialization.data(withJSONObject: ["name": name])
        let req = try authorizedRequest(path: "/api/projects", method: "POST", body: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let project: NovelProject }
        let created = try JSONDecoder().decode(Res.self, from: data).project
        await refreshProjects()
        selectedProjectId = created.id
        return created
    }

    func deleteProject(projectId: String) async throws {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)", method: "DELETE")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        if selectedProjectId == projectId {
            selectedProjectId = nil
            activeConversationId = nil
            conversations = []
            messages = []
            chapters = []
        }
        await refreshProjects()
    }

    func deleteConversation(projectId: String, convId: String) async throws {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let encodedCid = convId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? convId
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/conversations/\(encodedCid)", method: "DELETE")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        conversations.removeAll { $0.id == convId }
        if activeConversationId == convId {
            activeConversationId = conversations.first?.id
            if let nextId = activeConversationId {
                await loadConversationHistory(projectId: projectId, convId: nextId)
            } else {
                messages = []
            }
        }
    }

    // MARK: - Local Chapter Cache (Memory + Disk)

    private var readerCacheDir: URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("NovelAGYReaderCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func safeCacheFileName(_ raw: String) -> String {
        let data = Data(raw.utf8)
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(b64).json"
    }

    func loadCachedChapters(projectId: String) -> [ChapterSummary]? {
        if let mem = cachedChaptersByProject[projectId] {
            return mem
        }
        guard let dir = readerCacheDir else { return nil }
        let url = dir.appendingPathComponent(safeCacheFileName("chapters::\(projectId)"))
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([ChapterSummary].self, from: data) else {
            return nil
        }
        cachedChaptersByProject[projectId] = decoded
        return decoded
    }

    func saveCachedChapters(_ list: [ChapterSummary], projectId: String) {
        cachedChaptersByProject[projectId] = list
        guard let dir = readerCacheDir else { return }
        let url = dir.appendingPathComponent(safeCacheFileName("chapters::\(projectId)"))
        diskCacheQueue.async {
            if let data = try? JSONEncoder().encode(list) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func loadCachedChapterDetail(projectId: String, chapterId: String) -> ChapterDetail? {
        let key = "\(projectId)::\(chapterId)"
        if let mem = cachedDetailByKey[key] {
            return mem
        }
        guard let dir = readerCacheDir else { return nil }
        let url = dir.appendingPathComponent(safeCacheFileName("detail::\(key)"))
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ChapterDetail.self, from: data) else {
            return nil
        }
        cachedDetailByKey[key] = decoded
        return decoded
    }

    func saveCachedChapterDetail(_ detail: ChapterDetail, projectId: String) {
        let key = "\(projectId)::\(detail.id)"
        cachedDetailByKey[key] = detail
        guard let dir = readerCacheDir else { return }
        let url = dir.appendingPathComponent(safeCacheFileName("detail::\(key)"))
        diskCacheQueue.async {
            if let data = try? JSONEncoder().encode(detail) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    func fetchChapters(projectId: String) async throws -> [ChapterSummary] {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/chapters")
        let (data, _) = try await session.data(for: req)
        struct Res: Codable { let chapters: [ChapterSummary] }
        let list = try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(Res.self, from: data).chapters
        }.value
        saveCachedChapters(list, projectId: projectId)
        return list
    }

    func fetchChapterDetail(projectId: String, chapterId: String) async throws -> ChapterDetail {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let encodedCid = chapterId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chapterId
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/chapters/content?chapter_id=\(encodedCid)")
        let (data, _) = try await session.data(for: req)
        struct Res: Codable { let chapter: ChapterDetail }
        let detail = try JSONDecoder().decode(Res.self, from: data).chapter
        saveCachedChapterDetail(detail, projectId: projectId)
        return detail
    }

    /// 单次 HTTP 请求批量预取多章正文并写入本地缓存（长篇小说秒切章核心加速）
    func fetchChaptersBatch(projectId: String, chapterIds: [String]) async -> [ChapterDetail] {
        guard !chapterIds.isEmpty else { return [] }
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        guard let body = try? JSONSerialization.data(withJSONObject: ["chapter_ids": chapterIds]),
              let req = try? authorizedRequest(path: "/api/projects/\(encodedPid)/chapters/batch", method: "POST", body: body) else {
            return []
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return [] }
            struct Res: Codable { let chapters: [ChapterDetail] }
            let list = try await Task.detached(priority: .utility) {
                try JSONDecoder().decode(Res.self, from: data).chapters
            }.value
            for item in list {
                saveCachedChapterDetail(item, projectId: projectId)
            }
            return list
        } catch {
            return []
        }
    }

    func replaceExcerpt(projectId: String, chapterId: String, originalText: String, newText: String, offsetHint: Int?) async throws -> ChapterDetail {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        var payload: [String: Any] = [
            "chapter_id": chapterId,
            "original_text": originalText,
            "new_text": newText,
        ]
        if let offsetHint {
            payload["offset_hint"] = offsetHint
        }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/chapters/replace", method: "PATCH", body: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let chapter: ChapterDetail }
        let updated = try JSONDecoder().decode(Res.self, from: data).chapter
        saveCachedChapterDetail(updated, projectId: projectId)
        return updated
    }

    func searchProject(projectId: String, query: String) async throws -> [SearchResultItem] {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let encodedQ = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/search?q=\(encodedQ)")
        let (data, _) = try await session.data(for: req)
        struct Res: Codable { let results: [SearchResultItem] }
        return try JSONDecoder().decode(Res.self, from: data).results
    }

    func replaceAllInProject(projectId: String, findText: String, replaceText: String) async throws -> GlobalReplaceResult {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let body = try JSONSerialization.data(withJSONObject: [
            "find_text": findText,
            "replace_text": replaceText,
        ])
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/replace_all", method: "POST", body: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        return try JSONDecoder().decode(GlobalReplaceResult.self, from: data)
    }

    func importBook(fileName: String, data: Data) async throws -> ImportedBookResponse {
        let boundary = "Boundary-\(UUID().uuidString)"
        var req = try authorizedRequest(path: "/api/projects/import", method: "POST")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 120

        let mimeType = fileName.lowercased().hasSuffix(".epub") ? "application/epub+zip" : "text/plain; charset=utf-8"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mimeType)\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (respData, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(respData)])
        }
        let decoded = try JSONDecoder().decode(ImportedBookResponse.self, from: respData)
        await refreshProjects()
        return decoded
    }

    // MARK: - Colab 远程开关机 / 额度 / 配置 API

    func fetchColabStatus() async throws -> ColabStatusResponse {
        let req = try authorizedRequest(path: "/api/colab/status")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        return try JSONDecoder().decode(ColabStatusResponse.self, from: data)
    }

    func updateColabConfig(notebookUrl: String?, ttsBaseUrl: String?, ttsApiKey: String?, defaultVoice: String?, keepBrowserAlive: Bool?) async throws -> ColabStatusResponse {
        var payload: [String: Any] = [:]
        if let notebookUrl { payload["notebook_url"] = notebookUrl }
        if let ttsBaseUrl { payload["tts_base_url"] = ttsBaseUrl }
        if let ttsApiKey, !ttsApiKey.isEmpty { payload["tts_api_key"] = ttsApiKey }
        if let defaultVoice { payload["default_voice"] = defaultVoice }
        if let keepBrowserAlive { payload["keep_browser_alive"] = keepBrowserAlive }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let req = try authorizedRequest(path: "/api/colab/config", method: "POST", body: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let status: ColabStatusResponse }
        return try JSONDecoder().decode(Res.self, from: data).status
    }

    func startColabRemote() async throws -> ColabStatusResponse {
        let req = try authorizedRequest(path: "/api/colab/start", method: "POST")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let status: ColabStatusResponse }
        return try JSONDecoder().decode(Res.self, from: data).status
    }

    func shutdownColabRemote() async throws -> ColabStatusResponse {
        let req = try authorizedRequest(path: "/api/colab/shutdown", method: "POST")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let status: ColabStatusResponse }
        return try JSONDecoder().decode(Res.self, from: data).status
    }

    func refreshColabQuotaRemote() async throws -> (ok: Bool, message: String?, status: ColabStatusResponse?) {
        var req = try authorizedRequest(path: "/api/colab/quota", method: "POST")
        req.timeoutInterval = 45
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable {
            let ok: Bool
            let message: String?
            let status: ColabStatusResponse?
        }
        let decoded = try JSONDecoder().decode(Res.self, from: data)
        return (decoded.ok, decoded.message, decoded.status)
    }

    // MARK: - 离线有声书工坊 API 与手机本地离线缓存

    private var audiobookCacheDir: URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent("NovelAGYAudiobooks", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func localAudiobookChapterDir(projectId: String, chapterId: String) -> URL? {
        guard let root = audiobookCacheDir else { return nil }
        let key = safeCacheFileName("\(projectId)::\(chapterId)").replacingOccurrences(of: ".json", with: "")
        return root.appendingPathComponent(key, isDirectory: true)
    }

    func loadLocalOfflineAudiobook(projectId: String, chapterId: String) -> (manifest: AudiobookManifest, audioURL: URL)? {
        guard let dir = localAudiobookChapterDir(projectId: projectId, chapterId: chapterId) else { return nil }
        let mURL = dir.appendingPathComponent("manifest.json")
        let aURL = dir.appendingPathComponent("audio.mp3")
        guard FileManager.default.fileExists(atPath: mURL.path),
              FileManager.default.fileExists(atPath: aURL.path),
              let data = try? Data(contentsOf: mURL),
              let manifest = try? JSONDecoder().decode(AudiobookManifest.self, from: data) else {
            return nil
        }
        return (manifest, aURL)
    }

    func fetchAudiobookStatus(projectId: String) async throws -> AudiobookProjectStatus {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/audiobook/status")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        let decoded = try JSONDecoder().decode(AudiobookProjectStatus.self, from: data)
        if projectId == selectedProjectId {
            readyAudiobookChapterIds = Set(decoded.readyChapterIds)
            readyAudiobookChapters = decoded.readyChapters
            if let j = decoded.job {
                activeAudiobookJob = j
            }
        }
        return decoded
    }

    func startAudiobookGeneration(
        projectId: String,
        chapterIds: [String]?,
        voice: String,
        speed: Double = 1.0,
        overwrite: Bool = false,
        autoStartColab: Bool = true,
        autoShutdownColab: Bool = true
    ) async throws -> AudiobookJobProgress {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        var payload: [String: Any] = [
            "voice": voice,
            "speed": speed,
            "overwrite": overwrite,
            "auto_start_colab": autoStartColab,
            "auto_shutdown_colab": autoShutdownColab,
        ]
        if let chapterIds { payload["chapter_ids"] = chapterIds }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/audiobook/generate", method: "POST", body: body)
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let job: AudiobookJobProgress }
        let job = try JSONDecoder().decode(Res.self, from: data).job
        activeAudiobookJob = job
        return job
    }

    func cancelAudiobookGeneration(projectId: String) async throws {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/audiobook/cancel", method: "POST")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let job: AudiobookJobProgress? }
        if let j = try? JSONDecoder().decode(Res.self, from: data).job {
            activeAudiobookJob = j
        }
    }

    func importAudiobookFile(projectId: String, chapterId: String?, fileName: String, data: Data, voice: String = "imported") async throws -> Int {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        var path = "/api/projects/\(encodedPid)/audiobook/import?voice=\(voice.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? voice)"
        if let chapterId, !chapterId.isEmpty {
            let encodedCid = chapterId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chapterId
            path += "&chapter_id=\(encodedCid)"
        }
        let boundary = "Boundary-\(UUID().uuidString)"
        var req = try authorizedRequest(path: path, method: "POST")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 300

        let mime = fileName.lowercased().hasSuffix(".zip") ? "application/zip" : "audio/mpeg"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(mime)\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (respData, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(respData)])
        }
        struct Res: Codable {
            let importedCount: Int
            let chapterIds: [String]
            enum CodingKeys: String, CodingKey {
                case importedCount = "imported_count"
                case chapterIds = "chapter_ids"
            }
        }
        let decoded = try JSONDecoder().decode(Res.self, from: respData)
        if projectId == selectedProjectId {
            for cid in decoded.chapterIds {
                readyAudiobookChapterIds.insert(cid)
            }
        }
        return decoded.importedCount
    }

    func fetchOrDownloadOfflineAudiobook(projectId: String, chapterId: String) async -> (manifest: AudiobookManifest, audioURL: URL)? {
        if let local = loadLocalOfflineAudiobook(projectId: projectId, chapterId: chapterId) {
            return local
        }
        guard let dir = localAudiobookChapterDir(projectId: projectId, chapterId: chapterId) else { return nil }
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let encodedCid = chapterId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? chapterId
        do {
            let mReq = try authorizedRequest(path: "/api/projects/\(encodedPid)/audiobook/chapter/manifest?chapter_id=\(encodedCid)")
            let (mData, mResp) = try await session.data(for: mReq)
            guard let mHttp = mResp as? HTTPURLResponse, mHttp.statusCode == 200 else { return nil }
            struct MRes: Codable { let manifest: AudiobookManifest }
            let manifest = try JSONDecoder().decode(MRes.self, from: mData).manifest

            var aReq = try authorizedRequest(path: "/api/projects/\(encodedPid)/audiobook/chapter/audio?chapter_id=\(encodedCid)")
            aReq.timeoutInterval = 120
            let (aData, aResp) = try await session.data(for: aReq)
            guard let aHttp = aResp as? HTTPURLResponse, aHttp.statusCode == 200, aData.count > 128 else { return nil }

            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let mURL = dir.appendingPathComponent("manifest.json")
            let aURL = dir.appendingPathComponent("audio.mp3")
            let encodedManifest = try JSONEncoder().encode(manifest)
            try encodedManifest.write(to: mURL, options: .atomic)
            try aData.write(to: aURL, options: .atomic)
            if projectId == selectedProjectId {
                readyAudiobookChapterIds.insert(chapterId)
            }
            return (manifest, aURL)
        } catch {
            return nil
        }
    }

    // MARK: - Custom Voice Cloning Studio API

    func fetchCustomVoices(sync: Bool = false) async throws -> (voices: [CustomVoiceItem], syncedFromColab: Bool) {
        let path = sync ? "/api/colab/voices?sync=true" : "/api/colab/voices"
        var req = try authorizedRequest(path: path)
        if sync {
            req.timeoutInterval = 45
        }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable {
            let voices: [CustomVoiceItem]
            let syncedFromColab: Bool?
            enum CodingKeys: String, CodingKey {
                case voices
                case syncedFromColab = "synced_from_colab"
            }
        }
        let decoded = try JSONDecoder().decode(Res.self, from: data)
        return (decoded.voices, decoded.syncedFromColab ?? false)
    }

    func cloneCustomVoice(
        voiceId: String,
        fileName: String,
        data: Data,
        transcript: String,
        startSec: Double?,
        endSec: Double?
    ) async throws -> CloneVoiceResponse {
        var queryItems: [String] = [
            "voice_id=\(voiceId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? voiceId)"
        ]
        let cleanTranscript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTranscript.isEmpty,
           let enc = cleanTranscript.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            queryItems.append("transcript=\(enc)")
        }
        if let s = startSec {
            queryItems.append(String(format: "start_sec=%.2f", s))
        }
        if let e = endSec {
            queryItems.append(String(format: "end_sec=%.2f", e))
        }
        let path = "/api/colab/voices/clone?\(queryItems.joined(separator: "&"))"

        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = try authorizedRequest(
            path: path,
            method: "POST",
            body: body,
            contentType: "multipart/form-data; boundary=\(boundary)"
        )
        req.timeoutInterval = 180
        let (respData, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(respData)])
        }
        return try JSONDecoder().decode(CloneVoiceResponse.self, from: respData)
    }

    func downloadCustomVoiceAudio(voiceId: String) async throws -> URL {
        let enc = voiceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? voiceId
        let req = try authorizedRequest(path: "/api/colab/voices/\(enc)/audio")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        let ext = ((resp as? HTTPURLResponse)?.mimeType?.contains("mpeg") == true) ? "mp3" : "wav"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("novelagy_voice_samples", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let localURL = dir.appendingPathComponent("\(voiceId)_\(Int(Date().timeIntervalSince1970)).\(ext)")
        try data.write(to: localURL, options: .atomic)
        return localURL
    }

    func deleteCustomVoice(voiceId: String) async throws -> [CustomVoiceItem] {
        let enc = voiceId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? voiceId
        let req = try authorizedRequest(path: "/api/colab/voices/\(enc)", method: "DELETE")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let voices: [CustomVoiceItem] }
        return try JSONDecoder().decode(Res.self, from: data).voices
    }

    // MARK: - Reading Progress, Bookmarks & Cloud User State Sync

    private func progressChapterKey(_ pid: String) -> String { "novelagy.reader.chapter.\(pid)" }
    private func progressPageKey(_ pid: String) -> String { "novelagy.reader.page.\(pid)" }
    private func progressOffsetKey(_ pid: String) -> String { "novelagy.reader.offset.\(pid)" }
    private func progressUpdatedAtKey(_ pid: String) -> String { "novelagy.reader.updatedAt.\(pid)" }
    private func bookmarksKey(_ pid: String) -> String { "novelagy.bookmarks.\(pid)" }
    private func bookmarksUpdatedAtKey(_ pid: String) -> String { "novelagy.bookmarks.updatedAt.\(pid)" }

    func loadReadingProgress(projectId: String) -> ReaderProgressRecord? {
        guard let chId = UserDefaults.standard.string(forKey: progressChapterKey(projectId)), !chId.isEmpty else {
            return nil
        }
        let page = max(0, UserDefaults.standard.integer(forKey: progressPageKey(projectId)))
        let offset = max(0, UserDefaults.standard.integer(forKey: progressOffsetKey(projectId)))
        let ts = UserDefaults.standard.double(forKey: progressUpdatedAtKey(projectId))
        return ReaderProgressRecord(chapterId: chId, page: page, charOffset: offset, updatedAt: ts)
    }

    func saveReadingProgress(projectId: String, chapterId: String, page: Int, charOffset: Int, immediate: Bool = false) {
        let now = Date().timeIntervalSince1970
        let rec = ReaderProgressRecord(chapterId: chapterId, page: max(0, page), charOffset: max(0, charOffset), updatedAt: now)
        writeLocalReadingProgress(rec, projectId: projectId)
        pendingProgressPatch[projectId] = rec
        progressSyncTask?.cancel()
        if immediate {
            let patch = pendingProgressPatch
            pendingProgressPatch.removeAll()
            Task { await pushUserStatePatch(["reader_progress": encodeProgressMap(patch)]) }
        } else {
            progressSyncTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                let patch = self.pendingProgressPatch
                self.pendingProgressPatch.removeAll()
                guard !patch.isEmpty else { return }
                await self.pushUserStatePatch(["reader_progress": self.encodeProgressMap(patch)])
            }
        }
    }

    func flushPendingUserStateSync() {
        guard !pendingProgressPatch.isEmpty else { return }
        progressSyncTask?.cancel()
        let patch = pendingProgressPatch
        pendingProgressPatch.removeAll()
        Task { await pushUserStatePatch(["reader_progress": encodeProgressMap(patch)]) }
    }

    private func writeLocalReadingProgress(_ rec: ReaderProgressRecord, projectId: String) {
        UserDefaults.standard.set(rec.chapterId, forKey: progressChapterKey(projectId))
        UserDefaults.standard.set(rec.page, forKey: progressPageKey(projectId))
        UserDefaults.standard.set(rec.charOffset, forKey: progressOffsetKey(projectId))
        UserDefaults.standard.set(rec.updatedAt, forKey: progressUpdatedAtKey(projectId))
    }

    func loadBookmarks(projectId: String) -> [BookmarkItem] {
        guard let data = UserDefaults.standard.data(forKey: bookmarksKey(projectId)),
              let items = try? JSONDecoder().decode([BookmarkItem].self, from: data) else {
            return []
        }
        return items.sorted { $0.createdAt > $1.createdAt }
    }

    func saveBookmarks(_ items: [BookmarkItem], projectId: String) {
        let now = Date().timeIntervalSince1970
        writeLocalBookmarks(items, projectId: projectId, updatedAt: now)
        let bucket = BookmarkSyncBucket(items: items, updatedAt: now)
        if let dict = encodeCodableToJSONObject(bucket) {
            Task { await pushUserStatePatch(["bookmarks": [projectId: dict]]) }
        }
    }

    private func writeLocalBookmarks(_ items: [BookmarkItem], projectId: String, updatedAt: Double) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: bookmarksKey(projectId))
            UserDefaults.standard.set(updatedAt, forKey: bookmarksUpdatedAtKey(projectId))
        }
    }

    private func scheduleSyncTTSConfig(_ config: TTSConfig, updatedAt: Double) {
        ttsSyncTask?.cancel()
        ttsSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self else { return }
            let env = TTSConfigSyncEnvelope(config: config, updatedAt: updatedAt)
            if let dict = self.encodeCodableToJSONObject(env) {
                await self.pushUserStatePatch(["tts_config": dict])
            }
        }
    }

    private func scheduleSyncTheme(_ state: ReaderThemeSyncState) {
        themeSyncTask?.cancel()
        themeSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            if let dict = self.encodeCodableToJSONObject(state) {
                await self.pushUserStatePatch(["reader_theme": dict])
            }
        }
    }

    private func encodeProgressMap(_ map: [String: ReaderProgressRecord]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (pid, rec) in map {
            if let obj = encodeCodableToJSONObject(rec) {
                out[pid] = obj
            }
        }
        return out
    }

    private func encodeCodableToJSONObject<T: Encodable>(_ value: T) -> Any? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }

    private func pushUserStatePatch(_ patch: [String: Any]) async {
        guard pairing != nil, !patch.isEmpty else { return }
        guard let body = try? JSONSerialization.data(withJSONObject: patch),
              let req = try? authorizedRequest(path: "/api/user_state", method: "PUT", body: body) else {
            return
        }
        _ = try? await session.data(for: req)
    }

    /// 连上服务端后双向拉取并合并朗读预设/自建地址、排版设置、阅读进度与书签（删 App 重装后秒恢复）
    func pullAndMergeRemoteUserState() async {
        guard pairing != nil,
              let req = try? authorizedRequest(path: "/api/user_state") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
            struct Res: Codable { let state: RemoteUserState }
            let remote = try JSONDecoder().decode(Res.self, from: data).state

            var backPush: [String: Any] = [:]
            var didRestoreReaderData = false

            // 1. 朗读配置（含自建端口地址、官方/自建预设、当前模式与语速）
            if let tts = boundTTS {
                if let rTTS = remote.ttsConfig {
                    let localIsDefaultEmpty = (tts.config == .default && tts.configUpdatedAt == 0)
                    if localIsDefaultEmpty || rTTS.updatedAt > tts.configUpdatedAt {
                        tts.applyRemoteConfig(rTTS.config, updatedAt: rTTS.updatedAt)
                    } else if tts.configUpdatedAt > rTTS.updatedAt {
                        let env = TTSConfigSyncEnvelope(config: tts.config, updatedAt: tts.configUpdatedAt)
                        if let dict = encodeCodableToJSONObject(env) { backPush["tts_config"] = dict }
                    }
                } else if tts.config != .default || tts.configUpdatedAt > 0 {
                    let ts = tts.configUpdatedAt > 0 ? tts.configUpdatedAt : Date().timeIntervalSince1970
                    let env = TTSConfigSyncEnvelope(config: tts.config, updatedAt: ts)
                    if let dict = encodeCodableToJSONObject(env) { backPush["tts_config"] = dict }
                }

                // 若自建接口地址仍为空，顺手用沙盒 Colab 已配置的 Drama 3 地址兜底填上
                if tts.config.selfHostedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let st = try? await fetchColabStatus(),
                   !st.config.ttsBaseUrl.isEmpty {
                    tts.seedSelfHostedBaseURLIfEmpty(st.config.ttsBaseUrl)
                }
            }

            // 2. 阅读排版偏好
            if let theme = boundTheme {
                if let rTheme = remote.readerTheme {
                    if theme.updatedAt == 0 || rTheme.updatedAt > theme.updatedAt {
                        theme.applyRemoteTheme(rTheme)
                    } else if theme.updatedAt > rTheme.updatedAt {
                        if let dict = encodeCodableToJSONObject(theme.exportSyncState()) { backPush["reader_theme"] = dict }
                    }
                } else if theme.updatedAt > 0 {
                    if let dict = encodeCodableToJSONObject(theme.exportSyncState()) { backPush["reader_theme"] = dict }
                }
            }

            // 3. 阅读进度按书合并
            if let remoteProg = remote.readerProgress {
                var pushProg: [String: ReaderProgressRecord] = [:]
                for (pid, rRec) in remoteProg {
                    if let localRec = loadReadingProgress(projectId: pid) {
                        if rRec.updatedAt > localRec.updatedAt {
                            writeLocalReadingProgress(rRec, projectId: pid)
                            didRestoreReaderData = true
                        } else if localRec.updatedAt > rRec.updatedAt {
                            pushProg[pid] = localRec
                        }
                    } else {
                        writeLocalReadingProgress(rRec, projectId: pid)
                        didRestoreReaderData = true
                    }
                }
                if !pushProg.isEmpty {
                    backPush["reader_progress"] = encodeProgressMap(pushProg)
                }
            }

            // 4. 书签按书合并
            if let remoteBms = remote.bookmarks {
                var pushBms: [String: Any] = [:]
                for (pid, rBucket) in remoteBms {
                    let localItems = loadBookmarks(projectId: pid)
                    let localTs = UserDefaults.standard.double(forKey: bookmarksUpdatedAtKey(pid))
                    if (localItems.isEmpty && localTs == 0) || rBucket.updatedAt > localTs {
                        writeLocalBookmarks(rBucket.items, projectId: pid, updatedAt: rBucket.updatedAt)
                        didRestoreReaderData = true
                    } else if localTs > rBucket.updatedAt {
                        let bucket = BookmarkSyncBucket(items: localItems, updatedAt: localTs)
                        if let dict = encodeCodableToJSONObject(bucket) { pushBms[pid] = dict }
                    }
                }
                if !pushBms.isEmpty {
                    backPush["bookmarks"] = pushBms
                }
            }

            if !backPush.isEmpty {
                await pushUserStatePatch(backPush)
            }
            if didRestoreReaderData {
                userStateSyncedSubject.send()
            }
        } catch {
            // 兼容旧版服务端尚未提供 /api/user_state 时的静默降级
        }
    }

    // MARK: - Composer Draft Persistence

    private func draftStorageKey(projectId: String?, conversationId: String?) -> String {
        let p = projectId ?? "__global__"
        let c = conversationId ?? "__default__"
        return "novelagy.draft.\(p).\(c)"
    }

    func loadDraftText(projectId: String?, conversationId: String?) -> String {
        let key = draftStorageKey(projectId: projectId, conversationId: conversationId)
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            return saved
        }
        // 兼容刚创建会话或尚未加载 convId 前写在项目默认槽位里的草稿
        if conversationId != nil {
            let fallbackKey = draftStorageKey(projectId: projectId, conversationId: nil)
            if let fallback = UserDefaults.standard.string(forKey: fallbackKey), !fallback.isEmpty {
                return fallback
            }
        }
        return ""
    }

    func saveDraftText(_ text: String, projectId: String?, conversationId: String?) {
        let key = draftStorageKey(projectId: projectId, conversationId: conversationId)
        if text.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
            if conversationId != nil {
                UserDefaults.standard.removeObject(forKey: draftStorageKey(projectId: projectId, conversationId: nil))
            }
        } else {
            UserDefaults.standard.set(text, forKey: key)
        }
    }

    func loadDraftAttachments(projectId: String?, conversationId: String?) -> [UploadedAttachment] {
        let key = draftStorageKey(projectId: projectId, conversationId: conversationId)
        if let cached = draftAttachmentsByKey[key] {
            return cached
        }
        if let data = UserDefaults.standard.data(forKey: "\(key).atts"),
           let decoded = try? JSONDecoder().decode([UploadedAttachment].self, from: data) {
            draftAttachmentsByKey[key] = decoded
            return decoded
        }
        return []
    }

    func saveDraftAttachments(_ items: [UploadedAttachment], projectId: String?, conversationId: String?) {
        let key = draftStorageKey(projectId: projectId, conversationId: conversationId)
        if items.isEmpty {
            draftAttachmentsByKey.removeValue(forKey: key)
            UserDefaults.standard.removeObject(forKey: "\(key).atts")
        } else {
            draftAttachmentsByKey[key] = items
            if let data = try? JSONEncoder().encode(items) {
                UserDefaults.standard.set(data, forKey: "\(key).atts")
            }
        }
    }

    // MARK: - Conversations & Attachments API

    func refreshConversations(projectId: String) async {
        do {
            let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
            let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/conversations")
            let (data, _) = try await session.data(for: req)
            struct Res: Codable { let conversations: [ConversationSummary] }
            let list = try JSONDecoder().decode(Res.self, from: data).conversations
            self.conversations = list

            let savedLastId = UserDefaults.standard.string(forKey: "novelagy.lastConv.\(projectId)")
            if let current = activeConversationId, list.contains(where: { $0.id == current }) {
                await loadConversationHistory(projectId: projectId, convId: current)
            } else if let savedLastId, list.contains(where: { $0.id == savedLastId }) {
                activeConversationId = savedLastId
                await loadConversationHistory(projectId: projectId, convId: savedLastId)
            } else if let nonEmpty = list.first(where: { $0.messageCount > 0 }) {
                activeConversationId = nonEmpty.id
                await loadConversationHistory(projectId: projectId, convId: nonEmpty.id)
            } else if let first = list.first {
                activeConversationId = first.id
                await loadConversationHistory(projectId: projectId, convId: first.id)
            } else {
                activeConversationId = nil
                messages = []
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// 从阅读器切回 AGY 重写时，优先保证选中最近有消息的本轮老对话（绝不无故打开空白新对话）
    func ensureLatestNonEmptyConversation(projectId: String) async {
        if let cid = activeConversationId,
           let cur = conversations.first(where: { $0.id == cid }),
           cur.messageCount > 0 || !messages.isEmpty {
            return
        }
        if let nonEmpty = conversations.first(where: { $0.messageCount > 0 }) {
            activeConversationId = nonEmpty.id
            await loadConversationHistory(projectId: projectId, convId: nonEmpty.id)
            return
        }
        await refreshConversations(projectId: projectId)
    }

    func createConversation(projectId: String, title: String = "新对话") async -> ConversationSummary? {
        do {
            let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
            let body = try JSONSerialization.data(withJSONObject: ["title": title])
            let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/conversations", method: "POST", body: body)
            let (data, _) = try await session.data(for: req)
            struct RawConv: Codable {
                let id: String
                let title: String
                let agy_conversation_id: String?
                let created_at: Double
                let updated_at: Double
            }
            struct Res: Codable { let conversation: RawConv }
            let raw = try JSONDecoder().decode(Res.self, from: data).conversation
            let summary = ConversationSummary(
                id: raw.id,
                title: raw.title,
                agyConversationId: raw.agy_conversation_id,
                createdAt: raw.created_at,
                updatedAt: raw.updated_at,
                messageCount: 0
            )
            conversations.insert(summary, at: 0)
            activeConversationId = summary.id
            messages = []
            return summary
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func loadConversationHistory(projectId: String, convId: String) async {
        // 如果该会话正在后台实时流式生成，直接恢复实时流式消息缓存，不丢失当前进度
        if streamingConversationIds.contains(convId), let live = liveMessagesByConv[convId] {
            messages = live
            return
        }
        do {
            let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
            let req = try authorizedRequest(path: "/api/projects/\(encodedPid)/conversations/\(convId)")
            let (data, _) = try await session.data(for: req)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let conv = root["conversation"] as? [String: Any],
                  let rawMsgs = conv["messages"] as? [[String: Any]] else {
                messages = []
                return
            }
            messages = rawMsgs.map { item in
                let id = item["id"] as? String ?? UUID().uuidString
                let role = item["role"] as? String ?? "assistant"
                let text = item["text"] as? String ?? ""
                let thought = item["thought"] as? String ?? ""
                let ts = item["timestamp"] as? Double ?? Date().timeIntervalSince1970
                let displayAtts = item["display_attachments"] as? [String]
                let attachPaths = item["attachment_paths"] as? [String] ?? []
                let attachNames = displayAtts ?? attachPaths.map { URL(fileURLWithPath: $0).lastPathComponent }

                var excerpt: ExcerptContext?
                if let exObj = item["excerpt_context"] as? [String: Any],
                   let exData = try? JSONSerialization.data(withJSONObject: exObj) {
                    excerpt = try? JSONDecoder().decode(ExcerptContext.self, from: exData)
                }

                let rawTools = item["tool_calls"] as? [[String: Any]] ?? []
                let toolItems = rawTools.map { t in
                    let tId = t["id"] as? String ?? UUID().uuidString
                    let tName = t["name"] as? String ?? "tool"
                    let argsObj = t["args"] as? [String: Any] ?? [:]
                    let summary = argsObj.values.first.map { "\($0)" } ?? ""
                    let completed = t["completed"] as? Bool ?? true
                    let ok = t["ok"] as? Bool ?? true
                    return ToolCallItem(id: tId, name: tName, argsSummary: summary, isCompleted: completed, isSuccess: ok)
                }

                let rawSubs = item["subagents"] as? [[String: Any]] ?? []
                let subItems = rawSubs.map { s in
                    SubagentTaskItem(
                        id: s["id"] as? String ?? UUID().uuidString,
                        role: s["role"] as? String ?? "子代理",
                        summary: s["summary"] as? String ?? "",
                        status: s["status"] as? String ?? "completed"
                    )
                }

                return ChatMessageItem(
                    id: id,
                    role: role,
                    text: text,
                    thought: thought,
                    toolCalls: toolItems,
                    subagents: subItems,
                    excerptContext: excerpt,
                    attachmentNames: attachNames,
                    isStreaming: false,
                    timestamp: ts
                )
            }

            // 如果电脑端此时仍在后台运行该会话（手机关机/杀后台重连恢复）
            if let live = root["live"] as? [String: Any] {
                let aid = live["assistant_message_id"] as? String ?? UUID().uuidString
                let liveThought = live["thought"] as? String ?? ""
                let liveText = live["text"] as? String ?? ""
                let rawLiveTools = live["tool_calls"] as? [[String: Any]] ?? []
                let liveTools = rawLiveTools.map { t in
                    let tId = t["id"] as? String ?? UUID().uuidString
                    let tName = t["name"] as? String ?? "tool"
                    let argsObj = t["args"] as? [String: Any] ?? [:]
                    let summary = argsObj.values.first.map { "\($0)" } ?? ""
                    return ToolCallItem(
                        id: tId,
                        name: tName,
                        argsSummary: summary,
                        isCompleted: t["completed"] as? Bool ?? false,
                        isSuccess: t["ok"] as? Bool ?? true
                    )
                }
                let rawLiveSubs = live["subagents"] as? [[String: Any]] ?? []
                let liveSubs = rawLiveSubs.map { s in
                    SubagentTaskItem(
                        id: s["id"] as? String ?? UUID().uuidString,
                        role: s["role"] as? String ?? "子代理",
                        summary: s["summary"] as? String ?? "",
                        status: s["status"] as? String ?? "running"
                    )
                }
                let liveMsg = ChatMessageItem(
                    id: aid,
                    role: "assistant",
                    text: liveText,
                    thought: liveThought,
                    toolCalls: liveTools,
                    subagents: liveSubs,
                    excerptContext: nil,
                    attachmentNames: [],
                    isStreaming: true,
                    timestamp: Date().timeIntervalSince1970
                )
                messages.append(liveMsg)
                streamingConversationIds.insert(convId)
                liveMessagesByConv[convId] = messages
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func uploadAttachment(projectId: String, fileName: String, data: Data) async throws -> UploadedAttachment {
        let encodedPid = projectId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? projectId
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(data)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        let req = try authorizedRequest(
            path: "/api/projects/\(encodedPid)/attachments",
            method: "POST",
            body: body,
            contentType: "multipart/form-data; boundary=\(boundary)"
        )
        let (respData, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw NSError(domain: "NovelAGY", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: extractError(respData)])
        }
        struct Res: Codable { let attachment: UploadedAttachment }
        return try JSONDecoder().decode(Res.self, from: respData).attachment
    }

    // MARK: - WebSocket Streaming

    private func connectWebSocket(pairing: ServerPairing) {
        disconnectWebSocket()
        guard let url = URL(string: pairing.wsURLString(token: pairing.token)) else { return }

        let task = session.webSocketTask(with: url)
        self.webSocketTask = task
        task.resume()
        self.isConnected = true

        receiveTask = Task { [weak self] in
            await self?.listenLoop(task: task)
        }
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, let ws = self.webSocketTask else { break }
                try? await ws.send(.string("{\"type\":\"ping\"}"))
            }
        }
    }

    private func disconnectWebSocket() {
        reconnectTask?.cancel()
        receiveTask?.cancel()
        pingTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
    }

    private func listenLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                if case .string(let text) = message {
                    handleWebSocketText(text)
                }
            } catch {
                self.isConnected = false
                if !Task.isCancelled, let pairing = self.pairing {
                    reconnectTask?.cancel()
                    reconnectTask = Task { [weak self] in
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        guard !Task.isCancelled else { return }
                        self?.connectWebSocket(pairing: pairing)
                    }
                }
                break
            }
        }
    }

    private func handleWebSocketText(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mtype = json["type"] as? String else { return }

        if mtype == "audiobook.progress" {
            if let job = try? JSONDecoder().decode(AudiobookJobProgress.self, from: data) {
                activeAudiobookJob = job
                if job.status == "completed" || job.completedChapters > 0, job.projectId == selectedProjectId {
                    Task { _ = try? await fetchAudiobookStatus(projectId: job.projectId) }
                }
            }
            return
        }

        if mtype == "igs.updated" {
            if let sid = json["session_id"] as? String {
                igsUpdatedSubject.send(sid)
                Task { await refreshIGSSessions() }
            }
            return
        }

        if mtype == "chapter.updated" {
            if let pid = json["project_id"] as? String,
               let cid = json["chapter_id"] as? String {
                chapterUpdatedSubject.send((pid, cid))
                BackgroundKeepAliveManager.shared.notifyProgress(
                    title: "《\(pid)》章节已更新",
                    body: "电脑端刚刚保存了 \(cid)",
                    throttle: false
                )
            }
            return
        }

        if mtype == "chat.event" {
            let convId = json["conversation_id"] as? String ?? ""
            let event = json["event"] as? String ?? ""
            let evData = json["data"] as? [String: Any] ?? [:]
            let pid = json["project_id"] as? String ?? (selectedProjectId ?? "小说")
            guard !convId.isEmpty else { return }

            var targetList = (convId == activeConversationId) ? messages : (liveMessagesByConv[convId] ?? [])

            func ensureAssistant() {
                if let last = targetList.last, last.role == "assistant", last.isStreaming {
                    return
                }
                targetList.append(
                    ChatMessageItem(
                        id: UUID().uuidString,
                        role: "assistant",
                        text: "",
                        thought: "",
                        toolCalls: [],
                        subagents: [],
                        excerptContext: nil,
                        attachmentNames: [],
                        isStreaming: true,
                        timestamp: Date().timeIntervalSince1970
                    )
                )
            }

            switch event {
            case "status":
                streamingConversationIds.insert(convId)
                ensureAssistant()
                if let aid = evData["assistant_message_id"] as? String, !aid.isEmpty,
                   let lastIdx = targetList.indices.last, targetList[lastIdx].role == "assistant" {
                    let existing = targetList[lastIdx]
                    targetList[lastIdx] = ChatMessageItem(
                        id: aid,
                        role: existing.role,
                        text: existing.text,
                        thought: existing.thought,
                        toolCalls: existing.toolCalls,
                        subagents: existing.subagents,
                        excerptContext: existing.excerptContext,
                        attachmentNames: existing.attachmentNames,
                        isStreaming: existing.isStreaming,
                        timestamp: existing.timestamp
                    )
                }
                BackgroundKeepAliveManager.shared.notifyProgress(
                    title: "《\(pid)》正在创作中",
                    body: "电脑端 Antigravity 已开始执行任务",
                    throttle: true
                )

            case "thought_delta":
                streamingConversationIds.insert(convId)
                ensureAssistant()
                let delta = evData["text"] as? String ?? ""
                targetList[targetList.count - 1].thought += delta

            case "text_delta":
                streamingConversationIds.insert(convId)
                ensureAssistant()
                let delta = evData["text"] as? String ?? ""
                targetList[targetList.count - 1].text += delta
                BackgroundKeepAliveManager.shared.notifyProgress(
                    title: "《\(pid)》正在输出正文",
                    body: "已生成 \(targetList[targetList.count - 1].text.count) 字",
                    throttle: true
                )

            case "tool_call":
                streamingConversationIds.insert(convId)
                ensureAssistant()
                let tId = evData["id"] as? String ?? UUID().uuidString
                let tName = evData["name"] as? String ?? "tool"
                let argsObj = evData["args"] as? [String: Any] ?? [:]
                let summary = argsObj.values.first.map { "\($0)" } ?? ""
                targetList[targetList.count - 1].toolCalls.append(
                    ToolCallItem(id: tId, name: tName, argsSummary: summary, isCompleted: false)
                )
                BackgroundKeepAliveManager.shared.notifyProgress(
                    title: "《\(pid)》执行工具中",
                    body: "正在调用：\(tName.prefix(40))",
                    throttle: true
                )

            case "tool_result":
                if let lastIdx = targetList.indices.last, targetList[lastIdx].role == "assistant" {
                    let tId = evData["id"] as? String ?? ""
                    let ok = evData["ok"] as? Bool ?? true
                    if let idx = targetList[lastIdx].toolCalls.firstIndex(where: { !tId.isEmpty && $0.id == tId }) {
                        targetList[lastIdx].toolCalls[idx].isCompleted = true
                        targetList[lastIdx].toolCalls[idx].isSuccess = ok
                    } else if !targetList[lastIdx].toolCalls.isEmpty {
                        let lastTool = targetList[lastIdx].toolCalls.count - 1
                        targetList[lastIdx].toolCalls[lastTool].isCompleted = true
                        targetList[lastIdx].toolCalls[lastTool].isSuccess = ok
                    }
                }

            case "subagent_update":
                streamingConversationIds.insert(convId)
                ensureAssistant()
                let sid = evData["id"] as? String ?? ""
                if !sid.isEmpty, let lastIdx = targetList.indices.last {
                    if let role = evData["role"] as? String {
                        let summary = evData["summary"] as? String ?? ""
                        let status = evData["status"] as? String ?? "running"
                        if let existingIdx = targetList[lastIdx].subagents.firstIndex(where: { $0.id == sid }) {
                            targetList[lastIdx].subagents[existingIdx].role = role
                            targetList[lastIdx].subagents[existingIdx].summary = summary
                            targetList[lastIdx].subagents[existingIdx].status = status
                        } else {
                            targetList[lastIdx].subagents.append(
                                SubagentTaskItem(id: sid, role: role, summary: summary, status: status)
                            )
                        }
                        BackgroundKeepAliveManager.shared.notifyProgress(
                            title: "《\(pid)》子代理运行中",
                            body: "\(role)：\(summary.prefix(36))",
                            throttle: false
                        )
                    } else if let status = evData["status"] as? String,
                              let existingIdx = targetList[lastIdx].subagents.firstIndex(where: { $0.id == sid }) {
                        targetList[lastIdx].subagents[existingIdx].status = status
                    }
                }

            case "done":
                if let lastIdx = targetList.indices.last, targetList[lastIdx].role == "assistant" {
                    targetList[lastIdx].isStreaming = false
                }
                streamingConversationIds.remove(convId)
                BackgroundKeepAliveManager.shared.notifyFinished(
                    title: "《\(pid)》Antigravity 已完成",
                    body: targetList.last?.text.prefix(60).description ?? "本轮生成已完成，点击查看"
                )

            case "error":
                ensureAssistant()
                let msg = evData["message"] as? String ?? "发生未知错误"
                if targetList[targetList.count - 1].text.isEmpty {
                    targetList[targetList.count - 1].text = "⚠️ \(msg)"
                } else {
                    targetList[targetList.count - 1].text += "\n\n⚠️ \(msg)"
                }
                targetList[targetList.count - 1].isStreaming = false
                streamingConversationIds.remove(convId)
                BackgroundKeepAliveManager.shared.notifyFinished(
                    title: "《\(pid)》任务异常",
                    body: String(msg.prefix(80))
                )

            default:
                break
            }

            liveMessagesByConv[convId] = targetList
            if convId == activeConversationId {
                messages = targetList
            }
            if !streamingConversationIds.contains(convId) {
                liveMessagesByConv.removeValue(forKey: convId)
            }
        }
    }

    private func ensureStreamingAssistantMessage() {
        if let last = messages.last, last.role == "assistant", last.isStreaming {
            return
        }
        messages.append(
            ChatMessageItem(
                id: UUID().uuidString,
                role: "assistant",
                text: "",
                thought: "",
                toolCalls: [],
                subagents: [],
                excerptContext: nil,
                attachmentNames: [],
                isStreaming: true,
                timestamp: Date().timeIntervalSince1970
            )
        )
    }

    func resumeOnForeground() async {
        guard let pairing else { return }
        if webSocketTask == nil || !isConnected {
            connectWebSocket(pairing: pairing)
        }
        if let pid = selectedProjectId, let cid = activeConversationId {
            await loadConversationHistory(projectId: pid, convId: cid)
        }
    }

    func sendChatMessage(
        projectId: String,
        text: String,
        model: String = "flash",
        effort: String = "medium",
        excerptContext: ExcerptContext? = nil,
        attachments: [UploadedAttachment] = []
    ) async {
        if activeConversationId == nil {
            _ = await createConversation(projectId: projectId, title: String(text.prefix(18)))
        }
        guard let convId = activeConversationId else { return }

        let displayNames = attachments.map { att -> String in
            if let count = att.extractedPaths?.count, count > 0 {
                return "\(att.originalName) (\(count)文件)"
            }
            return att.originalName
        }

        let userMsgId = UUID().uuidString
        let userMsg = ChatMessageItem(
            id: userMsgId,
            role: "user",
            text: text,
            thought: "",
            toolCalls: [],
            subagents: [],
            excerptContext: excerptContext,
            attachmentNames: displayNames,
            isStreaming: false,
            timestamp: Date().timeIntervalSince1970
        )
        messages.append(userMsg)
        // 立刻插入 AI 占位气泡，避免冷启动期间空白无响应
        ensureStreamingAssistantMessage()
        streamingConversationIds.insert(convId)
        liveMessagesByConv[convId] = messages

        if webSocketTask == nil || !isConnected, let pairing {
            connectWebSocket(pairing: pairing)
            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        var allPaths: [String] = []
        for att in attachments {
            if let extracted = att.extractedPaths, !extracted.isEmpty {
                allPaths.append(contentsOf: extracted)
            } else {
                allPaths.append(att.path)
            }
        }

        var payload: [String: Any] = [
            "type": "chat.send",
            "project_id": projectId,
            "conversation_id": convId,
            "client_message_id": userMsgId,
            "text": text,
            "model": model,
            "effort": effort,
            "attachment_paths": allPaths,
            "display_attachments": displayNames,
        ]
        if let excerptContext,
           let exData = try? JSONEncoder().encode(excerptContext),
           let exObj = try? JSONSerialization.jsonObject(with: exData) {
            payload["excerpt_context"] = exObj
        }

        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: data, encoding: .utf8) {
            do {
                guard let ws = webSocketTask else {
                    throw NSError(domain: "NovelAGY", code: -1, userInfo: [NSLocalizedDescriptionKey: "WebSocket 未连接到电脑"])
                }
                try await ws.send(.string(str))
            } catch {
                if let lastIdx = messages.indices.last, messages[lastIdx].role == "assistant" {
                    messages[lastIdx].text = "⚠️ 发送失败：\(error.localizedDescription)\n请确认电脑端 Antigravity 的 NovelAGY 插件开关已开启后点「同步刷新」。"
                    messages[lastIdx].isStreaming = false
                }
                streamingConversationIds.remove(convId)
                liveMessagesByConv.removeValue(forKey: convId)
            }
        }
    }

    func cancelStreaming() async {
        guard let convId = activeConversationId else { return }
        let payload: [String: Any] = ["type": "chat.cancel", "conversation_id": convId]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let str = String(data: data, encoding: .utf8) {
            try? await webSocketTask?.send(.string(str))
        }
        streamingConversationIds.remove(convId)
        liveMessagesByConv.removeValue(forKey: convId)
        if let lastIdx = messages.indices.last, messages[lastIdx].role == "assistant" {
            messages[lastIdx].isStreaming = false
        }
    }

    func recallMessage(messageId: String) async {
        if isStreaming {
            await cancelStreaming()
        }
        if let idx = messages.firstIndex(where: { $0.id == messageId }) {
            let target = messages[idx]
            messages.remove(at: idx)
            // 若撤回用户消息且紧随一条空占位/报错，一并清理前端界面
            if target.role == "user", idx < messages.count, messages[idx].role == "assistant",
               (messages[idx].text.isEmpty || messages[idx].text.hasPrefix("⚠️")) {
                let extraId = messages[idx].id
                messages.remove(at: idx)
                await deleteMessageOnServer(messageId: extraId)
            }
        }
        await deleteMessageOnServer(messageId: messageId)
    }

    private func deleteMessageOnServer(messageId: String) async {
        guard let pid = selectedProjectId, let cid = activeConversationId else { return }
        let encodedPid = pid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pid
        let encodedCid = cid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cid
        let encodedMid = messageId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? messageId
        guard let req = try? authorizedRequest(
            path: "/api/projects/\(encodedPid)/conversations/\(encodedCid)/messages/\(encodedMid)",
            method: "DELETE"
        ) else { return }
        _ = try? await session.data(for: req)
    }

    // MARK: - IGS 沉浸式 Galgame 模式 API

    func switchAppMode(to newMode: AppRunMode) async {
        guard appMode != newMode else { return }
        if appMode == .novel, let pid = selectedProjectId, !pid.hasPrefix("igs:") {
            UserDefaults.standard.set(pid, forKey: "novelagy.lastNovelProjectId")
        }
        appMode = newMode
        if newMode == .igs {
            await refreshIGSSessions()
            if let sid = selectedIGSSessionId ?? igsSessions.first?.id {
                selectedIGSSessionId = sid
                selectedProjectId = "igs:\(sid)"
                await refreshConversations(projectId: "igs:\(sid)")
            } else {
                selectedProjectId = nil
                conversations = []
                messages = []
            }
        } else {
            let savedNovel = UserDefaults.standard.string(forKey: "novelagy.lastNovelProjectId")
            if let pid = savedNovel, projects.contains(where: { $0.id == pid }) {
                selectedProjectId = pid
            } else {
                selectedProjectId = projects.first?.id
            }
            if let pid = selectedProjectId {
                await refreshConversations(projectId: pid)
                await refreshChapters(projectId: pid)
            } else {
                conversations = []
                messages = []
            }
        }
    }

    func selectIGSSession(_ sid: String) async {
        selectedIGSSessionId = sid
        let pid = "igs:\(sid)"
        selectedProjectId = pid
        await refreshConversations(projectId: pid)
        igsUpdatedSubject.send(sid)
    }

    func buildIGSHostURL(sessionId: String?) -> URL? {
        guard let pairing else { return nil }
        let baseStr = pairing.baseURLString
        // 提取反代路径前缀（如 https://118.89.172.171/novelagy -> /novelagy；局域网直连 -> ""）
        var basePrefix = ""
        if let parsed = URL(string: baseStr) {
            let p = parsed.path
            if !p.isEmpty && p != "/" {
                basePrefix = p.hasSuffix("/") ? String(p.dropLast()) : p
            }
        }
        var comps = URLComponents(string: "\(baseStr)/igs-host/index.html")
        var items: [URLQueryItem] = [
            URLQueryItem(name: "token", value: pairing.token),
            URLQueryItem(name: "model", value: selectedModel),
        ]
        if !basePrefix.isEmpty {
            items.append(URLQueryItem(name: "base", value: basePrefix))
        }
        if let sid = sessionId, !sid.isEmpty {
            items.append(URLQueryItem(name: "session", value: sid))
        }
        comps?.queryItems = items
        return comps?.url
    }

    func refreshIGSSessions() async {
        guard let req = try? authorizedRequest(path: "/api/igs/sessions") else { return }
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200 else { return }
            struct Res: Codable {
                let sessions: [IGSSessionSummary]
                let igsStatus: IGSVersionStatus?
                enum CodingKeys: String, CodingKey {
                    case sessions
                    case igsStatus = "igs_status"
                }
            }
            let decoded = try JSONDecoder().decode(Res.self, from: data)
            self.igsSessions = decoded.sessions
            self.igsVersionStatus = decoded.igsStatus
            if selectedIGSSessionId == nil || !decoded.sessions.contains(where: { $0.id == selectedIGSSessionId }) {
                selectedIGSSessionId = decoded.sessions.first?.id
            }
        } catch {
            // 静默忽略旧版服务端未升级时的 404
        }
    }

    func createIGSSession(name: String, characterName: String = "", firstMessage: String = "", description: String = "") async throws -> IGSSessionSummary {
        let payload: [String: Any] = [
            "name": name,
            "character_name": characterName,
            "first_message": firstMessage,
            "description": description,
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let req = try authorizedRequest(path: "/api/igs/sessions", method: "POST", body: body)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "NovelAGY", code: 400, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        struct Res: Codable { let session: IGSSessionSummary }
        let created = try JSONDecoder().decode(Res.self, from: data).session
        await refreshIGSSessions()
        await selectIGSSession(created.id)
        return created
    }

    func importIGSCharacterCard(fileName: String, data fileData: Data) async throws -> IGSSessionSummary {
        guard let pairing else {
            throw NSError(domain: "NovelAGY", code: 401, userInfo: [NSLocalizedDescriptionKey: "尚未连接主机"])
        }
        guard let url = URL(string: "\(pairing.baseURLString)/api/igs/sessions/import_card") else {
            throw NSError(domain: "NovelAGY", code: -1, userInfo: [NSLocalizedDescriptionKey: "无效导入地址"])
        }
        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        body.append(fileData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("Bearer \(pairing.token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let (respData, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "NovelAGY", code: 400, userInfo: [NSLocalizedDescriptionKey: extractError(respData)])
        }
        struct Res: Codable { let session: IGSSessionSummary }
        let imported = try JSONDecoder().decode(Res.self, from: respData).session
        await refreshIGSSessions()
        await selectIGSSession(imported.id)
        return imported
    }

    func deleteIGSSession(sessionId: String) async throws {
        let enc = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let req = try authorizedRequest(path: "/api/igs/sessions/\(enc)", method: "DELETE")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "NovelAGY", code: 400, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        await refreshIGSSessions()
        if selectedIGSSessionId == sessionId {
            if let next = igsSessions.first?.id {
                await selectIGSSession(next)
            } else {
                selectedIGSSessionId = nil
                selectedProjectId = nil
                conversations = []
                messages = []
            }
        }
    }

    func syncIGSUpstream(ref: String = "main") async throws -> String {
        isSyncingIGS = true
        defer { isSyncingIGS = false }
        let body = try JSONSerialization.data(withJSONObject: ["ref": ref])
        var req = try authorizedRequest(path: "/api/igs/sync", method: "POST", body: body)
        req.timeoutInterval = 240
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "NovelAGY", code: 500, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        await refreshIGSSessions()
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let msg = obj["message"] as? String {
            return msg
        }
        return "已同步作者最新版 IGS"
    }

    func appendIGSTurn(sessionId: String, userText: String, assistantText: String) async throws {
        let enc = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let body = try JSONSerialization.data(withJSONObject: [
            "user_text": userText,
            "assistant_text": assistantText,
        ])
        let req = try authorizedRequest(path: "/api/igs/sessions/\(enc)/append_turn", method: "POST", body: body)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw NSError(domain: "NovelAGY", code: 400, userInfo: [NSLocalizedDescriptionKey: extractError(data)])
        }
        igsUpdatedSubject.send(sessionId)
    }

    private func extractError(_ data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let detail = obj["detail"] as? String {
            return detail
        }
        return "请求失败"
    }
}
