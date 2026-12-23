import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SavedRepo: Codable, Identifiable, Equatable, Sendable {
    let id: Int64
    let name: String
}

/// Local, opt-in protection independent of the remote visibility or token.
struct RepoLocks: Codable, Sendable {
    private(set) var ids: Set<Int64> = []
    static func restore(_ stored: Data?) -> Self {
        stored.flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? Self()
    }
    func isLocked(_ repoID: Int64) -> Bool { ids.contains(repoID) }
    mutating func lock(_ repoID: Int64) { if repoID > 0 { ids.insert(repoID) } }
    mutating func unlock(_ repoID: Int64, confirmed: Bool) {
        guard confirmed else { return }
        ids.remove(repoID)
    }
}

struct GitHubRepo: Decodable, Identifiable, Sendable {
    struct Permissions: Decodable, Sendable { let admin: Bool? }
    let id: Int64
    let full_name: String
    let visibility: String
    let archived: Bool
    let disabled: Bool?
    let permissions: Permissions?
    var supported: Bool { ["private", "public"].contains(visibility) }
    var editable: Bool { supported && !archived && disabled != true }
    var saved: SavedRepo { SavedRepo(id: id, name: full_name) }
}

enum ActionState: String, Sendable, Equatable {
    case success, failure, cancelled, timedOut, actionRequired, skipped, neutral
    case queued, running, unknown

    var title: String {
        switch self {
        case .success: return "Успешно"
        case .failure: return "Ошибка"
        case .cancelled: return "Отменено"
        case .timedOut: return "Время истекло"
        case .actionRequired: return "Требуется действие"
        case .skipped: return "Пропущено"
        case .neutral: return "Нейтрально"
        case .queued: return "В очереди"
        case .running: return "В процессе"
        case .unknown: return "Неизвестный статус"
        }
    }
}

struct RunJobTiming: Sendable {
    let start: Date?
    let end: Date?
}

private struct GitHubJob: Decodable, Sendable {
    struct Step: Decodable, Sendable { let status: String; let conclusion: String?; let started_at: Date? }
    let status: String
    let conclusion: String?
    let started_at: Date?
    let completed_at: Date?
    let runner_id: Int64?
    let steps: [Step]?

    var executionStart: Date? {
        guard conclusion != "skipped" else { return nil }
        // A cancelled allocation's started_at can be just its queue time.
        // An assigned runner or executed step confirms actual work.
        let firstStep = steps?.filter {
            $0.conclusion != "skipped" && ($0.status == "completed" || $0.status == "in_progress")
        }.compactMap(\.started_at).min()
        if status == "in_progress" { return started_at ?? firstStep }
        guard status == "completed" else { return nil }
        if (runner_id ?? 0) > 0 || firstStep != nil { return started_at ?? firstStep }
        return nil
    }
}

private struct JobsEnvelope: Decodable { let jobs: [GitHubJob] }

struct GitHubRun: Decodable, Identifiable, Sendable {
    let id: Int64
    let name: String?
    let display_title: String?
    let run_number: Int?
    let run_attempt: Int?
    let head_branch: String?
    let status: String
    let conclusion: String?
    let created_at: Date
    let run_started_at: Date?
    let updated_at: Date?
    var jobTiming: RunJobTiming? = nil

    private enum CodingKeys: String, CodingKey {
        case id, name, display_title, run_number, run_attempt, head_branch, status, conclusion, created_at, run_started_at, updated_at
    }

    var title: String { display_title.flatMap { $0.isEmpty ? nil : $0 } ?? name ?? "Сборка" }
    var state: ActionState {
        if status == "completed" {
            switch conclusion {
            case "success": return .success
            case "failure", "startup_failure": return .failure
            case "cancelled": return .cancelled
            case "timed_out": return .timedOut
            case "action_required": return .actionRequired
            case "skipped": return .skipped
            case "neutral", "stale": return .neutral
            default: return .unknown
            }
        }
        switch status {
        case "queued", "requested", "waiting", "pending": return .queued
        case "in_progress": return .running
        default: return .unknown
        }
    }

    var queueStart: Date { run_started_at ?? created_at }

    // A completed error can occur before any runner is allocated. The run's
    // own timestamps measure the attempt/queue in this case, not execution.
    private var failedAttemptTiming: (Date, Date)? {
        guard status == "completed", [.failure, .cancelled, .timedOut, .actionRequired].contains(state),
              jobTiming?.start == nil, let end = updated_at, end >= queueStart else { return nil }
        return (queueStart, end)
    }

    var start: Date? {
        if state == .queued { return queueStart }
        return jobTiming?.start ?? failedAttemptTiming?.0
    }

    var startLabel: String {
        if state == .queued { return "В очереди с" }
        if failedAttemptTiming != nil { return "Попытка с" }
        return "Начало"
    }

