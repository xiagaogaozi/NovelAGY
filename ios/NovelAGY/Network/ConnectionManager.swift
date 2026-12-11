import Foundation
import Combine

@MainActor
final class ConnectionManager: ObservableObject {
    @Published var appMode: AppRunMode = AppRunMode(rawValue: UserDefaults.standard.string(forKey: "novelagy.appRunMode") ?? "") ?? .novel {
        didSet { UserDefaults.standard.set(appMode.rawValue, forKey: "novelagy.appRunMode") }
    }
    @Published var igsSessions: [IGSSessionSummary] = []
    @Published var selectedIGSSessionId: String? {
        didSet { if let sid = selectedIGSSessionId { UserDefaults.standard.set(sid, forKey: "novelagy.selectedIGSSessionId") } }
    }
    @Published var igsVersionStatus: IGSVersionStatus?
    @Published var isSyncingIGS = false

    @Published var pairing: ServerPairing?
    @Published var isConnected = false
    @Published var serverHostName = ""
    @Published var serverPluginVersion = ""
    @Published var serverGitCommit = ""
    @Published var projects: [NovelProject] = []
    @Published var selectedProjectId: String? {
        didSet { if let id = selectedProjectId { UserDefaults.standard.set(id, forKey: "novelagy.selectedProjectId") } }
    }
    @Published var conversations: [ConversationSummary] = []
    @Published var activeConversationId: String? {
        didSet { if let pid = selectedProjectId, let cid = activeConversationId { UserDefaults.standard.set(cid, forKey: "novelagy.lastConv.\(pid)") } }
    }
    @Published var messages: [ChatMessageItem] = []
    @Published var streamingConversationIds: Set<String> = []
    @Published var lastError: String?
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

    var isStreaming: Bool { activeConversationId.map { streamingConversationIds.contains($0) } ?? false }
    var currentSubagents: [SubagentTaskItem] { messages.reversed().first { $0.role == "assistant" && !$0.subagents.isEmpty }?.subagents ?? [] }

    let chapterUpdatedSubject = PassthroughSubject<(String, String), Never>()
    let igsUpdatedSubject = PassthroughSubject<String, Never>()
    let userStateSyncedSubject = PassthroughSubject<Void, Never>()

    private let api = APIClient(timeout: 15)
    private let diskQueue = DispatchQueue(label: "com.novelagy.readerDiskCache", qos: .utility)
    private let pairingKeychainKey = "novelagy.pairing.json.v1"

    private var liveMessagesByConv: [String: [ChatMessageItem]] = [:]
    private var draftAttachmentsByKey: [String: [UploadedAttachment]] = [:]
    private var cachedChaptersByProject: [String: [ChapterSummary]] = [:]
    private var cachedDetailByKey: [String: ChapterDetail] = [:]

    private weak var boundTTS: SpeechTTSManager?
    private weak var boundTheme: ThemeManager?
    private var progressSyncTask, ttsSyncTask, themeSyncTask: Task<Void, Never>?
    private var pendingProgressPatch: [String: ReaderProgressRecord] = [:]

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask, pingTask, reconnectTask: Task<Void, Never>?

    init() {
        var restored: ServerPairing?
        if let data = UserDefaults.standard.data(forKey: "novelagy.pairing"), let s = try? JSONDecoder().decode(ServerPairing.self, from: data) {
            restored = s
        } else if let kc = KeychainStore.load(forKey: pairingKeychainKey).data(using: .utf8), let s = try? JSONDecoder().decode(ServerPairing.self, from: kc) {
            restored = s; UserDefaults.standard.set(kc, forKey: "novelagy.pairing")
        }
        if let saved = restored {
            pairing = saved
            selectedIGSSessionId = UserDefaults.standard.string(forKey: "novelagy.selectedIGSSessionId")
            selectedProjectId = (appMode == .igs && selectedIGSSessionId != nil) ? "igs:\(selectedIGSSessionId!)" : UserDefaults.standard.string(forKey: "novelagy.selectedProjectId")
            if let pid = selectedProjectId { activeConversationId = UserDefaults.standard.string(forKey: "novelagy.lastConv.\(pid)") }
            Task { await connectAndBootstrap() }
        }
    }

    func bindStateManagers(tts: SpeechTTSManager, theme: ThemeManager) {
        boundTTS = tts; boundTheme = theme
        tts.onConfigChanged = { [weak self] cfg, ts in self?.scheduleSyncTTSConfig(cfg, updatedAt: ts) }
        theme.onThemeChanged = { [weak self] state in self?.scheduleSyncTheme(state) }
        if isConnected { Task { await pullAndMergeRemoteUserState() } }
    }

    func savePairing(_ newPairing: ServerPairing) async throws {
        guard try await verifyHealth(pairing: newPairing) else { throw api.apiError("无法连接到电脑端服务") }
        pairing = newPairing
        if let encoded = try? JSONEncoder().encode(newPairing) {
            UserDefaults.standard.set(encoded, forKey: "novelagy.pairing")
            if let str = String(data: encoded, encoding: .utf8) { KeychainStore.save(str, forKey: pairingKeychainKey) }
        }
        await connectAndBootstrap()
    }

    func disconnectAndClear() {
        disconnectWebSocket()
        pairing = nil; isConnected = false; serverHostName = ""; serverPluginVersion = ""; serverGitCommit = ""
        projects = []; conversations = []; messages = []
        UserDefaults.standard.removeObject(forKey: "novelagy.pairing")
        KeychainStore.delete(forKey: pairingKeychainKey)
    }

    func connectAndBootstrap() async {
        guard let pairing else { return }
        do {
            guard try await verifyHealth(pairing: pairing) else { return }
            connectWebSocket(pairing: pairing)
            await pullAndMergeRemoteUserState()
            await refreshProjects(); await refreshIGSSessions(); await refreshModels(force: false)
            if appMode == .igs, let sid = selectedIGSSessionId {
                selectedProjectId = "igs:\(sid)"; await refreshConversations(projectId: "igs:\(sid)")
            }
        } catch { lastError = error.localizedDescription; isConnected = false }
    }

