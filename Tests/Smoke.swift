import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum TestFailure: Error { case expectedFailure, simulatedTimeout }
private struct MockRepo: Encodable {
    let id: Int
    let full_name: String
    let visibility: String
    let archived: Bool
}

actor Tape {
    var status = "private"
    var requests: [(String, String?)] = []
    var changeID = false
    var lostResponse = false
    func configure(changed: Bool = false, lost: Bool = false) { changeID = changed; lostResponse = lost }
    func recorded() -> [(String, String?)] { requests }
    func respond(_ req: URLRequest) throws -> (Data, URLResponse) {
        precondition(req.url?.absoluteString == "https://api.github.com/repos/example/demo")
        let method = req.httpMethod ?? "GET"
        let body = try req.httpBody.map { try JSONDecoder().decode([String: String].self, from: $0)["visibility"] } ?? nil
        requests.append((method, body))
        if method == "PATCH", let body {
            status = body
            if lostResponse { throw TestFailure.simulatedTimeout }
        }
        let reply = MockRepo(id: changeID ? 8 : 7, full_name: "example/demo", visibility: status, archived: false)
        let bytes = try JSONEncoder().encode(reply)
        return (bytes, HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private actor ReadOnlyTape {
    var urls: [String] = []
    func recorded() -> [String] { urls }

    private func repo(_ id: Int, _ name: String, _ visibility: String = "private",
                      archived: Bool = false, admin: Bool = true) -> [String: Any] {
        ["id": id, "full_name": name, "visibility": visibility, "archived": archived,
         "permissions": ["admin": admin]]
    }
    func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        guard let url = request.url else { throw TestFailure.expectedFailure }
        precondition(url.host == "api.github.com" && request.httpMethod == "GET" && request.httpBody == nil)
        precondition(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer github_pat_mock_only_") == true)
        urls.append(url.absoluteString)
        let json: Any
        var status = 200
        switch url.path {
        case "/user/repos":
            if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value == "1" {
                // Simulate multiple pages and exclude archived, non-admin and inaccessible public metadata.
                json = [
                    repo(7,"example/demo"), repo(8,"example/public","public"),
                    repo(9,"example/unselected","public"), repo(10,"example/archived", archived: true),
                    repo(11,"other/no-admin", admin: false)
                ] + (0..<95).map { repo(100+$0,"example/archived-\($0)", archived: true) }
            } else {
                json = [repo(12,"example/z-last"), repo(7,"example/demo")]
            }
        case "/repos/example/demo/actions/permissions", "/repos/example/public/actions/permissions", "/repos/example/z-last/actions/permissions":
            json = ["enabled": false] // even a repo with disabled Actions can have admin access
        case "/repos/example/unselected/actions/permissions":
            status = 403; json = ["message": "Resource not accessible by personal access token"]
        case "/repos/example/demo": json = repo(7,"example/demo")
        case "/repos/example/demo/actions/runs":
            json = ["workflow_runs": [
                ["id": 103, "name":"Build", "display_title":"Running", "run_number": 3,
                 "run_attempt": 2, "head_branch":"beta", "status":"in_progress",
                 "created_at":"2026-12-22T20:01:00Z", "run_started_at":"2026-12-22T20:01:10Z", "updated_at":"2026-12-22T20:01:30Z"],
                ["id": 101, "name":"Build", "display_title":"Succeeded", "status":"completed",
                 "conclusion":"success", "created_at":"2026-12-22T19:00:00Z",
                 "run_started_at":"2026-12-22T19:00:00Z", "updated_at":"2026-12-22T19:11:08Z"],
                ["id": 104, "name":"Build", "status":"queued", "created_at":"2026-12-22T20:02:00Z"],
                ["id": 100, "name":"Old", "status":"completed", "conclusion":"failure", "created_at":"2026-12-21T20:00:00Z"]
            ]]
        case "/repos/example/demo/actions/runs/103/attempts/2/jobs":
            // Run was created/queued much earlier. Latest attempt has actual job start.
            json = ["jobs": [
                ["status":"in_progress","started_at":"2026-12-22T20:02:30Z","runner_id":99],
                ["status":"queued","started_at":"2026-12-22T20:01:00Z","runner_id":0],
                ["status":"completed","conclusion":"skipped","started_at":"2026-12-22T20:01:05Z","runner_id":0]
            ]]
        case "/repos/example/demo/actions/runs/101/jobs":
            // Ten minutes in queue must not count in a completed build.
            json = ["jobs": [
                ["status":"completed","conclusion":"success","started_at":"2026-12-22T19:10:00Z",
                 "completed_at":"2026-12-22T19:11:05Z","runner_id":81],
                ["status":"completed","conclusion":"cancelled","started_at":"2026-12-22T19:00:00Z",
                 "completed_at":"2026-12-22T19:15:00Z","runner_id":0,"steps":[]]
            ]]
        default: throw TestFailure.expectedFailure
        }
        let bytes = try JSONSerialization.data(withJSONObject: json)
        return (bytes, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@main
struct Tests {
    static func main() async throws {
        let token = "github_pat_mock_only_" + String(repeating: "A", count: 40)
        let repo = SavedRepo(id: 7, name: "example/demo")
        let iso = ISO8601DateFormatter().date(from: "2027-01-02T03:04:05Z")
        precondition(iso != nil && GitHub.parseExpiration("2027-01-02 03:04:05 UTC") == iso)
        precondition(GitHub.parseExpiration("2027-01-02T03:04:05Z") == iso)
        precondition(GitHub.parseExpiration(nil) == nil && GitHub.parseExpiration("never") == nil)
        let expiryAPI = GitHub { req in
            precondition(req.url?.absoluteString == "https://api.github.com/user")
            precondition(req.httpMethod == "GET")
            return (Data(), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil,
                    headerFields: ["GitHub-Authentication-Token-Expiration": "2027-01-02 03:04:05 UTC"])!)
        }
        let returnedExpiry = try await expiryAPI.tokenExpiration(token)
        precondition(returnedExpiry == iso)
        let parsed = try GitHub.name("https://github.com/example/demo/")
        precondition(parsed == repo.name)
        for bad in ["https://evil.example/example/demo", "example/../demo", "example/demo?token=x", "https://github.com/example/%64emo"] {
            do { _ = try GitHub.name(bad); throw TestFailure.expectedFailure } catch RepoError.name { }
        }
        let tape = Tape()
        let api = GitHub { try await tape.respond($0) }
        let opened = try await api.set(repo: repo, expected: "private", target: "public", token: token)
        precondition(opened.visibility == "public")
        let closed = try await api.set(repo: repo, expected: "public", target: "private", token: token)
        precondition(closed.visibility == "private")
        let drifted = try await api.set(repo: repo, expected: "public", target: "private", token: token)
        precondition(drifted.visibility == "private")
        let afterDrift = await tape.recorded()
        precondition(afterDrift.map { $0.0 } == ["GET", "PATCH", "GET", "PATCH", "GET"])
        await tape.configure(changed: true)
        do {
            _ = try await api.set(repo: repo, expected: "private", target: "public", token: token)
            throw TestFailure.expectedFailure
        } catch RepoError.changed { }
        let afterChange = await tape.recorded()
        precondition(afterChange.last?.0 == "GET" && afterChange.count == 6)
        await tape.configure(lost: true)
        let confirmed = try await api.set(repo: repo, expected: "private", target: "public", token: token)
        precondition(confirmed.visibility == "public")
        let afterTimeout = await tape.recorded()
        precondition(afterTimeout.suffix(3).map { $0.0 } == ["GET", "PATCH", "GET"])
        let reader = ReadOnlyTape()
        let readAPI = GitHub { try await reader.respond($0) }
        let available = try await readAPI.availableRepositories(token: token)
        precondition(available.map(\.id) == [7, 8, 12])
        let runs = try await readAPI.recentRuns(repo: repo, token: token)
        precondition(runs.map(\.id) == [104, 103, 101])
        precondition(runs.map(\.state) == [.queued, .running, .success])
        let now = ISO8601DateFormatter().date(from: "2026-12-22T20:03:00Z")!
        precondition(runs[0].duration(at: now) == "Ожидание 1 мин 0 с")
        precondition(runs[1].duration(at: now) == "30 с")
        precondition(runs[2].duration(at: now) == "1 мин 5 с")
        precondition(runs[1].start == ISO8601DateFormatter().date(from: "2026-12-22T20:02:30Z"))
        precondition(runs[2].start == ISO8601DateFormatter().date(from: "2026-12-22T19:10:00Z"))
        let beforeRefresh = await reader.recorded().count
        let again = try await readAPI.recentRuns(repo: repo, token: token, previous: runs)
        let refreshCalls = Array((await reader.recorded()).dropFirst(beforeRefresh))
        precondition(again[2].duration(at: now.addingTimeInterval(600)) == "1 мин 5 с")
        precondition(refreshCalls.contains { $0.contains("/103/attempts/2/jobs") })
        precondition(!refreshCalls.contains { $0.contains("/101/jobs") })
        precondition(runs[2].link(repo: repo)?.absoluteString == "https://github.com/example/demo/actions/runs/101")
        let requests = await reader.recorded()
        precondition(requests.filter { $0.contains("/actions/permissions") }.count == 4)
        precondition(requests.contains { $0.contains("page=2") })
        precondition(requests.contains { $0.contains("actions/runs?per_page=3") })

        let denied = GitHub { req in
            if req.url!.path.hasSuffix("/actions/runs") {
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
            }
            return try await reader.respond(req)
        }
        do { _ = try await denied.recentRuns(repo: repo, token: token); throw TestFailure.expectedFailure }
        catch RepoError.actions(403) { }
        let beforeWrongIdentity = await reader.recorded().count
        do {
            _ = try await readAPI.recentRuns(repo: SavedRepo(id: 99, name: "example/demo"), token: token)
            throw TestFailure.expectedFailure
        } catch RepoError.changed { }
        let afterWrongIdentity = await reader.recorded().count
        precondition(afterWrongIdentity == beforeWrongIdentity + 1)
        let withoutJobs = GitHub { req in
            if req.url!.path.hasSuffix("/jobs") {
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
            }
            return try await reader.respond(req)
        }
        let cannotTime = try await withoutJobs.recentRuns(repo: repo, token: token)
        precondition(cannotTime[1].start == nil && cannotTime[1].duration(at: now) == "—")
        precondition(cannotTime[2].start == nil && cannotTime[2].duration(at: now) == "—")
        let neverStarted = GitHub { req in
            if req.url!.path.hasSuffix("/jobs") {
                let body = #"{"jobs":[{"status":"completed","conclusion":"cancelled","started_at":"2026-12-22T19:00:00Z","completed_at":"2026-12-22T19:15:03Z","runner_id":0,"steps":[]}]}"#
                return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return try await reader.respond(req)
        }
        let cancelledAllocation = try await neverStarted.recentRuns(repo: repo, token: token)
        precondition(cancelledAllocation[2].start == nil && cancelledAllocation[2].duration(at: now) == "Не запускалась")
        print("PASS: actual job timestamps exclude queue time, active and completed durations, skipped/cancelled placeholders, latest attempt, caching, absent timing.")
        print("PASS: exact token-filtered repository discovery, pagination, GET-only Actions history, ordering, live duration, status, missing permissions and identity checks.")
        print("PASS: URL validation, open, close, stale state, changed repository identity, no write retry after a timeout.")
    }
}