    func duration(at now: Date) -> String {
        let start: Date
        let end: Date
        let isWaiting = state == .queued
        let attempted = failedAttemptTiming
        var estimatedEnd = false
        if isWaiting { start = queueStart; end = now }
        else if let attempted { start = attempted.0; end = attempted.1 }
        else {
            guard let timing = jobTiming else { return "—" }
            guard let actualStart = timing.start else {
                return status == "completed" ? "Не запускалась" : "Ожидает запуска"
            }
            start = actualStart
            if status == "completed" {
                if let actualEnd = timing.end { end = actualEnd }
                else if [.failure, .cancelled, .timedOut, .actionRequired].contains(state),
                        let updated = updated_at, updated >= start {
                    end = updated
                    estimatedEnd = true
                } else { return "—" }
            } else { end = now }
        }
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        let h = seconds / 3600, m = (seconds % 3600) / 60, sec = seconds % 60
        let formatted = h > 0 ? "\(h) ч \(m) мин \(sec) с" : m > 0 ? "\(m) мин \(sec) с" : "\(sec) с"
        if isWaiting { return "Ожидание \(formatted)" }
        if attempted != nil {
            return jobTiming != nil ? "Ожидание \(formatted) · не запускалась" : "Попытка \(formatted) · время сборки неизвестно"
        }
        return estimatedEnd ? "≈ \(formatted) · окончание по обновлению" : formatted
    }
    func link(repo: SavedRepo) -> URL? {
        guard id > 0, let name = try? GitHub.name(repo.name) else { return nil }
        return URL(string: "https://github.com/\(name)/actions/runs/\(id)")
    }
}

private struct RunEnvelope: Decodable { let workflow_runs: [GitHubRun] }

enum DownloadSource: String, Sendable, Equatable {
    case artifact, release
}

/// Only a server-issued numeric ID is used to construct the API path.
/// Download names and metadata never supply a request destination.
struct DownloadAsset: Identifiable, Sendable, Equatable {
    let source: DownloadSource
    let assetID: Int64
    let name: String
    let bytes: Int64
    let label: String?
    let contentType: String?
    var id: String { "\(source.rawValue):\(assetID)" }
}

private struct GitHubArtifact: Decodable {
    let id: Int64
    let name: String
    let size_in_bytes: Int64
    let expired: Bool
}

private struct ArtifactEnvelope: Decodable { let artifacts: [GitHubArtifact] }

private struct GitHubReleaseAsset: Decodable {
    let id: Int64
    let name: String
    let size: Int64
    let state: String
    let content_type: String?
}

private struct GitHubRelease: Decodable {
    let id: Int64
    let tag_name: String
    let name: String?
    let draft: Bool
    let prerelease: Bool
    let created_at: Date?
    let published_at: Date?
}

private struct LatestReleaseID: Decodable {
    let id: Int64
}

struct ReleaseSummary: Identifiable, Sendable {
    let id: Int64
    let tag: String
    let title: String
    let draft: Bool
    let prerelease: Bool
    let latest: Bool
    let date: Date?
    let published: Bool

    func link(repo: SavedRepo) -> URL? {
        guard let name = try? GitHub.name(repo.name), !tag.isEmpty else { return nil }
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%")
        guard let segment = tag.addingPercentEncoding(withAllowedCharacters: allowed),
              segment != ".", segment != ".." else { return nil }
        return URL(string: "https://github.com/\(name)/releases/tag/\(segment)")
    }
}

struct ReleaseFeed: Sendable {
    let releases: [ReleaseSummary]
    let latestWarning: String?
}

extension DownloadAsset {
    var displaySize: String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
}


