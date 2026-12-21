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
        print("PASS: URL validation, open, close, stale state, changed repository identity, no write retry after a timeout.")
    }
}