    private func verifyHealth(pairing: ServerPairing) async throws -> Bool {
        let (data, http) = try await api.rawData(pairing: pairing, path: "/api/health")
        guard http.statusCode == 200 else { return false }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let v = json["host_name"] as? String { serverHostName = v }
            if let v = json["plugin_version"] as? String { serverPluginVersion = v }
            if let v = json["git_commit"] as? String { serverGitCommit = v }
        }
        return true
    }

    func refreshModels(force: Bool = true) async {
        struct Res: Codable { let models: [AGYModelOption]; let defaultModel: String? }
        do {
            let res = try await api.request(Res.self, pairing: pairing, path: "/api/models?refresh=\(force ? "true" : "false")")
            guard !res.models.isEmpty else { return }
            availableModels = res.models
            if !res.models.contains(where: { $0.id == selectedModel }) {
                selectedModel = res.defaultModel.flatMap { def in res.models.contains { $0.id == def } ? def : nil } ?? res.models[0].id
            }
        } catch { lastError = error.localizedDescription }
    }

    func syncServerAndRefreshAll() async -> String {
        var note = ""
        if let pairing, let (data, _) = try? await api.rawData(pairing: pairing, path: "/api/plugin/update", method: "POST", timeout: 45),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let updated = (json["updated"] as? Bool) ?? false, restarting = (json["restarting"] as? Bool) ?? false, msg = (json["message"] as? String) ?? ""
            if let ver = json["version"] as? String, !ver.isEmpty { serverPluginVersion = ver }
            if let commit = json["commit"] as? String { serverGitCommit = commit }
            if updated && restarting {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                for _ in 0..<14 { if (try? await verifyHealth(pairing: pairing)) == true { break }; try? await Task.sleep(nanoseconds: 1_000_000_000) }
                note = "服务端已更新至 v\(serverPluginVersion)，"
            } else if !msg.isEmpty { note = updated ? "\(msg)；" : "\(msg)，" }
            else if updated { note = "服务端已拉取更新，" }
        }
        await connectAndBootstrap(); await refreshModels(force: true)
        return "\(note)已完成项目、对话与模型同步"
    }

    // MARK: - 小说项目与章节 CRUD + 泛型本地磁盘缓存

    func refreshProjects() async {
        struct Res: Codable { let projects: [NovelProject] }
        do {
            let list = try await api.request(Res.self, pairing: pairing, path: "/api/projects").projects
            projects = list
            if selectedProjectId == nil || !list.contains(where: { $0.id == selectedProjectId }) { selectedProjectId = list.first?.id }
            if let pid = selectedProjectId { await refreshConversations(projectId: pid); await refreshChapters(projectId: pid) }
        } catch { lastError = error.localizedDescription }
    }

    func refreshChapters(projectId: String) async { if let list = try? await fetchChapters(projectId: projectId) { chapters = list } }

    func createProject(name: String) async throws -> NovelProject {
        struct Res: Codable { let project: NovelProject }
        let created = try await api.request(Res.self, pairing: pairing, path: "/api/projects", method: "POST", jsonBody: ["name": name]).project
        await refreshProjects(); selectedProjectId = created.id; return created
    }

    func deleteProject(projectId: String) async throws {
        _ = try await api.rawData(pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)", method: "DELETE")
        if selectedProjectId == projectId { selectedProjectId = nil; activeConversationId = nil; conversations = []; messages = []; chapters = [] }
        await refreshProjects()
    }

    func deleteConversation(projectId: String, convId: String) async throws {
        _ = try await api.rawData(pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/conversations/\(convId.urlPathEncoded)", method: "DELETE")
        conversations.removeAll { $0.id == convId }
        if activeConversationId == convId {
            activeConversationId = conversations.first?.id
            if let nextId = activeConversationId { await loadConversationHistory(projectId: projectId, convId: nextId) } else { messages = [] }
        }
    }

    private func cacheDir(_ folder: String) -> URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent(folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func safeKey(_ raw: String) -> String {
        Data(raw.utf8).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func loadDiskCache<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let url = cacheDir("NovelAGYReaderCache")?.appendingPathComponent("\(safeKey(key)).json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.snakeCase.decode(type, from: data)
    }

    private func saveDiskCache<T: Encodable>(_ value: T, key: String) {
        guard let url = cacheDir("NovelAGYReaderCache")?.appendingPathComponent("\(safeKey(key)).json") else { return }
        diskQueue.async { if let data = try? JSONEncoder.snakeCase.encode(value) { try? data.write(to: url, options: .atomic) } }
    }

    func loadCachedChapters(projectId: String) -> [ChapterSummary]? {
        if let mem = cachedChaptersByProject[projectId] { return mem }
        guard let list = loadDiskCache([ChapterSummary].self, key: "chapters::\(projectId)") else { return nil }
        cachedChaptersByProject[projectId] = list; return list
    }

    func saveCachedChapters(_ list: [ChapterSummary], projectId: String) {
        cachedChaptersByProject[projectId] = list; saveDiskCache(list, key: "chapters::\(projectId)")
    }

    func loadCachedChapterDetail(projectId: String, chapterId: String) -> ChapterDetail? {
        let key = "\(projectId)::\(chapterId)"
        if let mem = cachedDetailByKey[key] { return mem }
        guard let det = loadDiskCache(ChapterDetail.self, key: "detail::\(key)") else { return nil }
        cachedDetailByKey[key] = det; return det
    }

    func saveCachedChapterDetail(_ detail: ChapterDetail, projectId: String) {
        let key = "\(projectId)::\(detail.id)"
        cachedDetailByKey[key] = detail; saveDiskCache(detail, key: "detail::\(key)")
    }

    /// 仅清理指定小说的章节正文内存/磁盘缓存，不改动阅读进度与书签记忆。
    func clearReaderDetailCache(projectId: String, chapterIds: [String] = []) {
        let prefix = "\(projectId)::"
        var keysToDelete = Set(chapterIds.map { "detail::\(prefix)\($0)" })
        for key in cachedDetailByKey.keys where key.hasPrefix(prefix) {
            keysToDelete.insert("detail::\(key)")
        }
        cachedDetailByKey = cachedDetailByKey.filter { !$0.key.hasPrefix(prefix) }
        if let dir = cacheDir("NovelAGYReaderCache"), !keysToDelete.isEmpty {
            let fileNames = keysToDelete.map { "\(safeKey($0)).json" }
            diskQueue.async {
                let fm = FileManager.default
                for name in fileNames { try? fm.removeItem(at: dir.appendingPathComponent(name)) }
            }
        }
    }

    func fetchChapters(projectId: String, forceRefresh: Bool = false) async throws -> [ChapterSummary] {
        struct Res: Codable { let chapters: [ChapterSummary] }
        let suffix = forceRefresh ? "?refresh=true" : ""
        let list = try await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/chapters\(suffix)", offMainThread: true).chapters
        saveCachedChapters(list, projectId: projectId); return list
    }

    func fetchChapterDetail(projectId: String, chapterId: String) async throws -> ChapterDetail {
        struct Res: Codable { let chapter: ChapterDetail }
        let detail = try await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/chapters/content?chapter_id=\(chapterId.urlQueryEncoded)").chapter
        saveCachedChapterDetail(detail, projectId: projectId); return detail
    }

    func fetchChaptersBatch(projectId: String, chapterIds: [String]) async -> [ChapterDetail] {
        guard !chapterIds.isEmpty else { return [] }
        struct Res: Codable { let chapters: [ChapterDetail] }
        guard let list = try? await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/chapters/batch", method: "POST", jsonBody: ["chapter_ids": chapterIds], offMainThread: true).chapters else { return [] }
        list.forEach { saveCachedChapterDetail($0, projectId: projectId) }; return list
    }

    func replaceExcerpt(projectId: String, chapterId: String, originalText: String, newText: String, offsetHint: Int?) async throws -> ChapterDetail {
        struct Res: Codable { let chapter: ChapterDetail }
        var body: [String: Any] = ["chapter_id": chapterId, "original_text": originalText, "new_text": newText]
        if let offsetHint { body["offset_hint"] = offsetHint }
        let updated = try await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/chapters/replace", method: "PATCH", jsonBody: body).chapter
        saveCachedChapterDetail(updated, projectId: projectId); return updated
    }

    func searchProject(projectId: String, query: String) async throws -> [SearchResultItem] {
        struct Res: Codable { let results: [SearchResultItem] }
        return try await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/search?q=\(query.urlQueryEncoded)").results
    }

    func replaceAllInProject(projectId: String, findText: String, replaceText: String) async throws -> GlobalReplaceResult {
        try await api.request(GlobalReplaceResult.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/replace_all", method: "POST", jsonBody: ["find_text": findText, "replace_text": replaceText])
    }

    func importBook(fileName: String, data: Data) async throws -> ImportedBookResponse {
        let mime = fileName.lowercased().hasSuffix(".epub") ? "application/epub+zip" : "text/plain; charset=utf-8"
        let res = try await api.uploadMultipart(ImportedBookResponse.self, pairing: pairing, path: "/api/projects/import", fileName: fileName, mimeType: mime, data: data, timeout: 120)
        await refreshProjects(); return res
    }

    // MARK: - Colab 控制器、离线配音与音色工坊 API

    private struct ColabRes: Codable { let status: ColabStatusResponse }
    func fetchColabStatus() async throws -> ColabStatusResponse { try await api.request(ColabStatusResponse.self, pairing: pairing, path: "/api/colab/status") }
    func startColabRemote() async throws -> ColabStatusResponse { try await api.request(ColabRes.self, pairing: pairing, path: "/api/colab/start", method: "POST").status }
    func shutdownColabRemote() async throws -> ColabStatusResponse { try await api.request(ColabRes.self, pairing: pairing, path: "/api/colab/shutdown", method: "POST").status }

    func updateColabConfig(notebookUrl: String?, ttsBaseUrl: String?, ttsApiKey: String?, defaultVoice: String?, keepBrowserAlive: Bool?) async throws -> ColabStatusResponse {
        var body: [String: Any] = [:]
        if let notebookUrl { body["notebook_url"] = notebookUrl }
        if let ttsBaseUrl { body["tts_base_url"] = ttsBaseUrl }
        if let ttsApiKey, !ttsApiKey.isEmpty { body["tts_api_key"] = ttsApiKey }
        if let defaultVoice { body["default_voice"] = defaultVoice }
        if let keepBrowserAlive { body["keep_browser_alive"] = keepBrowserAlive }
        return try await api.request(ColabRes.self, pairing: pairing, path: "/api/colab/config", method: "POST", jsonBody: body).status
    }

    func refreshColabQuotaRemote() async throws -> (ok: Bool, message: String?, status: ColabStatusResponse?) {
        struct Res: Codable { let ok: Bool; let message: String?; let status: ColabStatusResponse? }
        let r = try await api.request(Res.self, pairing: pairing, path: "/api/colab/quota", method: "POST", timeout: 45)
        return (r.ok, r.message, r.status)
    }

    private func localAudiobookDir(projectId: String, chapterId: String) -> URL? {
        cacheDir("NovelAGYAudiobooks")?.appendingPathComponent(safeKey("\(projectId)::\(chapterId)"), isDirectory: true)
    }

    func loadLocalOfflineAudiobook(projectId: String, chapterId: String) -> (manifest: AudiobookManifest, audioURL: URL)? {
        guard let dir = localAudiobookDir(projectId: projectId, chapterId: chapterId) else { return nil }
        let mURL = dir.appendingPathComponent("manifest.json"), aURL = dir.appendingPathComponent("audio.mp3")
        guard FileManager.default.fileExists(atPath: aURL.path), let data = try? Data(contentsOf: mURL),
              let manifest = try? JSONDecoder.snakeCase.decode(AudiobookManifest.self, from: data) else { return nil }
        return (manifest, aURL)
    }

    func fetchAudiobookStatus(projectId: String) async throws -> AudiobookProjectStatus {
        let res = try await api.request(AudiobookProjectStatus.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/audiobook/status")
        if projectId == selectedProjectId {
            readyAudiobookChapterIds = Set(res.readyChapterIds); readyAudiobookChapters = res.readyChapters
            if let j = res.job { activeAudiobookJob = j }
        }
        return res
    }

    func startAudiobookGeneration(projectId: String, chapterIds: [String]?, voice: String, speed: Double = 1.0, overwrite: Bool = false, autoStartColab: Bool = true, autoShutdownColab: Bool = true) async throws -> AudiobookJobProgress {
        struct Res: Codable { let job: AudiobookJobProgress }
        var body: [String: Any] = ["voice": voice, "speed": speed, "overwrite": overwrite, "auto_start_colab": autoStartColab, "auto_shutdown_colab": autoShutdownColab]
        if let chapterIds { body["chapter_ids"] = chapterIds }
        let job = try await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/audiobook/generate", method: "POST", jsonBody: body).job
        activeAudiobookJob = job; return job
    }

    func cancelAudiobookGeneration(projectId: String) async throws {
        struct Res: Codable { let job: AudiobookJobProgress? }
        if let j = try await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/audiobook/cancel", method: "POST").job { activeAudiobookJob = j }
    }

    func importAudiobookFile(projectId: String, chapterId: String?, fileName: String, data: Data, voice: String = "imported") async throws -> Int {
        struct Res: Codable { let importedCount: Int; let chapterIds: [String] }
        var path = "/api/projects/\(projectId.urlPathEncoded)/audiobook/import?voice=\(voice.urlQueryEncoded)"
        if let cid = chapterId, !cid.isEmpty { path += "&chapter_id=\(cid.urlQueryEncoded)" }
        let res = try await api.uploadMultipart(Res.self, pairing: pairing, path: path, fileName: fileName, mimeType: fileName.lowercased().hasSuffix(".zip") ? "application/zip" : "audio/mpeg", data: data, timeout: 300)
        if projectId == selectedProjectId { res.chapterIds.forEach { readyAudiobookChapterIds.insert($0) } }
        return res.importedCount
    }

    func fetchOrDownloadOfflineAudiobook(projectId: String, chapterId: String) async -> (manifest: AudiobookManifest, audioURL: URL)? {
        if let local = loadLocalOfflineAudiobook(projectId: projectId, chapterId: chapterId) { return local }
        guard let dir = localAudiobookDir(projectId: projectId, chapterId: chapterId) else { return nil }
        struct MRes: Codable { let manifest: AudiobookManifest }
        do {
            let pid = projectId.urlPathEncoded, cid = chapterId.urlQueryEncoded
            let manifest = try await api.request(MRes.self, pairing: pairing, path: "/api/projects/\(pid)/audiobook/chapter/manifest?chapter_id=\(cid)").manifest
            let (aData, _) = try await api.rawData(pairing: pairing, path: "/api/projects/\(pid)/audiobook/chapter/audio?chapter_id=\(cid)", timeout: 120)
            guard aData.count > 128 else { return nil }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let aURL = dir.appendingPathComponent("audio.mp3")
            try JSONEncoder.snakeCase.encode(manifest).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
            try aData.write(to: aURL, options: .atomic)
            if projectId == selectedProjectId { readyAudiobookChapterIds.insert(chapterId) }
            return (manifest, aURL)
        } catch { return nil }
    }

    func fetchCustomVoices(sync: Bool = false) async throws -> (voices: [CustomVoiceItem], syncedFromColab: Bool) {
        struct Res: Codable { let voices: [CustomVoiceItem]; let syncedFromColab: Bool? }
        let res = try await api.request(Res.self, pairing: pairing, path: sync ? "/api/colab/voices?sync=true" : "/api/colab/voices", timeout: sync ? 45 : 15)
        return (res.voices, res.syncedFromColab ?? false)
    }

    func cloneCustomVoice(voiceId: String, fileName: String, data: Data, transcript: String, startSec: Double?, endSec: Double?) async throws -> CloneVoiceResponse {
        var qs = ["voice_id=\(voiceId.urlQueryEncoded)"]
        let tr = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tr.isEmpty { qs.append("transcript=\(tr.urlQueryEncoded)") }
        if let s = startSec { qs.append(String(format: "start_sec=%.2f", s)) }
        if let e = endSec { qs.append(String(format: "end_sec=%.2f", e)) }
        return try await api.uploadMultipart(CloneVoiceResponse.self, pairing: pairing, path: "/api/colab/voices/clone?\(qs.joined(separator: "&"))", fileName: fileName, data: data, timeout: 180)
    }

    func downloadCustomVoiceAudio(voiceId: String) async throws -> URL {
        let (data, http) = try await api.rawData(pairing: pairing, path: "/api/colab/voices/\(voiceId.urlPathEncoded)/audio")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("novelagy_voice_samples", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(voiceId)_\(Int(Date().timeIntervalSince1970)).\(http.mimeType?.contains("mpeg") == true ? "mp3" : "wav")")
        try data.write(to: url, options: .atomic); return url
    }

    func deleteCustomVoice(voiceId: String) async throws -> [CustomVoiceItem] {
        struct Res: Codable { let voices: [CustomVoiceItem] }
        return try await api.request(Res.self, pairing: pairing, path: "/api/colab/voices/\(voiceId.urlPathEncoded)", method: "DELETE").voices
    }

    // MARK: - 阅读进度、书签与云端用户状态双向同步

    func loadReadingProgress(projectId: String) -> ReaderProgressRecord? {
        let ud = UserDefaults.standard
        guard let chId = ud.string(forKey: "novelagy.reader.chapter.\(projectId)"), !chId.isEmpty else { return nil }
        return ReaderProgressRecord(chapterId: chId, page: max(0, ud.integer(forKey: "novelagy.reader.page.\(projectId)")), charOffset: max(0, ud.integer(forKey: "novelagy.reader.offset.\(projectId)")), updatedAt: ud.double(forKey: "novelagy.reader.updatedAt.\(projectId)"))
    }

    func saveReadingProgress(projectId: String, chapterId: String, page: Int, charOffset: Int, immediate: Bool = false) {
        let rec = ReaderProgressRecord(chapterId: chapterId, page: max(0, page), charOffset: max(0, charOffset), updatedAt: Date().timeIntervalSince1970)
        writeLocalProgress(rec, projectId: projectId); pendingProgressPatch[projectId] = rec; progressSyncTask?.cancel()
        if immediate { flushPendingUserStateSync() }
        else { progressSyncTask = Task { [weak self] in try? await Task.sleep(nanoseconds: 1_000_000_000); if !Task.isCancelled { self?.flushPendingUserStateSync() } } }
    }

    func flushPendingUserStateSync() {
        guard !pendingProgressPatch.isEmpty else { return }
        progressSyncTask?.cancel()
        let patch = pendingProgressPatch; pendingProgressPatch.removeAll()
        Task { await pushUserStatePatch(["reader_progress": patch.compactMapValues { toJSONObject($0) }]) }
    }

    private func writeLocalProgress(_ rec: ReaderProgressRecord, projectId: String) {
        let ud = UserDefaults.standard
        ud.set(rec.chapterId, forKey: "novelagy.reader.chapter.\(projectId)")
        ud.set(rec.page, forKey: "novelagy.reader.page.\(projectId)")
        ud.set(rec.charOffset, forKey: "novelagy.reader.offset.\(projectId)")
        ud.set(rec.updatedAt, forKey: "novelagy.reader.updatedAt.\(projectId)")
    }

    func loadBookmarks(projectId: String) -> [BookmarkItem] {
        guard let data = UserDefaults.standard.data(forKey: "novelagy.bookmarks.\(projectId)"),
              let items = try? JSONDecoder().decode([BookmarkItem].self, from: data) else { return [] }
        return items.sorted { $0.createdAt > $1.createdAt }
    }

    func saveBookmarks(_ items: [BookmarkItem], projectId: String) {
        let now = Date().timeIntervalSince1970
        writeLocalBookmarks(items, projectId: projectId, updatedAt: now)
        if let dict = toJSONObject(BookmarkSyncBucket(items: items, updatedAt: now)) { Task { await pushUserStatePatch(["bookmarks": [projectId: dict]]) } }
    }

    private func writeLocalBookmarks(_ items: [BookmarkItem], projectId: String, updatedAt: Double) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: "novelagy.bookmarks.\(projectId)")
            UserDefaults.standard.set(updatedAt, forKey: "novelagy.bookmarks.updatedAt.\(projectId)")
        }
    }

    private func scheduleSyncTTSConfig(_ config: TTSConfig, updatedAt: Double) {
        ttsSyncTask?.cancel()
        ttsSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled, let self, let d = self.toJSONObject(TTSConfigSyncEnvelope(config: config, updatedAt: updatedAt)) else { return }
            await self.pushUserStatePatch(["tts_config": d])
        }
    }

    private func scheduleSyncTheme(_ state: ReaderThemeSyncState) {
        themeSyncTask?.cancel()
        themeSyncTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self, let d = self.toJSONObject(state) else { return }
            await self.pushUserStatePatch(["reader_theme": d])
        }
    }

    private func toJSONObject<T: Encodable>(_ value: T) -> Any? { (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0) } }

    private func pushUserStatePatch(_ patch: [String: Any]) async {
        guard pairing != nil, !patch.isEmpty else { return }
        _ = try? await api.rawData(pairing: pairing, path: "/api/user_state", method: "PUT", jsonBody: patch)
    }

    func pullAndMergeRemoteUserState() async {
        struct Res: Codable { let state: RemoteUserState }
        guard pairing != nil, let remote = try? await api.request(Res.self, pairing: pairing, path: "/api/user_state", decoder: JSONDecoder()).state else { return }
        var backPush: [String: Any] = [:], restoredReader = false

        if let tts = boundTTS {
            if let r = remote.ttsConfig {
                if (tts.config == .default && tts.configUpdatedAt == 0) || r.updatedAt > tts.configUpdatedAt { tts.applyRemoteConfig(r.config, updatedAt: r.updatedAt) }
                else if tts.configUpdatedAt > r.updatedAt, let d = toJSONObject(TTSConfigSyncEnvelope(config: tts.config, updatedAt: tts.configUpdatedAt)) { backPush["tts_config"] = d }
            } else if tts.config != .default || tts.configUpdatedAt > 0, let d = toJSONObject(TTSConfigSyncEnvelope(config: tts.config, updatedAt: max(tts.configUpdatedAt, Date().timeIntervalSince1970))) { backPush["tts_config"] = d }
            if tts.config.selfHostedBaseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let st = try? await fetchColabStatus(), !st.config.ttsBaseUrl.isEmpty { tts.seedSelfHostedBaseURLIfEmpty(st.config.ttsBaseUrl) }
        }
        if let theme = boundTheme {
            if let r = remote.readerTheme {
                if theme.updatedAt == 0 || r.updatedAt > theme.updatedAt { theme.applyRemoteTheme(r) }
                else if theme.updatedAt > r.updatedAt, let d = toJSONObject(theme.exportSyncState()) { backPush["reader_theme"] = d }
            } else if theme.updatedAt > 0, let d = toJSONObject(theme.exportSyncState()) { backPush["reader_theme"] = d }
        }
        if let rProg = remote.readerProgress {
            var pushProg: [String: Any] = [:]
            for (pid, rRec) in rProg {
                if let lRec = loadReadingProgress(projectId: pid), lRec.updatedAt >= rRec.updatedAt {
                    if lRec.updatedAt > rRec.updatedAt, let d = toJSONObject(lRec) { pushProg[pid] = d }
                } else { writeLocalProgress(rRec, projectId: pid); restoredReader = true }
            }
            if !pushProg.isEmpty { backPush["reader_progress"] = pushProg }
        }
        if let rBms = remote.bookmarks {
            var pushBms: [String: Any] = [:]
            for (pid, rB) in rBms {
                let lItems = loadBookmarks(projectId: pid), lTs = UserDefaults.standard.double(forKey: "novelagy.bookmarks.updatedAt.\(pid)")
                if (lItems.isEmpty && lTs == 0) || rB.updatedAt > lTs { writeLocalBookmarks(rB.items, projectId: pid, updatedAt: rB.updatedAt); restoredReader = true }
                else if lTs > rB.updatedAt, let d = toJSONObject(BookmarkSyncBucket(items: lItems, updatedAt: lTs)) { pushBms[pid] = d }
            }
            if !pushBms.isEmpty { backPush["bookmarks"] = pushBms }
        }
        if !backPush.isEmpty { await pushUserStatePatch(backPush) }
        if restoredReader { userStateSyncedSubject.send() }
    }

    // MARK: - 草稿、会话列表与 WebSocket 实时流

    private func draftKey(_ pid: String?, _ cid: String?) -> String { "novelagy.draft.\(pid ?? "__global__").\(cid ?? "__default__")" }

    func loadDraftText(projectId: String?, conversationId: String?) -> String {
        if let s = UserDefaults.standard.string(forKey: draftKey(projectId, conversationId)), !s.isEmpty { return s }
        return conversationId != nil ? (UserDefaults.standard.string(forKey: draftKey(projectId, nil)) ?? "") : ""
    }

    func saveDraftText(_ text: String, projectId: String?, conversationId: String?) {
        let key = draftKey(projectId, conversationId)
        if text.isEmpty { UserDefaults.standard.removeObject(forKey: key); if conversationId != nil { UserDefaults.standard.removeObject(forKey: draftKey(projectId, nil)) } }
        else { UserDefaults.standard.set(text, forKey: key) }
    }

    func loadDraftAttachments(projectId: String?, conversationId: String?) -> [UploadedAttachment] {
        let key = draftKey(projectId, conversationId)
        if let c = draftAttachmentsByKey[key] { return c }
        if let data = UserDefaults.standard.data(forKey: "\(key).atts"), let d = try? JSONDecoder.snakeCase.decode([UploadedAttachment].self, from: data) { draftAttachmentsByKey[key] = d; return d }
        return []
    }

    func saveDraftAttachments(_ items: [UploadedAttachment], projectId: String?, conversationId: String?) {
        let key = draftKey(projectId, conversationId)
        if items.isEmpty { draftAttachmentsByKey.removeValue(forKey: key); UserDefaults.standard.removeObject(forKey: "\(key).atts") }
        else { draftAttachmentsByKey[key] = items; if let data = try? JSONEncoder.snakeCase.encode(items) { UserDefaults.standard.set(data, forKey: "\(key).atts") } }
    }

    func refreshConversations(projectId: String) async {
        struct Res: Codable { let conversations: [ConversationSummary] }
        do {
            let list = try await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/conversations").conversations
            conversations = list
            let savedId = UserDefaults.standard.string(forKey: "novelagy.lastConv.\(projectId)")
            let target = [activeConversationId, savedId].compactMap { $0 }.first { id in list.contains { $0.id == id } } ?? list.first { $0.messageCount > 0 }?.id ?? list.first?.id
            activeConversationId = target
            if let target { await loadConversationHistory(projectId: projectId, convId: target) } else { messages = [] }
        } catch { lastError = error.localizedDescription }
    }

    func ensureLatestNonEmptyConversation(projectId: String) async {
        if let cid = activeConversationId, let cur = conversations.first(where: { $0.id == cid }), cur.messageCount > 0 || !messages.isEmpty { return }
        if let ne = conversations.first(where: { $0.messageCount > 0 }) { activeConversationId = ne.id; await loadConversationHistory(projectId: projectId, convId: ne.id); return }
        await refreshConversations(projectId: projectId)
    }

    func createConversation(projectId: String, title: String = "新对话") async -> ConversationSummary? {
        struct Raw: Codable { let id, title: String; let agyConversationId: String?; let createdAt, updatedAt: Double }
        struct Res: Codable { let conversation: Raw }
        do {
            let r = try await api.request(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/conversations", method: "POST", jsonBody: ["title": title]).conversation
            let sum = ConversationSummary(id: r.id, title: r.title, agyConversationId: r.agyConversationId, createdAt: r.createdAt, updatedAt: r.updatedAt, messageCount: 0)
            conversations.insert(sum, at: 0); activeConversationId = sum.id; messages = []; return sum
        } catch { lastError = error.localizedDescription; return nil }
    }

    private func parseTools(_ raw: Any?, done: Bool) -> [ToolCallItem] {
        (raw as? [[String: Any]] ?? []).map { t in
            ToolCallItem(id: t["id"] as? String ?? UUID().uuidString, name: t["name"] as? String ?? "tool", argsSummary: (t["args"] as? [String: Any])?.values.first.map { "\($0)" } ?? "", isCompleted: t["completed"] as? Bool ?? done, isSuccess: t["ok"] as? Bool ?? true)
        }
    }

    private func parseSubagents(_ raw: Any?, status: String) -> [SubagentTaskItem] {
        (raw as? [[String: Any]] ?? []).map { SubagentTaskItem(id: $0["id"] as? String ?? UUID().uuidString, role: $0["role"] as? String ?? "子代理", summary: $0["summary"] as? String ?? "", status: $0["status"] as? String ?? status) }
    }

    func loadConversationHistory(projectId: String, convId: String) async {
        if streamingConversationIds.contains(convId), let live = liveMessagesByConv[convId] { messages = live; return }
        do {
            let (data, _) = try await api.rawData(pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/conversations/\(convId.urlPathEncoded)")
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let rawMsgs = (root["conversation"] as? [String: Any])?["messages"] as? [[String: Any]] else { messages = []; return }
            messages = rawMsgs.map { m in
                let atts = (m["display_attachments"] as? [String]) ?? (m["attachment_paths"] as? [String] ?? []).map { URL(fileURLWithPath: $0).lastPathComponent }
                let ex = (m["excerpt_context"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { try? JSONDecoder.snakeCase.decode(ExcerptContext.self, from: $0) }
                return ChatMessageItem(id: m["id"] as? String ?? UUID().uuidString, role: m["role"] as? String ?? "assistant", text: m["text"] as? String ?? "", thought: m["thought"] as? String ?? "", toolCalls: parseTools(m["tool_calls"], done: true), subagents: parseSubagents(m["subagents"], status: "completed"), excerptContext: ex, attachmentNames: atts, isStreaming: false, timestamp: m["timestamp"] as? Double ?? Date().timeIntervalSince1970)
            }
            if let live = root["live"] as? [String: Any] {
                messages.append(ChatMessageItem(id: live["assistant_message_id"] as? String ?? UUID().uuidString, role: "assistant", text: live["text"] as? String ?? "", thought: live["thought"] as? String ?? "", toolCalls: parseTools(live["tool_calls"], done: false), subagents: parseSubagents(live["subagents"], status: "running"), excerptContext: nil, attachmentNames: [], isStreaming: true, timestamp: Date().timeIntervalSince1970))
                streamingConversationIds.insert(convId); liveMessagesByConv[convId] = messages
            }
        } catch { lastError = error.localizedDescription }
    }

    func uploadAttachment(projectId: String, fileName: String, data: Data) async throws -> UploadedAttachment {
        struct Res: Codable { let attachment: UploadedAttachment }
        return try await api.uploadMultipart(Res.self, pairing: pairing, path: "/api/projects/\(projectId.urlPathEncoded)/attachments", fileName: fileName, data: data).attachment
    }

    private func connectWebSocket(pairing: ServerPairing) {
        disconnectWebSocket()
        guard let url = URL(string: pairing.wsURLString(token: pairing.token)) else { return }
        let task = api.session.webSocketTask(with: url)
        webSocketTask = task; task.resume(); isConnected = true
        receiveTask = Task { [weak self] in await self?.listenLoop(task: task) }
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let ws = self?.webSocketTask else { break }
                try? await ws.send(.string("{\"type\":\"ping\"}"))
            }
        }
    }

    private func disconnectWebSocket() {
        [reconnectTask, receiveTask, pingTask].forEach { $0?.cancel() }
        webSocketTask?.cancel(with: .goingAway, reason: nil); webSocketTask = nil
    }

    private func sendWS(_ payload: [String: Any]) async throws {
        guard let ws = webSocketTask else { throw api.apiError("WebSocket 未连接到电脑") }
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let str = String(data: data, encoding: .utf8) else { return }
        try await ws.send(.string(str))
    }

    private func listenLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do { if case .string(let text) = try await task.receive() { handleWebSocketText(text) } }
            catch {
                isConnected = false
                if !Task.isCancelled, let pairing {
                    reconnectTask?.cancel()
                    reconnectTask = Task { [weak self] in try? await Task.sleep(nanoseconds: 2_500_000_000); if !Task.isCancelled { self?.connectWebSocket(pairing: pairing) } }
                }
                break
            }
        }
    }

    private func makeAssistantPlaceholder(id: String = UUID().uuidString) -> ChatMessageItem {
        ChatMessageItem(id: id, role: "assistant", text: "", thought: "", toolCalls: [], subagents: [], excerptContext: nil, attachmentNames: [], isStreaming: true, timestamp: Date().timeIntervalSince1970)
    }

    private func handleWebSocketText(_ raw: String) {
        guard let data = raw.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let mtype = json["type"] as? String else { return }
        switch mtype {
        case "audiobook.progress":
            if let job = try? JSONDecoder.snakeCase.decode(AudiobookJobProgress.self, from: data) {
                activeAudiobookJob = job
                if (job.status == "completed" || job.completedChapters > 0) && job.projectId == selectedProjectId { Task { _ = try? await fetchAudiobookStatus(projectId: job.projectId) } }
            }
        case "igs.updated":
            if let sid = json["session_id"] as? String { igsUpdatedSubject.send(sid); Task { await refreshIGSSessions() } }
        case "chapter.updated":
            if let pid = json["project_id"] as? String, let cid = json["chapter_id"] as? String {
                chapterUpdatedSubject.send((pid, cid))
                BackgroundKeepAliveManager.shared.notifyProgress(title: "《\(pid)》章节已更新", body: "电脑端刚刚保存了 \(cid)", throttle: false)
            }
        case "chat.event": handleChatEvent(json)
        default: break
        }
    }

    private func handleChatEvent(_ json: [String: Any]) {
        guard let convId = json["conversation_id"] as? String, !convId.isEmpty else { return }
        let event = json["event"] as? String ?? "", evData = json["data"] as? [String: Any] ?? [:], pid = json["project_id"] as? String ?? (selectedProjectId ?? "小说")
        var list = (convId == activeConversationId) ? messages : (liveMessagesByConv[convId] ?? [])
        func ensureAssistant() { if list.last?.role != "assistant" || list.last?.isStreaming != true { list.append(makeAssistantPlaceholder()) } }

        switch event {
        case "status":
            streamingConversationIds.insert(convId); ensureAssistant()
            if let aid = evData["assistant_message_id"] as? String, !aid.isEmpty, let i = list.indices.last, list[i].role == "assistant" {
                let e = list[i]
                list[i] = ChatMessageItem(id: aid, role: e.role, text: e.text, thought: e.thought, toolCalls: e.toolCalls, subagents: e.subagents, excerptContext: e.excerptContext, attachmentNames: e.attachmentNames, isStreaming: e.isStreaming, timestamp: e.timestamp)
            }
            BackgroundKeepAliveManager.shared.notifyProgress(title: "《\(pid)》正在创作中", body: "电脑端 Antigravity 已开始执行任务", throttle: true)
        case "thought_delta":
            streamingConversationIds.insert(convId); ensureAssistant(); list[list.count - 1].thought += evData["text"] as? String ?? ""
        case "text_delta":
            streamingConversationIds.insert(convId); ensureAssistant(); list[list.count - 1].text += evData["text"] as? String ?? ""
            BackgroundKeepAliveManager.shared.notifyProgress(title: "《\(pid)》正在输出正文", body: "已生成 \(list[list.count - 1].text.count) 字", throttle: true)
        case "tool_call":
            streamingConversationIds.insert(convId); ensureAssistant()
            let tName = evData["name"] as? String ?? "tool"
            list[list.count - 1].toolCalls.append(ToolCallItem(id: evData["id"] as? String ?? UUID().uuidString, name: tName, argsSummary: (evData["args"] as? [String: Any])?.values.first.map { "\($0)" } ?? "", isCompleted: false))
            BackgroundKeepAliveManager.shared.notifyProgress(title: "《\(pid)》执行工具中", body: "正在调用：\(tName.prefix(40))", throttle: true)
        case "tool_result":
            if let li = list.indices.last, list[li].role == "assistant" {
                let tId = evData["id"] as? String ?? ""
                if let idx = list[li].toolCalls.firstIndex(where: { !tId.isEmpty && $0.id == tId }) ?? list[li].toolCalls.indices.last {
                    list[li].toolCalls[idx].isCompleted = true; list[li].toolCalls[idx].isSuccess = evData["ok"] as? Bool ?? true
                }
            }
        case "subagent_update":
            streamingConversationIds.insert(convId); ensureAssistant()
            if let sid = evData["id"] as? String, !sid.isEmpty, let li = list.indices.last {
                if let role = evData["role"] as? String {
                    let sum = evData["summary"] as? String ?? "", st = evData["status"] as? String ?? "running"
                    if let idx = list[li].subagents.firstIndex(where: { $0.id == sid }) { list[li].subagents[idx] = SubagentTaskItem(id: sid, role: role, summary: sum, status: st) }
                    else { list[li].subagents.append(SubagentTaskItem(id: sid, role: role, summary: sum, status: st)) }
                    BackgroundKeepAliveManager.shared.notifyProgress(title: "《\(pid)》子代理运行中", body: "\(role)：\(sum.prefix(36))", throttle: false)
                } else if let st = evData["status"] as? String, let idx = list[li].subagents.firstIndex(where: { $0.id == sid }) { list[li].subagents[idx].status = st }
            }
        case "done":
            if let li = list.indices.last, list[li].role == "assistant" { list[li].isStreaming = false }
            streamingConversationIds.remove(convId)
            BackgroundKeepAliveManager.shared.notifyFinished(title: "《\(pid)》Antigravity 已完成", body: list.last?.text.prefix(60).description ?? "本轮生成已完成")
        case "error":
            ensureAssistant()
            let msg = evData["message"] as? String ?? "发生未知错误", li = list.count - 1
            list[li].text = list[li].text.isEmpty ? "⚠️ \(msg)" : "\(list[li].text)\n\n⚠️ \(msg)"
            list[li].isStreaming = false; streamingConversationIds.remove(convId)
            BackgroundKeepAliveManager.shared.notifyFinished(title: "《\(pid)》任务异常", body: String(msg.prefix(80)))
        default: break
        }
        liveMessagesByConv[convId] = list
        if convId == activeConversationId { messages = list }
        if !streamingConversationIds.contains(convId) { liveMessagesByConv.removeValue(forKey: convId) }
    }

    func resumeOnForeground() async {
        guard let pairing else { return }
        if webSocketTask == nil || !isConnected { connectWebSocket(pairing: pairing) }
        if let pid = selectedProjectId, let cid = activeConversationId { await loadConversationHistory(projectId: pid, convId: cid) }
    }

    func sendChatMessage(projectId: String, text: String, model: String = "flash", effort: String = "medium", excerptContext: ExcerptContext? = nil, attachments: [UploadedAttachment] = []) async {
        if activeConversationId == nil { _ = await createConversation(projectId: projectId, title: String(text.prefix(18))) }
        guard let convId = activeConversationId else { return }
        let displayNames = attachments.map { ($0.extractedPaths?.count ?? 0) > 0 ? "\($0.originalName) (\($0.extractedPaths!.count)文件)" : $0.originalName }
        let userMsgId = UUID().uuidString
        messages.append(ChatMessageItem(id: userMsgId, role: "user", text: text, thought: "", toolCalls: [], subagents: [], excerptContext: excerptContext, attachmentNames: displayNames, isStreaming: false, timestamp: Date().timeIntervalSince1970))
        if messages.last?.role != "assistant" || messages.last?.isStreaming != true { messages.append(makeAssistantPlaceholder()) }
        streamingConversationIds.insert(convId); liveMessagesByConv[convId] = messages

        if (webSocketTask == nil || !isConnected), let pairing { connectWebSocket(pairing: pairing); try? await Task.sleep(nanoseconds: 400_000_000) }
        var payload: [String: Any] = ["type": "chat.send", "project_id": projectId, "conversation_id": convId, "client_message_id": userMsgId, "text": text, "model": model, "effort": effort, "attachment_paths": attachments.flatMap { ($0.extractedPaths?.isEmpty == false) ? $0.extractedPaths! : [$0.path] }, "display_attachments": displayNames]
        if let ex = excerptContext, let exData = try? JSONEncoder.snakeCase.encode(ex), let exObj = try? JSONSerialization.jsonObject(with: exData) { payload["excerpt_context"] = exObj }
        do { try await sendWS(payload) }
        catch {
            if let li = messages.indices.last, messages[li].role == "assistant" { messages[li].text = "⚠️ 发送失败：\(error.localizedDescription)\n请确认电脑端服务已开启后点「同步刷新」。"; messages[li].isStreaming = false }
            streamingConversationIds.remove(convId); liveMessagesByConv.removeValue(forKey: convId)
        }
    }

    func cancelStreaming() async {
        guard let convId = activeConversationId else { return }
        try? await sendWS(["type": "chat.cancel", "conversation_id": convId])
        streamingConversationIds.remove(convId); liveMessagesByConv.removeValue(forKey: convId)
        if let li = messages.indices.last, messages[li].role == "assistant" { messages[li].isStreaming = false }
    }

    func recallMessage(messageId: String) async {
        if isStreaming { await cancelStreaming() }
        if let idx = messages.firstIndex(where: { $0.id == messageId }) {
            let target = messages.remove(at: idx)
            if target.role == "user", idx < messages.count, messages[idx].role == "assistant", (messages[idx].text.isEmpty || messages[idx].text.hasPrefix("⚠️")) {
                await deleteMessageOnServer(messages.remove(at: idx).id)
            }
        }
        await deleteMessageOnServer(messageId)
    }

    private func deleteMessageOnServer(_ messageId: String) async {
        guard let pid = selectedProjectId, let cid = activeConversationId else { return }
        _ = try? await api.rawData(pairing: pairing, path: "/api/projects/\(pid.urlPathEncoded)/conversations/\(cid.urlPathEncoded)/messages/\(messageId.urlPathEncoded)", method: "DELETE")
    }

    // MARK: - IGS 沉浸式 Galgame 模式 API

    func switchAppMode(to newMode: AppRunMode) async {
        guard appMode != newMode else { return }
        if appMode == .novel, let pid = selectedProjectId, !pid.hasPrefix("igs:") { UserDefaults.standard.set(pid, forKey: "novelagy.lastNovelProjectId") }
        appMode = newMode
        if newMode == .igs {
            await refreshIGSSessions()
            if let sid = selectedIGSSessionId ?? igsSessions.first?.id { selectedIGSSessionId = sid; selectedProjectId = "igs:\(sid)"; await refreshConversations(projectId: "igs:\(sid)") }
            else { selectedProjectId = nil; conversations = []; messages = [] }
        } else {
            let saved = UserDefaults.standard.string(forKey: "novelagy.lastNovelProjectId")
            selectedProjectId = saved.flatMap { p in projects.contains { $0.id == p } ? p : nil } ?? projects.first?.id
            if let pid = selectedProjectId { await refreshConversations(projectId: pid); await refreshChapters(projectId: pid) } else { conversations = []; messages = [] }
        }
    }

    func selectIGSSession(_ sid: String) async {
        selectedIGSSessionId = sid; selectedProjectId = "igs:\(sid)"
        await refreshConversations(projectId: "igs:\(sid)"); igsUpdatedSubject.send(sid)
    }

    func buildIGSHostURL(sessionId: String?) -> URL? {
        guard let pairing else { return nil }
        let baseStr = pairing.baseURLString
        var basePrefix = ""
        if let p = URL(string: baseStr)?.path, !p.isEmpty, p != "/" { basePrefix = p.hasSuffix("/") ? String(p.dropLast()) : p }
        var comps = URLComponents(string: "\(baseStr)/igs-host/index.html")
        var items = [URLQueryItem(name: "token", value: pairing.token), URLQueryItem(name: "model", value: selectedModel)]
        if !basePrefix.isEmpty { items.append(URLQueryItem(name: "base", value: basePrefix)) }
        if let sid = sessionId, !sid.isEmpty { items.append(URLQueryItem(name: "session", value: sid)) }
        comps?.queryItems = items; return comps?.url
    }

    func refreshIGSSessions() async {
        struct Res: Codable { let sessions: [IGSSessionSummary]; let igsStatus: IGSVersionStatus? }
        guard let res = try? await api.request(Res.self, pairing: pairing, path: "/api/igs/sessions") else { return }
        igsSessions = res.sessions; igsVersionStatus = res.igsStatus
        if selectedIGSSessionId == nil || !res.sessions.contains(where: { $0.id == selectedIGSSessionId }) { selectedIGSSessionId = res.sessions.first?.id }
    }

    func createIGSSession(name: String, characterName: String = "", firstMessage: String = "", description: String = "") async throws -> IGSSessionSummary {
        struct Res: Codable { let session: IGSSessionSummary }
        let created = try await api.request(Res.self, pairing: pairing, path: "/api/igs/sessions", method: "POST", jsonBody: ["name": name, "character_name": characterName, "first_message": firstMessage, "description": description]).session
        await refreshIGSSessions(); await selectIGSSession(created.id); return created
    }

    func importIGSCharacterCard(fileName: String, data fileData: Data) async throws -> IGSSessionSummary {
        struct Res: Codable { let session: IGSSessionSummary }
        let imported = try await api.uploadMultipart(Res.self, pairing: pairing, path: "/api/igs/sessions/import_card", fileName: fileName, data: fileData, timeout: 60).session
        await refreshIGSSessions(); await selectIGSSession(imported.id); return imported
    }

    func deleteIGSSession(sessionId: String) async throws {
        _ = try await api.rawData(pairing: pairing, path: "/api/igs/sessions/\(sessionId.urlPathEncoded)", method: "DELETE")
        await refreshIGSSessions()
        if selectedIGSSessionId == sessionId {
            if let next = igsSessions.first?.id { await selectIGSSession(next) } else { selectedIGSSessionId = nil; selectedProjectId = nil; conversations = []; messages = [] }
        }
    }

    func syncIGSUpstream(ref: String = "main") async throws -> String {
        isSyncingIGS = true; defer { isSyncingIGS = false }
        let (data, _) = try await api.rawData(pairing: pairing, path: "/api/igs/sync", method: "POST", jsonBody: ["ref": ref], timeout: 240)
        await refreshIGSSessions()
        return ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String) ?? "已同步作者最新版 IGS"
    }

    func appendIGSTurn(sessionId: String, userText: String, assistantText: String) async throws {
        _ = try await api.rawData(pairing: pairing, path: "/api/igs/sessions/\(sessionId.urlPathEncoded)/append_turn", method: "POST", jsonBody: ["user_text": userText, "assistant_text": assistantText])
        igsUpdatedSubject.send(sessionId)
    }
}