enum RepoError: LocalizedError {
    case name, token, changed, unsupported, duplicate, locked, rejected(Int), actions(Int), releases(Int), downloadHTTP(Int), downloadInvalid, downloadStorage, downloadFolderAccess, unclear, storage
    var errorDescription: String? {
        switch self {
        case .name: return "Нужно указать имя owner/repo или ссылку github.com/owner/repo."
        case .token: return "Вставьте действующий fine-grained токен GitHub."
        case .changed: return "GitHub вернул другой репозиторий. Удалите старую запись из списка и добавьте нужную заново."
        case .unsupported: return "Этот репозиторий архивирован, отключён или не поддерживает переключение public/private."
        case .duplicate: return "Этот репозиторий уже в списке."
        case .locked: return "Видимость заблокирована. Сначала подтвердите снятие замка."
        case .rejected(401): return "GitHub не принял токен. Проверьте срок действия или замените его."
        case .rejected(403), .rejected(404): return "Нет доступа. Проверьте список репозиториев и право Administration: Read and write."
        case .actions(403), .actions(404): return "История недоступна. Проверьте право Actions: Read-only в токене и доступ к репозиторию."
        case let .actions(code): return "GitHub Actions вернул HTTP \(code)."
        case .releases(403), .releases(404): return "Releases недоступны. Проверьте право Contents: Read-only в токене."
        case let .releases(code): return "GitHub Releases вернул HTTP \(code)."
        case .downloadHTTP(401), .downloadHTTP(403), .downloadHTTP(404): return "Файл недоступен. Проверьте права токена; для Actions — Actions: Read-only, для Releases — Contents: Read-only."
        case .downloadHTTP(410): return "Срок хранения файла закончился."
        case .downloadHTTP(415): return "GitHub отклонил формат запроса (HTTP 415). Обновите RepoSwitch и попробуйте снова."
        case let .downloadHTTP(code): return "Скачивание не удалось: HTTP \(code)."
        case .downloadInvalid: return "Скачивание не удалось: GitHub вернул неподходящий адрес или неполный файл."
        case .downloadStorage: return "Не удалось сохранить файл. Проверьте свободное место на iPhone."
        case .downloadFolderAccess: return "Нет доступа к выбранной папке загрузок. Выберите её заново в настройках. Файл в другую папку не сохранялся."
        case .rejected(429): return "GitHub временно ограничил запросы. Попробуйте позже."
        case .rejected(422): return "GitHub не разрешил эту видимость. Проверьте правила репозитория или организации."
        case let .rejected(code): return "GitHub вернул HTTP \(code)."
        case .unclear: return "Не удалось подтвердить результат. Обновите список перед следующим изменением."
        case .storage: return "Не удалось обратиться к Связке ключей iPhone."
        }
    }
}

/// A persisted document-picker bookmark, not a string path.
struct SharedDownloadFolder: Codable, Equatable, Sendable {
    let bookmark: Data
    let label: String
}

enum DownloadDestination: Equatable, Sendable {
    case appFolder
    case selected(SharedDownloadFolder)
    case invalidBookmark

    static func restore(_ stored: Data?) -> Self {
        guard let stored else { return .appFolder }
        guard let folder = try? JSONDecoder().decode(SharedDownloadFolder.self, from: stored),
              !folder.bookmark.isEmpty, !folder.label.isEmpty else { return .invalidBookmark }
        return .selected(folder)
    }

    var label: String {
        switch self {
        case .appFolder: return "Файлы → На iPhone → RepoSwitch → Downloads"
        case .selected(let folder): return folder.label
        case .invalidBookmark: return "Выбранная папка недоступна"
        }
    }

    var isShared: Bool {
        if case .appFolder = self { return false }
        return true
    }

    func validate(access: SharedFolderAccess = .live) throws {
        switch self {
        case .appFolder: return
        case .invalidBookmark: throw RepoError.downloadFolderAccess
        case .selected(let folder):
            try access.withFolder(folder.bookmark) { url in
                _ = try SharedFolderAccess.inspect(url)
            }
        }
    }

    func save(temporary: URL, name: String, appDirectory: URL,
              access: SharedFolderAccess = .live) throws -> SavedDownload {
        switch self {
        case .appFolder:
            let file = try GitHub.saveDownload(temporary, name: name, directory: appDirectory)
            return SavedDownload(url: file, label: label, inAppFolder: true)
        case .invalidBookmark:
            throw RepoError.downloadFolderAccess
        case .selected(let folder):
            return try access.withFolder(folder.bookmark) { url in
                // Coordinate the write with the provider. A changed/missing
                // directory must fail; never create a new destination or silently
                // fall back to the app folder.
                var coordinationError: NSError?
                var result: Result<SavedDownload, Error>?
                NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { directory in
                    result = Result {
                        guard GitHub.safeFilename(name) else { throw RepoError.downloadInvalid }
                        let location = try SharedFolderAccess.directoryLabel(directory)
                        // Stage with a unique name so an incomplete transfer is
                        // never presented under the expected final filename.
                        let stage = directory.appendingPathComponent(".reposwitch-\(UUID().uuidString).part")
                        defer { try? FileManager.default.removeItem(at: stage) }
                        do { try FileManager.default.moveItem(at: temporary, to: stage) }
                        catch { throw RepoError.downloadFolderAccess }
                        let file: URL
                        do {
                            file = try GitHub.saveDownload(stage, name: name, directory: directory, createDirectory: false)
                        } catch RepoError.downloadStorage {
                            throw RepoError.downloadFolderAccess
                        }
                        return SavedDownload(url: file, label: location, inAppFolder: false)
                    }
                }
                guard coordinationError == nil, let result else { throw RepoError.downloadFolderAccess }
                return try result.get()
            }
        }
    }
}

struct SavedDownload: Sendable {
    let url: URL
    let label: String
    let inAppFolder: Bool
}

