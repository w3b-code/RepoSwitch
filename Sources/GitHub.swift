import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct SavedRepo: Codable, Identifiable, Equatable {
    let id: Int64
    let name: String
}

struct GitHubRepo: Decodable {
    let id: Int64
    let full_name: String
    let visibility: String
    let archived: Bool
    let disabled: Bool?
    var supported: Bool { ["private", "public"].contains(visibility) }
    var editable: Bool { supported && !archived && disabled != true }
    var saved: SavedRepo { SavedRepo(id: id, name: full_name) }
}

enum RepoError: LocalizedError {
    case name, token, changed, unsupported, duplicate, rejected(Int), unclear, storage
    var errorDescription: String? {
        switch self {
        case .name: return "Нужно указать имя owner/repo или ссылку github.com/owner/repo."
        case .token: return "Вставьте действующий fine-grained токен GitHub."
        case .changed: return "GitHub вернул другой репозиторий. Удалите старую запись из списка и добавьте нужную заново."
        case .unsupported: return "Этот репозиторий архивирован, отключён или не поддерживает переключение public/private."
        case .duplicate: return "Этот репозиторий уже в списке."
        case .rejected(401): return "GitHub не принял токен. Проверьте срок действия или замените его."
        case .rejected(403), .rejected(404): return "Нет доступа. Проверьте список репозиториев и право Administration: Read and write."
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

struct GitHub {
    var transport: (URLRequest) async throws -> (Data, URLResponse)
    init(transport: @escaping (URLRequest) async throws -> (Data, URLResponse)) {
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
