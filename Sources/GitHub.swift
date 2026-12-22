import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SavedRepo: Codable, Identifiable, Equatable, Sendable {
    let id: Int64
    let name: String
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

    var actuallyStarted: Bool {
        guard started_at != nil, conclusion != "skipped" else { return false }
        // GitHub sometimes fills started_at with created_at while a job is still
        // queued (including a cancelled allocation). A real runner or executed
        // steps distinguish those from actual execution.
        if status == "in_progress" { return true }
        guard status == "completed" else { return false }
        return (runner_id ?? 0) > 0 || (steps?.contains { $0.started_at != nil && $0.conclusion != "skipped" && ($0.status == "completed" || $0.status == "in_progress") } ?? false)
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

    var start: Date? {
        if state == .queued { return queueStart }
        return jobTiming?.start
    }

    var startLabel: String {
        if state == .queued { return "В очереди с" }
        return "Начало"
    }

    func duration(at now: Date) -> String {
        let start: Date
        let end: Date
        let isWaiting = state == .queued
        if isWaiting { start = queueStart; end = now }
        else {
            guard let timing = jobTiming else { return "—" }
            guard let actualStart = timing.start else {
                return status == "completed" ? "Не запускалась" : "Ожидает запуска"
            }
            start = actualStart
            if status == "completed" {
                guard let actualEnd = timing.end else { return "—" }
                end = actualEnd
            } else { end = now }
        }
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        let h = seconds / 3600, m = (seconds % 3600) / 60, sec = seconds % 60
        let formatted = h > 0 ? "\(h) ч \(m) мин \(sec) с" : m > 0 ? "\(m) мин \(sec) с" : "\(sec) с"
        return isWaiting ? "Ожидание \(formatted)" : formatted
    }
    func link(repo: SavedRepo) -> URL? {
        guard id > 0, let name = try? GitHub.name(repo.name) else { return nil }
        return URL(string: "https://github.com/\(name)/actions/runs/\(id)")
    }
}

private struct RunEnvelope: Decodable { let workflow_runs: [GitHubRun] }

enum RepoError: LocalizedError {
    case name, token, changed, unsupported, duplicate, rejected(Int), actions(Int), unclear, storage
    var errorDescription: String? {
        switch self {
        case .name: return "Нужно указать имя owner/repo или ссылку github.com/owner/repo."
        case .token: return "Вставьте действующий fine-grained токен GitHub."
        case .changed: return "GitHub вернул другой репозиторий. Удалите старую запись из списка и добавьте нужную заново."
        case .unsupported: return "Этот репозиторий архивирован, отключён или не поддерживает переключение public/private."
        case .duplicate: return "Этот репозиторий уже в списке."
        case .rejected(401): return "GitHub не принял токен. Проверьте срок действия или замените его."
        case .rejected(403), .rejected(404): return "Нет доступа. Проверьте список репозиториев и право Administration: Read and write."
        case .actions(403), .actions(404): return "История недоступна. Проверьте право Actions: Read-only в токене и доступ к репозиторию."
        case let .actions(code): return "GitHub Actions вернул HTTP \(code)."
        case .rejected(429): return "GitHub временно ограничил запросы. Попробуйте позже."
        case .rejected(422): return "GitHub не разрешил эту видимость. Проверьте правила репозитория или организации."
        case let .rejected(code): return "GitHub вернул HTTP \(code)."
        case .unclear: return "Не удалось подтвердить результат. Обновите список перед следующим изменением."
        case .storage: return "Не удалось обратиться к Связке ключей iPhone."
        }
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
    init(transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) {
        self.transport = transport
    }
    static let live: GitHub = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        return GitHub { try await session.data(for: $0) }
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
        let started = jobs.filter(\.actuallyStarted)
        let start = started.compactMap(\.started_at).min()
        let end = run.status == "completed" && started.allSatisfy({ $0.completed_at != nil })
            ? started.compactMap(\.completed_at).max() : nil
        if let start, let end, end < start { throw RepoError.unclear }
        return RunJobTiming(start: start, end: end)
    }

    func set(repo: SavedRepo, expected: String, target: String, token: String) async throws -> GitHubRepo {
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