/// Injectable resource access so missing, stale and denied bookmarks can be
/// tested without requiring a physical Files provider in CI.
struct SharedFolderAccess {
    var resolve: (Data) throws -> (URL, Bool)
    var begin: (URL) -> Bool
    var end: (URL) -> Void

    static var live: Self {
        Self(resolve: { data in
            var stale = false
            let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
            return (url, stale)
        }, begin: { $0.startAccessingSecurityScopedResource() },
           end: { $0.stopAccessingSecurityScopedResource() })
    }

    func withFolder<T>(_ bookmark: Data, operation: (URL) throws -> T) throws -> T {
        let url: URL
        let stale: Bool
        do {
            let resolved = try resolve(bookmark)
            url = resolved.0
            stale = resolved.1
        }
        catch { throw RepoError.downloadFolderAccess }
        guard !stale, url.isFileURL, begin(url) else { throw RepoError.downloadFolderAccess }
        defer { end(url) }
        return try operation(url)
    }

    /// Apple's iOS directory-picker pattern uses a minimal bookmark preserving
    /// the implicitly granted security scope, not the macOS-only explicit flag.
    static func select(_ url: URL) throws -> SharedDownloadFolder {
        guard url.isFileURL, url.startAccessingSecurityScopedResource() else { throw RepoError.downloadFolderAccess }
        defer { url.stopAccessingSecurityScopedResource() }
        do {
            let name = try inspect(url)
            let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            guard !data.isEmpty else { throw RepoError.downloadFolderAccess }
            return SharedDownloadFolder(bookmark: data, label: name)
        } catch { throw RepoError.downloadFolderAccess }
    }

    static func inspect(_ url: URL) throws -> String {
        var coordinationError: NSError?
        var result: Result<String, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { directory in
            result = Result { try directoryLabel(directory) }
        }
        guard coordinationError == nil, let result else { throw RepoError.downloadFolderAccess }
        return try result.get()
    }

    fileprivate static func directoryLabel(_ directory: URL) throws -> String {
        guard directory.isFileURL,
              let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .nameKey]),
              values.isDirectory == true else { throw RepoError.downloadFolderAccess }
        let name = values.name ?? directory.lastPathComponent
        let cloud = (try? directory.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
        return (cloud ? "iCloud Drive → " : "Файлы → ") + (name.isEmpty ? "Выбранная папка" : name)
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct GitHub: Sendable {
    var transport: @Sendable (URLRequest) async throws -> (Data, URLResponse)
    var downloadTransport: @Sendable (URLRequest) async throws -> (URL, URLResponse)
    init(transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.transport = transport
        self.downloadTransport = { _ in throw RepoError.downloadInvalid }
    }
    init(transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse),
         downloadTransport: @escaping @Sendable (URLRequest) async throws -> (URL, URLResponse)) {
        self.transport = transport
        self.downloadTransport = downloadTransport
    }
    static let live: GitHub = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        let fileConfig = URLSessionConfiguration.ephemeral
        fileConfig.urlCache = nil
        fileConfig.httpCookieStorage = nil
        fileConfig.urlCredentialStorage = nil
        fileConfig.timeoutIntervalForRequest = 45
        fileConfig.timeoutIntervalForResource = 900
        let files = URLSession(configuration: fileConfig, delegate: NoRedirect(), delegateQueue: nil)
        return GitHub(transport: { try await session.data(for: $0) },
                      downloadTransport: { try await files.download(for: $0) })
    }()

    static func name(_ input: String) throws -> String {
        var path = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.lowercased().hasPrefix("https://") {
            guard let url = URLComponents(string: path), url.scheme?.lowercased() == "https",
                  url.host?.lowercased() == "github.com", url.user == nil, url.password == nil,
                  url.port == nil, url.query == nil, url.fragment == nil, !url.percentEncodedPath.contains("%")
            else { throw RepoError.name }
            path = String(url.path.dropFirst())
        }
        if path.hasSuffix("/") { path.removeLast() }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        let nameSet = allowed.union(CharacterSet(charactersIn: "_."))
        guard parts.count == 2, (1...39).contains(parts[0].count), (1...100).contains(parts[1].count),
              parts[0].unicodeScalars.allSatisfy(allowed.contains),
              parts[1].unicodeScalars.allSatisfy(nameSet.contains),
              parts[1] != ".", parts[1] != ".."
        else { throw RepoError.name }
        return path
    }

    static func validateToken(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_")
        guard value.hasPrefix("github_pat_"), value.count > 30,
              value.unicodeScalars.allSatisfy(allowed.contains) else { throw RepoError.token }
        return value
    }

    func tokenExpiration(_ token: String) async throws -> Date? {
        let request = try authorizedRequest(path: "user", token: token)
        let (_, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw RepoError.unclear }
        guard (200...299).contains(http.statusCode) else { throw RepoError.rejected(http.statusCode) }
        return Self.parseExpiration(http.value(forHTTPHeaderField: "GitHub-Authentication-Token-Expiration"))
    }

    static func parseExpiration(_ header: String?) -> Date? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let date = ISO8601DateFormatter().date(from: raw) { return date }
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.calendar = Calendar(identifier: .gregorian)
        date.timeZone = TimeZone(secondsFromGMT: 0)
        date.isLenient = false
        date.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"
        return date.date(from: raw)
    }

    func read(name: String, token: String) async throws -> GitHubRepo {
        try await request(name: name, token: token, visibility: nil)
    }

    func read(repo: SavedRepo, token: String) async throws -> GitHubRepo {
        let remote = try await read(name: repo.name, token: token)
        guard remote.id == repo.id else { throw RepoError.changed }
        return remote
    }

    /// /user/repos may also expose public metadata outside a fine-grained PAT's
    /// selection. Only present editable repos with confirmed Administration access.
    /// The capability probe is a GET, not a visibility change.
    func availableRepositories(token: String) async throws -> [GitHubRepo] {
        var unique: [Int64: GitHubRepo] = [:]
        for page in 1...100 {
            try Task.checkCancellation()
            let request = try authorizedRequest(path: "user/repos?per_page=100&page=\(page)&sort=full_name&direction=asc", token: token)
            let (data, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse else { throw RepoError.unclear }
            guard (200...299).contains(http.statusCode) else { throw RepoError.rejected(http.statusCode) }
            let repos = try JSONDecoder().decode([GitHubRepo].self, from: data)
            for repo in repos where repo.editable && repo.permissions?.admin != false {
                if (try? Self.name(repo.full_name)) == repo.full_name { unique[repo.id] = repo }
            }
            if repos.count < 100 { break }
            if page == 100 { throw RepoError.unclear }
        }
        let candidates = unique.values.sorted { $0.full_name.localizedStandardCompare($1.full_name) == .orderedAscending }
        var allowed: [GitHubRepo] = []
        for offset in stride(from: 0, to: candidates.count, by: 6) {
            try Task.checkCancellation()
            let batch = candidates[offset..<min(offset + 6, candidates.count)]
            let results = try await withThrowingTaskGroup(of: GitHubRepo?.self) { group in
                for repo in batch {
                    group.addTask {
                        if try await self.hasAdministration(repo: repo, token: token) { return repo }
                        return nil
                    }
                }
                var found: [GitHubRepo] = []
                for try await repo in group { if let repo { found.append(repo) } }
                return found
            }
            allowed.append(contentsOf: results)
        }
        return allowed.sorted { $0.full_name.localizedStandardCompare($1.full_name) == .orderedAscending }
    }

    func hasAdministration(repo: GitHubRepo, token: String) async throws -> Bool {
        guard repo.editable, repo.permissions?.admin != false else { return false }
        let name = try Self.name(repo.full_name)
        let request = try authorizedRequest(path: "repos/\(name)/actions/permissions", token: token)
        let (_, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw RepoError.unclear }
        if http.statusCode == 429 || http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
            http.value(forHTTPHeaderField: "Retry-After") != nil { throw RepoError.rejected(429) }
        switch http.statusCode {
        case 200...299: return true
        case 403, 404: return false
        default: throw RepoError.rejected(http.statusCode)
        }
    }

    func recentRuns(repo: SavedRepo, token: String, previous: [GitHubRun] = []) async throws -> [GitHubRun] {
        // Identity check prevents a transferred or recreated name from showing another repo's history.
        _ = try await read(repo: repo, token: token)
        let name = try Self.name(repo.name)
        let request = try authorizedRequest(path: "repos/\(name)/actions/runs?per_page=3&page=1", token: token)
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw RepoError.unclear }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 { throw RepoError.rejected(401) }
            if http.statusCode == 429 || http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
                http.value(forHTTPHeaderField: "Retry-After") != nil { throw RepoError.rejected(429) }
            throw RepoError.actions(http.statusCode)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sorted = try decoder.decode(RunEnvelope.self, from: data).workflow_runs.sorted {
            $0.created_at == $1.created_at ? $0.id > $1.id : $0.created_at > $1.created_at
        }
        var seen = Set<Int64>()
        var result = Array(sorted.filter { seen.insert($0.id).inserted }.prefix(3))
        for index in result.indices {
            try Task.checkCancellation()
            var run = result[index]
            // Queue timestamps are provisional. Do not query or tell the user
            // that a queued job has started, even if API has a placeholder date.
            guard run.state != .queued else { continue }
            let old = previous.first { $0.id == run.id && $0.run_attempt == run.run_attempt }
            // Final timings are immutable for this attempt while its metadata is unchanged.
            if run.status == "completed", old?.status == "completed", old?.updated_at == run.updated_at,
               let timing = old?.jobTiming {
                run.jobTiming = timing
            } else {
                do {
                    run.jobTiming = try await jobTiming(repoName: name, run: run, token: token)
                } catch {
                    try Task.checkCancellation()
                    // An unavailable Jobs endpoint is not a reason to fake a start
                    // from run_started_at. Preserve only a verified active start
                    // from the same attempt, never an old completed end.
                    if run.status == "in_progress", let prior = old?.jobTiming?.start {
                        run.jobTiming = RunJobTiming(start: prior, end: nil)
                    }
                }
            }
            result[index] = run
        }
        return result
    }

    private func jobTiming(repoName: String, run: GitHubRun, token: String) async throws -> RunJobTiming {
        guard run.id > 0 else { throw RepoError.unclear }
        let root = "repos/\(repoName)/actions/runs/\(run.id)"
        let path: String
        if let attempt = run.run_attempt, attempt > 0 { path = root + "/attempts/\(attempt)/jobs" }
        else { path = root + "/jobs" }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var jobs: [GitHubJob] = []
        for page in 1...100 {
            try Task.checkCancellation()
            let request = try authorizedRequest(path: path + "?per_page=100&page=\(page)", token: token)
            let (data, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse else { throw RepoError.unclear }
            guard (200...299).contains(http.statusCode) else { throw RepoError.actions(http.statusCode) }
            let batch = try decoder.decode(JobsEnvelope.self, from: data).jobs
            jobs.append(contentsOf: batch)
            if batch.count < 100 { break }
            if page == 100 { throw RepoError.unclear }
        }
        let started = jobs.filter { $0.executionStart != nil }
        let start = started.compactMap(\.executionStart).min()
        let end = run.status == "completed" && started.allSatisfy({ $0.completed_at != nil })
            ? started.compactMap(\.completed_at).max() : nil
        if let start, let end, end < start { throw RepoError.unclear }
        return RunJobTiming(start: start, end: end)
    }

    func artifacts(repo: SavedRepo, runID: Int64, token: String) async throws -> [DownloadAsset] {
        _ = try await read(repo: repo, token: token)
        guard runID > 0 else { throw RepoError.unclear }
        let name = try Self.name(repo.name)
        var result: [DownloadAsset] = []
        var seen = Set<Int64>()
        for page in 1...100 {
            try Task.checkCancellation()
            let request = try authorizedRequest(path: "repos/\(name)/actions/runs/\(runID)/artifacts?per_page=100&page=\(page)", token: token)
            let (data, response) = try await transport(request)
            try Self.checkListing(response, source: .artifact)
            let items = try JSONDecoder().decode(ArtifactEnvelope.self, from: data).artifacts
            for item in items where !item.expired && item.id > 0 && item.size_in_bytes >= 0 {
                guard seen.insert(item.id).inserted else { continue }
                let filename = item.name.lowercased().hasSuffix(".zip") ? item.name : item.name + ".zip"
                guard Self.safeFilename(filename) else { continue }
                result.append(DownloadAsset(source: .artifact, assetID: item.id, name: filename,
                                            bytes: item.size_in_bytes, label: nil, contentType: "application/zip"))
            }
            if items.count < 100 { break }
            if page == 100 { throw RepoError.unclear }
        }
        return result
    }

    // The list endpoint gives the three most recent releases, including
    // accessible prereleases and drafts. Latest is a separate GitHub fact:
    // never assume that the first item is the marked latest full release.
    func recentReleases(repo: SavedRepo, token: String) async throws -> ReleaseFeed {
        _ = try await read(repo: repo, token: token)
        let name = try Self.name(repo.name)
        let request = try authorizedRequest(path: "repos/\(name)/releases?per_page=3&page=1", token: token)
        let (data, response) = try await transport(request)
        try Self.checkListing(response, source: .release)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let rows = try decoder.decode([GitHubRelease].self, from: data)
        var latestID: Int64?
        var warning: String?
        if !rows.isEmpty {
            do {
                let latestRequest = try authorizedRequest(path: "repos/\(name)/releases/latest", token: token)
                let (latestData, latestResponse) = try await transport(latestRequest)
                guard let http = latestResponse as? HTTPURLResponse else { throw RepoError.unclear }
                if http.statusCode == 404 {
                    // GitHub returns 404 if there is no latest full release.
                    latestID = nil
                } else {
                    try Self.checkListing(latestResponse, source: .release)
                    latestID = try decoder.decode(LatestReleaseID.self, from: latestData).id
                }
            } catch {
                try Task.checkCancellation()
                if let error = error as? RepoError {
                    switch error {
                    case .rejected(401), .releases(403): throw error
                    default: break
                    }
                }
                if let problem = error as? RepoError {
                    warning = "Latest: " + (problem.errorDescription ?? "Не удалось проверить отметку.")
                } else { warning = "Не удалось проверить отметку Latest." }
            }
        }
        var seen = Set<Int64>()
        let releases = rows.filter { $0.id > 0 && seen.insert($0.id).inserted }.prefix(3).map {
            ReleaseSummary(id: $0.id, tag: $0.tag_name,
                           title: $0.name.flatMap { $0.isEmpty ? nil : $0 } ?? $0.tag_name,
                           draft: $0.draft, prerelease: $0.prerelease,
                           latest: latestID == $0.id && !$0.draft && !$0.prerelease,
                           date: $0.published_at ?? $0.created_at, published: $0.published_at != nil)
        }
        return ReleaseFeed(releases: Array(releases), latestWarning: warning)
    }

    /// The release asset endpoint returns the real uploaded files separately
    /// and supports pagination. Avoid auto-generated zipball/tarball URLs.
    func releaseAssets(repo: SavedRepo, releaseID: Int64, token: String) async throws -> [DownloadAsset] {
        _ = try await read(repo: repo, token: token)
        guard releaseID > 0 else { throw RepoError.unclear }
        let name = try Self.name(repo.name)
        var result: [DownloadAsset] = []
        var seen = Set<Int64>()
        for page in 1...100 {
            try Task.checkCancellation()
            let request = try authorizedRequest(path: "repos/\(name)/releases/\(releaseID)/assets?per_page=100&page=\(page)", token: token)
            let (data, response) = try await transport(request)
            try Self.checkListing(response, source: .release)
            let items = try JSONDecoder().decode([GitHubReleaseAsset].self, from: data)
            for item in items where item.state == "uploaded" && item.id > 0 && item.size >= 0 {
                guard seen.insert(item.id).inserted, Self.safeFilename(item.name) else { continue }
                result.append(DownloadAsset(source: .release, assetID: item.id, name: item.name, bytes: item.size,
                                            label: nil, contentType: item.content_type))
            }
            if items.count < 100 { break }
            if page == 100 { throw RepoError.unclear }
        }
        return result
    }

    private static func checkListing(_ response: URLResponse, source: DownloadSource) throws {
        guard let http = response as? HTTPURLResponse else { throw RepoError.unclear }
        guard !(200...299).contains(http.statusCode) else { return }
        if http.statusCode == 401 { throw RepoError.rejected(401) }
        if http.statusCode == 429 || http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
            http.value(forHTTPHeaderField: "Retry-After") != nil { throw RepoError.rejected(429) }
        throw source == .artifact ? RepoError.actions(http.statusCode) : RepoError.releases(http.statusCode)
    }

    static func safeFilename(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 220 &&
        !name.hasPrefix(".") && name.rangeOfCharacter(from: .controlCharacters) == nil &&
        !name.contains("/") && !name.contains("\\")
    }

    /// The API sends a signed, expiring storage URL. Never follow it using the
    /// token-bearing request, and accept only HTTPS GitHub/CDN storage hosts.
    static func redirectedDownloadRequest(_ raw: String) throws -> URLRequest {
        guard let components = URLComponents(string: raw), components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), components.user == nil, components.password == nil,
              components.port == nil || components.port == 443,
              host.hasSuffix(".githubusercontent.com") || host.hasSuffix(".blob.core.windows.net"),
              let url = components.url else { throw RepoError.downloadInvalid }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("RepoSwitch-iOS", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Download to a temporary file using URLSessionDownloadTask. Repos commits
    /// it to Documents only if the same token/repository is still selected.
    func download(repo: SavedRepo, asset: DownloadAsset, token: String) async throws -> URL {
        _ = try await read(repo: repo, token: token)
        guard asset.assetID > 0, asset.bytes >= 0, Self.safeFilename(asset.name) else { throw RepoError.downloadInvalid }
        let name = try Self.name(repo.name)
        let path = asset.source == .artifact
            ? "repos/\(name)/actions/artifacts/\(asset.assetID)/zip"
            : "repos/\(name)/releases/assets/\(asset.assetID)"
        var request = try authorizedRequest(path: path, token: token)
        // Actions' /zip endpoint negotiates the JSON media type and sends a
        // 302 signed archive URL. Release asset /assets/{id} negotiates the
        // binary stream. Using octet-stream for Actions can return HTTP 415.
        request.setValue(asset.source == .artifact ? "application/vnd.github+json" : "application/octet-stream",
                         forHTTPHeaderField: "Accept")
        for _ in 0..<4 {
            try Task.checkCancellation()
            let (file, response) = try await downloadTransport(request)
            var keep = false
            defer { if !keep { try? FileManager.default.removeItem(at: file) } }
            guard let http = response as? HTTPURLResponse else { throw RepoError.downloadInvalid }
            if [301, 302, 303, 307, 308].contains(http.statusCode) {
                guard let location = http.value(forHTTPHeaderField: "Location") else { throw RepoError.downloadInvalid }
                request = try Self.redirectedDownloadRequest(location)
                continue
            }
            guard http.statusCode == 200 else { throw RepoError.downloadHTTP(http.statusCode) }
            try Task.checkCancellation()
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard let size = (attributes[.size] as? NSNumber)?.int64Value else { throw RepoError.downloadInvalid }
            if asset.source == .artifact {
                // A ZIP archive is the API's native format; JSON/HTML error
                // responses must never be saved as a misleading .zip.
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                let header = try handle.read(upToCount: 4) ?? Data()
                guard size >= 22, [Data([80,75,3,4]), Data([80,75,5,6]), Data([80,75,7,8])].contains(header)
                else { throw RepoError.downloadInvalid }
                if http.expectedContentLength >= 0 && http.expectedContentLength != size {
                    throw RepoError.downloadInvalid
                }
                // Validate the ZIP end marker too, even for streamed/chunked files.
                try handle.seek(toOffset: UInt64(max(0, size - 65_557)))
                let tail = try handle.readToEnd() ?? Data()
                guard tail.range(of: Data([80,75,5,6])) != nil else { throw RepoError.downloadInvalid }
            } else {
                // Binary assets return 200 or redirect, and have an exact size.
                guard size == asset.bytes else { throw RepoError.downloadInvalid }
                let mime = http.mimeType?.lowercased()
                let declared = asset.contentType?.lowercased()
                if mime == "application/json" || mime == "text/html" {
                    guard mime == declared else { throw RepoError.downloadInvalid }
                }
            }
            keep = true
            return file
        }
        throw RepoError.downloadInvalid
    }

    /// No implicit overwrite: preserve earlier downloads of the same name.
    static func saveDownload(_ temporary: URL, name: String, directory: URL, createDirectory: Bool = true) throws -> URL {
        guard safeFilename(name) else { throw RepoError.downloadInvalid }
        let fm = FileManager.default
        do {
            if createDirectory { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
            else {
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue
                else { throw RepoError.downloadStorage }
            }
            let nsName = name as NSString
            let stem = nsName.deletingPathExtension, ext = nsName.pathExtension
            for number in 1...10000 {
                let filename = number == 1 ? name : "\(stem) (\(number))" + (ext.isEmpty ? "" : ".\(ext)")
                let destination = directory.appendingPathComponent(filename, isDirectory: false)
                if fm.fileExists(atPath: destination.path) { continue }
                try fm.moveItem(at: temporary, to: destination)
                return destination
            }
        } catch { throw RepoError.downloadStorage }
        throw RepoError.downloadStorage
    }

    func set(repo: SavedRepo, expected: String, target: String, token: String, locked: Bool = false) async throws -> GitHubRepo {
        guard !locked else { throw RepoError.locked }
        guard ["public", "private"].contains(target), ["public", "private"].contains(expected),
              expected != target else { throw RepoError.unsupported }
        let before = try await read(repo: repo, token: token)
        // If another device changed it, never issue the opposite of the label the user tapped.
        guard before.visibility == expected else { return before }
        guard before.editable else { throw RepoError.unsupported }
        do {
            let after = try await request(name: repo.name, token: token, visibility: target)
            guard after.id == before.id, after.visibility == target else { throw RepoError.unclear }
            return after
        } catch RepoError.rejected(let code) where (400...499).contains(code) {
            throw RepoError.rejected(code)
        } catch {
            // A timeout may happen after GitHub applied the write. Read once; never retry the PATCH.
            if let actual = try? await read(repo: repo, token: token), actual.visibility == target { return actual }
            throw RepoError.unclear
        }
    }

    private func request(name: String, token: String, visibility: String?) async throws -> GitHubRepo {
        let name = try Self.name(name)
        var req = try authorizedRequest(path: "repos/" + name, token: token)
        if let visibility {
            req.httpMethod = "PATCH"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(["visibility": visibility])
        }
        let (data, response) = try await transport(req)
        guard let http = response as? HTTPURLResponse else { throw RepoError.unclear }
        guard (200...299).contains(http.statusCode) else { throw RepoError.rejected(http.statusCode) }
        let remote = try JSONDecoder().decode(GitHubRepo.self, from: data)
        guard remote.full_name.caseInsensitiveCompare(name) == .orderedSame else { throw RepoError.changed }
        return remote
    }

    private func authorizedRequest(path: String, token: String) throws -> URLRequest {
        let token = try Self.validateToken(token)
        guard let url = URL(string: "https://api.github.com/" + path) else { throw RepoError.name }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("RepoSwitch-iOS", forHTTPHeaderField: "User-Agent")
        return req
    }
}
