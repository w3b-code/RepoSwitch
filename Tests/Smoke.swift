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

private actor DownloadTape {
    private let directory: URL
    private var requested: [URLRequest] = []
    private var mode = "normal"
    init(directory: URL) { self.directory = directory }
    func configure(_ next: String) { mode = next }
    func requests() -> [URLRequest] { requested }

    func listing(_ request: URLRequest) throws -> (Data, URLResponse) {
        precondition(request.url?.host == "api.github.com" && request.httpMethod == "GET")
        precondition(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer github_pat_mock_only_") == true)
        let path = request.url!.path
        let body: String
        var status = 200
        switch path {
        case "/repos/example/demo":
            body = #"{"id":7,"full_name":"example/demo","visibility":"private","archived":false}"#
        case "/repos/example/demo/actions/runs/99/artifacts":
            if mode == "forbidden" { status = 403; body = "{}" }
            else {
                body = #"{"artifacts":[{"id":12,"name":"Build","size_in_bytes":22,"expired":false},{"id":13,"name":"Gone","size_in_bytes":22,"expired":true},{"id":14,"name":"../wrong","size_in_bytes":22,"expired":false},{"id":15,"name":"Second.zip","size_in_bytes":22,"expired":false}]}"#
            }
        case "/repos/example/demo/releases":
            precondition(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "per_page" })?.value == "3")
            if mode == "releaseForbidden" { status = 403; body = "{}" }
            else if mode == "inline" {
                body = #"[{"id":57,"tag_name":null,"name":"   ","draft":true,"prerelease":false,"assets":[]},{"id":55,"tag_name":"v1.2","draft":false,"prerelease":false,"assets":[{"id":12,"name":"app.ipa","size":5,"state":"uploaded"},{"id":12,"name":"duplicate","size":5,"state":"uploaded"},{"id":13,"name":"temp","size":0,"state":"starter"},{"id":14,"name":"../file","size":0,"state":"uploaded"}]}]"#
            } else {
                body = #"[{"id":56,"tag_name":"v2.0-beta","name":"Beta","draft":false,"prerelease":true,"created_at":"2026-12-22T21:00:00Z","published_at":"2026-12-22T21:15:00Z"},{"id":55,"tag_name":"v1.2","name":"Stable","draft":false,"prerelease":false,"created_at":"2026-12-21T20:01:00Z","published_at":"2026-12-21T20:10:00Z"},{"id":54,"tag_name":"draft/next","draft":true,"prerelease":false,"created_at":"2026-12-20T19:00:00Z","published_at":null},{"id":53,"tag_name":"old","draft":false,"prerelease":false}]"#
            }
        case "/repos/example/demo/releases/latest":
            if mode == "noLatest" { status = 404; body = "{}" }
            else if mode == "latestForbidden" { status = 403; body = "{}" }
            else if mode == "latestError" { status = 503; body = "{}" }
            else { body = #"{"id":55}"# }
        case "/repos/example/demo/releases/55/assets":
            let page = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "page" })?.value
            if page == "1" {
                var files: [[String: Any]] = [
                    ["id":21,"name":"RepoSwitch.ipa","size":5,"state":"uploaded","content_type":"application/octet-stream"],
                    ["id":22,"name":"not-ready.ipa","size":5,"state":"starter"],
                    ["id":23,"name":"../wrong.ipa","size":5,"state":"uploaded"]
                ]
                files += (1...97).map { index -> [String: Any] in ["id":1000+index,"name":"pending-\(index)","size":1,"state":"starter"] }
                body = String(data: try JSONSerialization.data(withJSONObject: files), encoding: .utf8)!
            } else {
                body = #"[{"id":25,"name":"Notes.txt","size":5,"state":"uploaded","content_type":"text/plain"},{"id":21,"name":"RepoSwitch.ipa","size":5,"state":"uploaded","content_type":"application/octet-stream"}]"#
            }
        case "/repos/example/demo/releases/56/assets":
            body = "[]"
        default: throw TestFailure.expectedFailure
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func download(_ request: URLRequest) throws -> (URL, URLResponse) {
        requested.append(request)
        let url = request.url!
        let host = url.host!
        var headers: [String: String] = [:]
        var status = 200
        var body = Data()
        if host == "api.github.com" {
            precondition(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer github_pat_mock_only_") == true)
            // The archive endpoint returns 415 for the old binary Accept
            // selection. The release asset endpoint requires octet-stream.
            let expected = url.path.hasSuffix("/zip") ? "application/vnd.github+json" : "application/octet-stream"
            let accept = request.value(forHTTPHeaderField: "Accept")
            let fallback = mode == "fallback" && url.path.hasSuffix("/zip") && accept == nil
            if !fallback && (accept != expected || mode == "fallback" || mode == "always415") {
                status = 415; body = Data("{\"message\":\"Unsupported Media Type\"}".utf8)
            } else if mode == "rateLimit" { status = 403; headers["X-RateLimit-Remaining"] = "0" }
            else if mode == "gone" { status = 410 }
            else if mode == "badRedirect" { status = 302; headers["Location"] = "https://evil.example/steal" }
            else if url.path.hasSuffix("/zip") {
                status = 302; headers["Location"] = "https://build.blob.core.windows.net/test.zip?sig=MOCK"
            } else if mode == "releaseRedirect" {
                status = 302; headers["Location"] = "https://release-assets.githubusercontent.com/test.ipa?signature=MOCK"
            } else if mode == "truncated" {
                body = Data("bad".utf8); headers["Content-Type"] = "application/octet-stream"
            } else {
                body = Data("asset".utf8); headers["Content-Type"] = "application/octet-stream"
            }
        } else {
            // The signed storage hop must not receive the PAT or API headers.
            precondition(request.value(forHTTPHeaderField: "Authorization") == nil)
            precondition(request.value(forHTTPHeaderField: "X-GitHub-Api-Version") == nil)
            precondition(request.value(forHTTPHeaderField: "Cookie") == nil)
            if host == "release-assets.githubusercontent.com" {
                body = Data("asset".utf8); headers["Content-Type"] = "application/octet-stream"
            } else if host == "build.blob.core.windows.net" {
                body = mode == "wrongPayload" ? Data("{\"error\":\"test\"}".utf8) : Data([80,75,5,6] + Array(repeating: UInt8(0), count: 18))
                if mode == "cutZip" { body[20] = 2 }
                if mode == "zipComment" { body[20] = 2; body.append(contentsOf: [65, 66]) }
                headers["Content-Type"] = mode == "wrongPayload" ? "application/json" : "application/zip"
            } else { throw TestFailure.expectedFailure }
        }
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        try body.write(to: temporary)
        return (temporary, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DownloadProgress] = []

    func append(_ received: Int64, _ total: Int64) {
        lock.lock()
        defer { lock.unlock() }
        values.append(DownloadProgress(received: received, expected: total, fallback: 0))
    }

    func snapshot() -> [DownloadProgress] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

@main
struct Tests {
    #if canImport(Darwin)
    private static func checkLiveProgress() async throws {
        guard let raw = ProcessInfo.processInfo.environment["REPOSWITCH_TEST_PORT"],
              let port = UInt16(raw) else { return }
        let base = URL(string: "http://127.0.0.1:\(port)")!
        let log = ProgressLog()
        for path in ["redirect", "payload"] {
            let request = URLRequest(url: base.appendingPathComponent(path))
            let (file, response) = try await GitHub.live.downloadTransport(request) { log.append($0, $1) }
            defer { try? FileManager.default.removeItem(at: file) }
            let status = (response as? HTTPURLResponse)?.statusCode
            if path == "redirect" {
                precondition(status == 302 && log.snapshot().isEmpty)
            } else {
                let updates = log.snapshot()
                precondition(status == 200 && updates.count > 1)
                precondition(updates.allSatisfy { $0.total == 1_048_576 })
                precondition(updates.contains { $0.received > 0 && $0.received < 1_048_576 })
                precondition(updates.last?.received == 1_048_576)
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
                precondition(size == 1_048_576)
                print("PASS: URLSession delivered \(updates.count) progress updates for 1 MiB, skipped redirect, retained temporary file.")
            }
        }
    }

    private static func checkFilesDismissalMonitor() {
        var monitor = FilesDismissalMonitor()
        // The picker is not considered dismissed before it is presented.
        for _ in 0..<79 {
            precondition(monitor.observe(attached: false, presentationCompleted: false,
                adaptiveDismissed: false, transitioning: false, foreground: true) == .wait)
        }
        precondition(monitor.observe(attached: false, presentationCompleted: false,
            adaptiveDismissed: false, transitioning: false, foreground: true) == .presentationFailed)
        // A visible picker, interrupted animation, and backgrounding cannot
        // advance the dismissal grace period.
        monitor = FilesDismissalMonitor()
        for _ in 0..<100 {
            precondition(monitor.observe(attached: true, presentationCompleted: true,
                adaptiveDismissed: false, transitioning: false, foreground: true) == .wait)
        }
        for _ in 0..<47 {
            precondition(monitor.observe(attached: false, presentationCompleted: true,
                adaptiveDismissed: false, transitioning: false, foreground: true) == .wait)
        }
        for _ in 0..<60 {
            precondition(monitor.observe(attached: false, presentationCompleted: true,
                adaptiveDismissed: false, transitioning: true, foreground: true) == .wait)
            precondition(monitor.observe(attached: false, presentationCompleted: true,
                adaptiveDismissed: false, transitioning: false, foreground: false) == .wait)
        }
        for _ in 0..<47 {
            precondition(monitor.observe(attached: false, presentationCompleted: true,
                adaptiveDismissed: false, transitioning: false, foreground: true) == .wait)
        }
        precondition(monitor.observe(attached: false, presentationCompleted: true,
            adaptiveDismissed: false, transitioning: false, foreground: true) == .unconfirmed)
        // Adaptive dismissal is evidence of prior presentation, even if
        // present completion was lost. It cannot confirm document cancellation.
        monitor = FilesDismissalMonitor()
        for _ in 0..<47 {
            precondition(monitor.observe(attached: false, presentationCompleted: false,
                adaptiveDismissed: true, transitioning: false, foreground: true) == .wait)
        }
        precondition(monitor.observe(attached: false, presentationCompleted: false,
            adaptiveDismissed: true, transitioning: false, foreground: true) == .unconfirmed)
        print("PASS: missing Files callback monitor, no premature completion, transition/background grace, unknown even after adaptive dismissal; true Cancel comes from document delegate.")
    }

    @MainActor
    private static func checkTransferUI(_ api: GitHub, _ tape: DownloadTape, _ repo: SavedRepo,
                                        _ token: String, _ root: URL) async throws {
        let suite = "RepoSwitch.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var accessBegins = 0, accessEnds = 0, allowFolderAccess = true
        var pickAccess = SharedFolderAccess.live
        pickAccess.begin = { _ in
            accessBegins += 1
            return allowFolderAccess
        }
        pickAccess.end = { _ in accessEnds += 1 }
        pickAccess.acceptsImplicitGrant = false
        let model = Repos(api: api, defaults: defaults, readToken: { token }, documents: root,
                          folderAccess: pickAccess)
        model.entries = [repo]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        await model.selectDownloadFolder(.success(root))
        precondition(model.downloadDestination == .appRoot && model.selectionError == nil)
        let reopened = Repos(api: api, defaults: defaults, readToken: { token }, documents: root)
        precondition(reopened.downloadDestination == .appRoot)
        await model.selectDownloadFolder(.failure(CocoaError(.userCancelled)))
        precondition(model.downloadDestination == .appRoot && model.selectionError == nil)
        await model.selectDownloadFolder(.success(URL(string: "https://example.com/")!))
        precondition(model.downloadDestination == .appRoot && model.selectionError != nil)
        await model.selectDownloadFolder(.success(root.appendingPathComponent("Downloads", isDirectory: true)))
        precondition(model.downloadDestination == .appFolder && model.selectionError == nil)
        await model.selectDownloadFolder(.success(root))
        model.useBuiltInDestination(.appFolder)
        precondition(model.downloadDestination == .appFolder && !model.checkingFolder)
        print("PASS: application folder, default Downloads, cancellation, failure preserves selection and reset.")
        let local = root.appendingPathComponent("Builds/Current", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        await model.selectDownloadFolder(.success(local))
        precondition(model.downloadDestination == .local(["Builds", "Current"]))
        let previous = model.downloadDestination
        let restored = try DownloadDestination.restore(previous.encoded())
        precondition(restored == previous)
        let localTemp = root.appendingPathComponent("test.tmp")
        try Data([1]).write(to: localTemp)
        let savedLocal = try previous.save(temporary: localTemp, name: "test.zip",
                                           appDirectory: root.appendingPathComponent("Downloads"))
        precondition(savedLocal.inAppFolder && FileManager.default.fileExists(atPath: local.appendingPathComponent("test.zip").path))
        let invalid = try JSONEncoder().encode(["..", "outside"])
        precondition(DownloadDestination.restore(invalid) == .invalidBookmark)
        try FileManager.default.removeItem(at: local)
        try FileManager.default.createSymbolicLink(at: local, withDestinationURL: root.deletingLastPathComponent())
        do {
            try previous.validate(documents: root)
            throw TestFailure.expectedFailure
        } catch RepoError.downloadFolderAccess { }
        try FileManager.default.removeItem(at: local)
        // Preserve the actual prior fixed directory across arbitrary
        // one-shot saves. The selected folder must not become a bookmark.
        let priorFixed = root.appendingPathComponent("FixedBeforeAsk", isDirectory: true)
        try FileManager.default.createDirectory(at: priorFixed, withIntermediateDirectories: false)
        let priorMode = model.downloadDestination
        guard let fixedID = model.beginFixedFolderSelection() else { throw TestFailure.expectedFailure }
        precondition(model.checkingFolder && model.downloadBusy)
        precondition(model.beginFixedFolderSelection() == nil)
        model.useBuiltInDestination(.askEveryTime)
        precondition(model.downloadDestination == priorMode)
        model.receivedFolder(id: UUID(), result: .failure(CocoaError(.userCancelled)))
        precondition(model.checkingFolder)
        model.receivedFolder(id: fixedID, result: .success(priorFixed))
        model.receivedFolder(id: fixedID, result: .failure(CocoaError(.userCancelled)))
        await model.waitForFolderSelection()
        precondition(model.downloadDestination == .local(["FixedBeforeAsk"]) && !model.checkingFolder)
        guard let cancelFixed = model.beginFixedFolderSelection() else { throw TestFailure.expectedFailure }
        model.receivedFolder(id: cancelFixed, result: .failure(CocoaError(.userCancelled)))
        await model.waitForFolderSelection()
        precondition(model.downloadDestination == .local(["FixedBeforeAsk"]) && !model.checkingFolder)
        guard let invalidFixed = model.beginFixedFolderSelection() else { throw TestFailure.expectedFailure }
        model.receivedFolder(id: invalidFixed, result: .success(URL(string: "https://example.com/invalid")!))
        await model.waitForFolderSelection()
        precondition(model.downloadDestination == .local(["FixedBeforeAsk"]) && model.selectionError != nil)
        model.useBuiltInDestination(.askEveryTime)
        let reopenedAsk = Repos(api: api, defaults: defaults, readToken: { token }, documents: root)
        precondition(reopenedAsk.downloadDestination == .askEveryTime)
        await tape.configure("inline")
        await model.refreshReleases(repo)
        let key = ReleaseKey(repositoryID: repo.id, releaseID: 55)
        guard let release = model.releases[repo.id]?.releases.last,
              let file = model.releaseFiles[key]?.first else { throw TestFailure.expectedFailure }
        let bytes = Data("asset".utf8)
        let defaultCopy = root.appendingPathComponent("Downloads/app.ipa")
        let userFolder = root.deletingLastPathComponent().appendingPathComponent("Ask-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: userFolder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: userFolder) }
        let final = userFolder.appendingPathComponent("app.ipa")
        let before = (await tape.requests()).count

        // Cancel or unconfirmed dismissal must not even call the byte
        // transport. Reject old callbacks and conflicting download requests.
        let cancellationErrors: [Error] = [CocoaError(.userCancelled), FilesPickerFailure.dismissedWithoutResult, FilesPickerFailure.diagnosticTimeout]
        for error in cancellationErrors {
            model.downloadReleaseAsset(file, repo: repo, release: release)
            precondition(model.isDownloading(repo, .asset(file.id)))
            model.prepareDownloads(repo: repo, runID: 99)
            precondition(model.downloadChoice == nil)
            await model.waitForDownload()
            guard let id = model.pendingFolderID else { throw TestFailure.expectedFailure }
            precondition(model.takeFolderRequest(id: id))
            precondition(!model.takeFolderRequest(id: id))
            let awaiting = (await tape.requests()).count
            precondition(awaiting == before)
            model.receivedDownloadFolder(id: UUID(), result: .success(userFolder))
            precondition(model.pendingFolderID == id)
            model.receivedDownloadFolder(id: id, result: .failure(error))
            precondition(model.pendingFolderID == nil && !model.downloadBusy)
            let cancelledMessage = model.download?.message
            if error is FilesPickerFailure {
                precondition(cancelledMessage?.contains("не подтвердили выбор") == true)
            } else {
                precondition(cancelledMessage == "Скачивание отменено. Файл не загружался.")
            }
            model.receivedDownloadFolder(id: id, result: .success(userFolder))
            await model.waitForDownload()
            let afterCancel = (await tape.requests()).count
            precondition(afterCancel == before && model.download?.message == cancelledMessage)
            precondition(!FileManager.default.fileExists(atPath: final.path))
        }

        // The app-level recovery is also valid before presentation and
        // after a provider returns without calling its delegate. A later
        // successful callback must not restart a cancelled transfer.
        for claimed in [false, true] {
            model.downloadReleaseAsset(file, repo: repo, release: release)
            await model.waitForDownload()
            guard let id = model.pendingFolderID else { throw TestFailure.expectedFailure }
            if claimed { precondition(model.takeFolderRequest(id: id)) }
            model.cancelFolderRequest()
            precondition(!model.downloadBusy && model.pendingFolderID == nil)
            precondition(!model.takeFolderRequest(id: id))
            model.receivedDownloadFolder(id: id, result: .success(userFolder))
            await model.waitForDownload()
            let afterRecovery = (await tape.requests()).count
            precondition(afterRecovery == before && model.download?.message == "Скачивание отменено. Файл не загружался.")
            precondition(!FileManager.default.fileExists(atPath: final.path))
        }

        // If the user-selected directory is inaccessible, fail before any
        // bytes are downloaded; never fall back to app Documents.
        allowFolderAccess = false
        model.downloadReleaseAsset(file, repo: repo, release: release)
        await model.waitForDownload()
        guard let denied = model.pendingFolderID, model.takeFolderRequest(id: denied) else { throw TestFailure.expectedFailure }
        model.receivedDownloadFolder(id: denied, result: .success(userFolder))
        await model.waitForDownload()
        let afterDenied = (await tape.requests()).count
        precondition(afterDenied == before && !model.downloadBusy && accessBegins == 1 && accessEnds == 0)
        allowFolderAccess = true

        // Two separate real direct copies retain the filename and suffix
        // collisions without overwriting. Each grant ends once.
        for n in 1...2 {
            model.downloadReleaseAsset(file, repo: repo, release: release)
            await model.waitForDownload()
            guard let id = model.pendingFolderID, model.takeFolderRequest(id: id) else {
                throw TestFailure.expectedFailure
            }
            model.receivedDownloadFolder(id: id, result: .success(userFolder))
            await model.waitForDownload()
            guard case .finished(nil)? = model.download?.phase else { throw TestFailure.expectedFailure }
            let name = n == 1 ? "app.ipa" : "app (2).ipa"
            let data = try Data(contentsOf: userFolder.appendingPathComponent(name))
            precondition(data == bytes && !model.downloadBusy && !FileManager.default.fileExists(atPath: defaultCopy.path))
            precondition(model.downloadDestination == .askEveryTime && accessBegins == n + 1 && accessEnds == n)
        }
        let afterSave = (await tape.requests()).count
        precondition(afterSave == before + 2)
        let storedAgain = Repos(api: api, defaults: defaults, readToken: { token }, documents: root)
        precondition(storedAgain.downloadDestination == .askEveryTime)
        storedAgain.useFixedDestination()
        precondition(storedAgain.downloadDestination == .local(["FixedBeforeAsk"]))
        model.useFixedDestination()
        precondition(model.downloadDestination == .local(["FixedBeforeAsk"]))
        model.useBuiltInDestination(.appFolder)
        model.dismissDownload()
        precondition(model.download == nil)
        print("PASS: ask mode chooses first, zero fetch on cancel/denial, one-shot balanced grants, collision-safe direct copy, prior fixed folder preserved.")
        await tape.configure("normal")
        await model.refreshReleases(repo, force: true)
        precondition(model.releaseFiles[key] == nil)
        await model.refreshReleaseFiles(repo, release: release)
        precondition(model.releaseFiles[key]?.count == 2)
        model.prepareDownloads(repo: repo, runID: 99)
        await model.waitForDownload()
        guard let choice = model.downloadChoice else { throw TestFailure.expectedFailure }
        precondition(model.downloadBusy && choice.assets.count == 2)
        model.chooseDownload(choice.assets[1], from: choice)
        precondition(model.downloadChoice == nil && model.isDownloading(repo, .run(99)))
        await model.waitForDownload()
        guard case .finished(let archive)? = model.download?.phase else { throw TestFailure.expectedFailure }
        precondition(archive?.lastPathComponent == "Second.zip")
        await tape.configure("always415")
        model.prepareDownloads(repo: repo, runID: 99)
        await model.waitForDownload()
        guard let nextChoice = model.downloadChoice else { throw TestFailure.expectedFailure }
        model.chooseDownload(nextChoice.assets[0], from: nextChoice)
        await model.waitForDownload()
        guard case .failed? = model.download?.phase else { throw TestFailure.expectedFailure }
        precondition(model.download?.message.contains("415") == true && !model.downloadBusy)
        model.prepareDownloads(repo: repo, runID: 99)
        model.dismissDownload()
        await Task.yield()
        precondition(model.download == nil && model.downloadChoice == nil && !model.downloadBusy)
        await tape.configure("releaseForbidden")
        await model.refreshReleases(repo, force: true)
        precondition(model.releaseFiles[key] == nil && model.releases[repo.id] == nil)
        print("PASS: file tap, busy state, save path, refreshed files, artifact selection, HTTP 415 feedback, cancellation and access revocation.")
    }
    #endif

    static func main() async throws {
        precondition(DownloadProgress(received: 40, expected: 80, fallback: 100).fraction == 0.5)
        precondition(DownloadProgress(received: 40, expected: -1, fallback: 100).fraction == 0.4)
        precondition(DownloadProgress(received: 40, expected: -1, fallback: 0).fraction == nil)
        precondition(DownloadProgress(received: 101, expected: -1, fallback: 100).fraction == nil)
        precondition(DownloadProgress(received: 0, expected: 0, fallback: 0).fraction == nil)
        #if canImport(Darwin)
        try await checkLiveProgress()
        #endif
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
        var locks = RepoLocks.restore(nil)
        precondition(!locks.isLocked(repo.id))
        locks.lock(repo.id)
        precondition(locks.isLocked(repo.id) && !locks.isLocked(8))
        let encodedLocks = try JSONEncoder().encode(locks)
        var restoredLocks = RepoLocks.restore(encodedLocks)
        precondition(restoredLocks.isLocked(repo.id))
        restoredLocks.unlock(repo.id, confirmed: false)
        precondition(restoredLocks.isLocked(repo.id))
        restoredLocks.unlock(repo.id, confirmed: true)
        precondition(!restoredLocks.isLocked(repo.id))
        let tape = Tape()
        let api = GitHub { try await tape.respond($0) }
        do {
            _ = try await api.set(repo: repo, expected: "private", target: "public", token: token, locked: locks.isLocked(repo.id))
            throw TestFailure.expectedFailure
        } catch RepoError.locked { }
        let lockRequests = await tape.recorded()
        precondition(lockRequests.isEmpty)
        print("PASS: lock default migration, persistence, confirmed unlock, per-repo isolation, API lock guard makes no network requests.")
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
        // Failed jobs with real executed steps but absent runner ID must
        // display real duration. A canceled allocation instead displays only
        // queue/attempt elapsed time, clearly labeled as not launched.
        let failedAPI = GitHub { req in
            let path = req.url!.path
            let body: String
            if path.hasSuffix("/actions/runs") {
                body = #"{"workflow_runs":[{"id":201,"name":"Allocation failed","status":"completed","conclusion":"failure","created_at":"2026-12-22T20:50:00Z","run_started_at":"2026-12-22T20:51:00Z","updated_at":"2026-12-22T21:06:00Z"},{"id":202,"name":"Compiler failure","status":"completed","conclusion":"failure","created_at":"2026-12-22T20:40:00Z","updated_at":"2026-12-22T20:53:00Z"},{"id":203,"name":"Cancelled","status":"completed","conclusion":"cancelled","created_at":"2026-12-22T20:30:00Z","updated_at":"2026-12-22T20:45:00Z"}]}"#
            } else if path.contains("/201/jobs") || path.contains("/203/jobs") {
                body = #"{"jobs":[{"status":"completed","conclusion":"cancelled","started_at":"2026-12-22T20:30:00Z","completed_at":"2026-12-22T20:45:00Z","runner_id":0,"steps":[]}]}"#
            } else if path.contains("/202/jobs") {
                body = #"{"jobs":[{"status":"completed","conclusion":"failure","started_at":"2026-12-22T20:50:00Z","completed_at":"2026-12-22T20:52:15Z","steps":[{"status":"completed","conclusion":"failure","started_at":"2026-12-22T20:50:04Z"}]}]}"#
            } else { return try await reader.respond(req) }
            return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let failureRuns = try await failedAPI.recentRuns(repo: repo, token: token)
        precondition(failureRuns.map(\.state) == [.failure, .failure, .cancelled])
        precondition(failureRuns[0].startLabel == "Попытка с")
        precondition(failureRuns[0].start == ISO8601DateFormatter().date(from: "2026-12-22T20:51:00Z"))
        precondition(failureRuns[0].duration(at: now) == "Ожидание 15 мин 0 с · не запускалась")
        precondition(failureRuns[1].startLabel == "Начало")
        precondition(failureRuns[1].start == ISO8601DateFormatter().date(from: "2026-12-22T20:50:00Z"))
        precondition(failureRuns[1].duration(at: now) == "2 мин 15 с")
        precondition(failureRuns[2].duration(at: now) == "Ожидание 15 мин 0 с · не запускалась")
        let inaccessibleFailureJobs = GitHub { req in
            if req.url!.path.hasSuffix("/jobs") {
                return (Data(), HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
            }
            return try await failedAPI.transport(req)
        }
        let unavailable = try await inaccessibleFailureJobs.recentRuns(repo: repo, token: token)
        precondition(unavailable[0].start != nil && unavailable[0].duration(at: now) == "Попытка 15 мин 0 с · время сборки неизвестно")

        let temporaryRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        let downloads = DownloadTape(directory: temporaryRoot)
        let downloader = GitHub(transport: { try await downloads.listing($0) },
                                downloadTransport: { request, report in
                                    let result = try await downloads.download(request)
                                    if (result.1 as? HTTPURLResponse)?.statusCode == 200 { report(2, -1) }
                                    return result
                                })
        let artifacts = try await downloader.artifacts(repo: repo, runID: 99, token: token)
        precondition(artifacts.map(\.name) == ["Build.zip", "Second.zip"])
        let feed = try await downloader.recentReleases(repo: repo, token: token)
        precondition(feed.releases.map(\.id) == [56, 55, 54])
        precondition(feed.releases.map(\.latest) == [false, true, false])
        precondition(feed.releases[0].prerelease && !feed.releases[0].draft && feed.releases[0].published)
        precondition(feed.releases[1].title == "Stable" && feed.releases[1].tag == "v1.2")
        precondition(feed.releases[1].date == ISO8601DateFormatter().date(from: "2026-12-21T20:10:00Z"))
        precondition(feed.releases[2].draft && !feed.releases[2].published)
        precondition(feed.releases[2].link(repo: repo)?.absoluteString == "https://github.com/example/demo/releases")
        let releases = try await downloader.releaseAssets(repo: repo, releaseID: 55, token: token)
        precondition(releases.map(\.name) == ["RepoSwitch.ipa", "Notes.txt"])
        let emptyAssets = try await downloader.releaseAssets(repo: repo, releaseID: 56, token: token)
        precondition(emptyAssets.isEmpty)
        await downloads.configure("noLatest")
        let withoutLatest = try await downloader.recentReleases(repo: repo, token: token)
        precondition(withoutLatest.releases.allSatisfy { !$0.latest } && withoutLatest.latestWarning == nil)
        await downloads.configure("latestError")
        let latestError = try await downloader.recentReleases(repo: repo, token: token)
        precondition(latestError.releases.count == 3 && latestError.latestWarning != nil)
        await downloads.configure("latestForbidden")
        let unmarked = try await downloader.recentReleases(repo: repo, token: token)
        precondition(unmarked.releases.count == 3 && unmarked.latestWarning != nil)
        await downloads.configure("inline")
        let inline = try await downloader.recentReleases(repo: repo, token: token)
        precondition(inline.releases[0].files == [] && inline.releases[0].title == "Без названия")
        precondition(inline.releases[1].files?.map(\.name) == ["app.ipa"])
        precondition(feed.releases.allSatisfy { $0.files == nil })
        await downloads.configure("releaseForbidden")
        do { _ = try await downloader.recentReleases(repo: repo, token: token); throw TestFailure.expectedFailure }
        catch RepoError.releases(403) { }
        await downloads.configure("normal")
        var wrongAccept = URLRequest(url: URL(string: "https://api.github.com/repos/example/demo/actions/artifacts/12/zip")!)
        wrongAccept.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        wrongAccept.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        let (wrongBody, wrongResponse) = try await downloads.download(wrongAccept)
        precondition((wrongResponse as? HTTPURLResponse)?.statusCode == 415)
        try FileManager.default.removeItem(at: wrongBody)
        let destination = temporaryRoot.appendingPathComponent("Downloads")
        let zip = try await downloader.download(repo: repo, asset: artifacts[0], token: token)
        let first = try GitHub.saveDownload(zip, name: artifacts[0].name, directory: destination)
        precondition(first.lastPathComponent == "Build.zip" && FileManager.default.fileExists(atPath: first.path))
        let duplicate = try await downloader.download(repo: repo, asset: artifacts[0], token: token)
        let second = try GitHub.saveDownload(duplicate, name: artifacts[0].name, directory: destination)
        precondition(second.lastPathComponent == "Build (2).zip")
        let direct = try await downloader.download(repo: repo, asset: releases[0], token: token)
        let directBytes = try Data(contentsOf: direct)
        precondition(directBytes == Data("asset".utf8))
        try FileManager.default.removeItem(at: direct)
        await downloads.configure("releaseRedirect")
        let redirected = try await downloader.download(repo: repo, asset: releases[0], token: token)
        let redirectedBytes = try Data(contentsOf: redirected)
        precondition(redirectedBytes == Data("asset".utf8))
        try FileManager.default.removeItem(at: redirected)
        for mode in ["wrongPayload", "badRedirect"] {
            await downloads.configure(mode)
            do { _ = try await downloader.download(repo: repo, asset: artifacts[0], token: token); throw TestFailure.expectedFailure }
            catch RepoError.downloadInvalid { }
        }
        await downloads.configure("truncated")
        do { _ = try await downloader.download(repo: repo, asset: releases[0], token: token); throw TestFailure.expectedFailure }
        catch RepoError.downloadInvalid { }
        await downloads.configure("gone")
        do { _ = try await downloader.download(repo: repo, asset: artifacts[0], token: token); throw TestFailure.expectedFailure }
        catch RepoError.downloadHTTP(410) { }
        await downloads.configure("forbidden")
        do { _ = try await downloader.artifacts(repo: repo, runID: 99, token: token); throw TestFailure.expectedFailure }
        catch RepoError.actions(403) { }
        for bad in ["http://release-assets.githubusercontent.com/path", "https://githubusercontent.com.evil.example/path",
                    "https://user@release-assets.githubusercontent.com/path", "https://release-assets.githubusercontent.com:444/path"] {
            do { _ = try GitHub.redirectedDownloadRequest(bad); throw TestFailure.expectedFailure }
            catch RepoError.downloadInvalid { }
        }
        precondition(!GitHub.safeFilename("../path") && !GitHub.safeFilename("path\\file") && !GitHub.safeFilename("."))
        let fileRequests = await downloads.requests()
        precondition(fileRequests.filter { $0.url?.host != "api.github.com" }.count == 4)
        let archiveRequests = fileRequests.filter { $0.url?.host == "api.github.com" && $0.url?.path.hasSuffix("/zip") == true }
        precondition(archiveRequests.count >= 5)
        precondition(archiveRequests.dropFirst().allSatisfy { $0.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json" })
        let releaseRequests = fileRequests.filter { $0.url?.host == "api.github.com" && $0.url?.path.contains("/releases/assets/") == true }
        precondition(!releaseRequests.isEmpty && releaseRequests.allSatisfy { $0.value(forHTTPHeaderField: "Accept") == "application/octet-stream" })
        await downloads.configure("fallback")
        let retried = try await downloader.download(repo: repo, asset: artifacts[0], token: token)
        try FileManager.default.removeItem(at: retried)
        let attempts = Array((await downloads.requests()).dropFirst(fileRequests.count))
        precondition(attempts.count == 3 && attempts[0].url == attempts[1].url)
        precondition(attempts[1].value(forHTTPHeaderField: "Accept") == nil)
        precondition(attempts[2].value(forHTTPHeaderField: "Authorization") == nil)
        await downloads.configure("always415")
        let before415 = await downloads.requests().count
        for asset in [artifacts[0], releases[0]] {
            do { _ = try await downloader.download(repo: repo, asset: asset, token: token); throw TestFailure.expectedFailure }
            catch RepoError.downloadHTTP(415) { }
        }
        let after415 = await downloads.requests().count
        precondition(after415 == before415 + 3)
        await downloads.configure("rateLimit")
        do { _ = try await downloader.download(repo: repo, asset: releases[0], token: token); throw TestFailure.expectedFailure }
        catch RepoError.rejected(429) { }
        await downloads.configure("cutZip")
        do { _ = try await downloader.download(repo: repo, asset: artifacts[0], token: token); throw TestFailure.expectedFailure }
        catch RepoError.downloadInvalid { }
        await downloads.configure("zipComment")
        let commented = try await downloader.download(repo: repo, asset: artifacts[0], token: token)
        try FileManager.default.removeItem(at: commented)
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: temporaryRoot.path)
        precondition(remainingFiles == ["Downloads"])
        print("PASS: inline assets, unavailable badge, bounded Actions 415 recovery, no metadata retry on Releases, rate limit, ZIP end record and temporary file cleanup.")
        #if canImport(Darwin)
        checkFilesDismissalMonitor()
        try await checkTransferUI(downloader, downloads, repo, token, temporaryRoot.appendingPathComponent("TransferTest"))
        // Saved folder is a bookmark, not a path string, and corrupted data
        // does not silently revert to the app's Downloads directory.
        let folder = temporaryRoot.appendingPathComponent("SharedDownloads")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let bookmark = Data([1, 2, 3, 4])
        let persisted = try JSONEncoder().encode(SharedDownloadFolder(bookmark: bookmark, label: "Файлы → SharedDownloads"))
        let chosen = DownloadDestination.restore(persisted)
        precondition(chosen.isShared && chosen.label == "Файлы → SharedDownloads")
        precondition(DownloadDestination.restore(nil) == .appFolder)
        precondition(DownloadDestination.restore(Data("bad".utf8)) == .invalidBookmark)
        var started = 0, stopped = 0
        let granted = SharedFolderAccess(resolve: { data in
            precondition(data == bookmark)
            return (folder, false)
        }, begin: { url in
            precondition(url == folder)
            started += 1
            return true
        }, end: { url in
            precondition(url == folder)
            stopped += 1
        })
        var picker = granted
        picker.bookmark = { url in
            precondition(url == folder)
            return bookmark
        }
        let selection = try DownloadDestination.selecting(folder, documents: destination, access: picker)
        precondition(selection == chosen && started == 1 && stopped == 1)
        started = 0
        stopped = 0
        precondition(picker.begin(folder))
        let held = try DownloadDestination.selecting(folder, documents: destination, access: picker, pickerGrant: true)
        precondition(held == chosen && started == 1 && stopped == 0)
        picker.end(folder)
        precondition(stopped == started)
        let restoredSelection = try DownloadDestination.restore(selection.encoded())
        precondition(restoredSelection == chosen)
        // Selection persists the still-granted URL without immediately resolving
        // it a second time. Later opens independently require a valid bookmark.
        picker.resolve = { _ in throw TestFailure.expectedFailure }
        let fresh = try DownloadDestination.selecting(folder, documents: destination, access: picker)
        precondition(fresh == chosen && started == 2 && stopped == 2)
        started = 0
        stopped = 0
        try chosen.validate(access: granted)
        precondition(started == 1 && stopped == 1)
        let staged = temporaryRoot.appendingPathComponent("staged")
        try Data("payload".utf8).write(to: staged)
        let external = try chosen.save(temporary: staged, name: "Build.zip", appDirectory: destination, access: granted)
        precondition(!external.inAppFolder && external.url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == folder.resolvingSymlinksInPath().standardizedFileURL.path)
        let externalData = try Data(contentsOf: external.url)
        precondition(externalData == Data("payload".utf8) && external.label.contains("SharedDownloads"))
        try Data("new payload".utf8).write(to: staged)
        let another = try chosen.save(temporary: staged, name: "Build.zip", appDirectory: destination, access: granted)
        precondition(another.url.lastPathComponent == "Build (2).zip")
        let preserved = try Data(contentsOf: external.url)
        precondition(preserved == Data("payload".utf8) && started == stopped && started == 3)
        let folderEntries = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(Set(folderEntries) == Set(["Build.zip", "Build (2).zip"]))

        let stale = SharedFolderAccess(resolve: { _ in (folder, true) },
                                        begin: { _ in preconditionFailure("stale bookmark accessed") },
                                        end: { _ in preconditionFailure("stale bookmark stopped") })
        let deniedFolder = SharedFolderAccess(resolve: { _ in (folder, false) }, begin: { _ in false },
                                               end: { _ in preconditionFailure("denied scope stopped") })
        let broken = SharedFolderAccess(resolve: { _ in throw TestFailure.expectedFailure },
                                        begin: { _ in preconditionFailure("invalid bookmark accessed") },
                                        end: { _ in preconditionFailure("invalid bookmark stopped") })
        try Data("keep temp".utf8).write(to: staged)
        for access in [stale, deniedFolder, broken] {
            do {
                _ = try chosen.save(temporary: staged, name: "MustNotSave.zip", appDirectory: destination, access: access)
                throw TestFailure.expectedFailure
            } catch RepoError.downloadFolderAccess { } catch is FolderFailure { }
            precondition(FileManager.default.fileExists(atPath: staged.path))
            precondition(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("MustNotSave.zip").path))
        }
        var implicit = SharedFolderAccess(resolve: { _ in (folder, false) }, begin: { _ in false },
                                          end: { _ in preconditionFailure("unacquired scope stopped") })
        implicit.acceptsImplicitGrant = true
        implicit.bookmark = { _ in bookmark }
        let implicitChoice = try DownloadDestination.selecting(folder, documents: destination, access: implicit)
        try implicitChoice.validate(access: implicit)
        let implicitTemp = temporaryRoot.appendingPathComponent("implicit.tmp")
        try Data("implicit".utf8).write(to: implicitTemp)
        let actual = try implicitChoice.save(temporary: implicitTemp, name: "Implicit.txt", appDirectory: destination, access: implicit)
        let actualBytes = try Data(contentsOf: actual.url)
        precondition(actualBytes == Data("implicit".utf8) && !actual.inAppFolder)
        let deleted = temporaryRoot.appendingPathComponent("missing-folder")
        var deletedStopped = false
        let missingFolder = SharedFolderAccess(resolve: { _ in (deleted, false) }, begin: { _ in true },
                                                end: { _ in deletedStopped = true })
        do {
            _ = try chosen.save(temporary: staged, name: "MustNotSave.zip", appDirectory: destination, access: missingFolder)
            throw TestFailure.expectedFailure
        } catch RepoError.downloadFolderAccess { }
        precondition(deletedStopped && !FileManager.default.fileExists(atPath: deleted.path))
        do {
            _ = try DownloadDestination.invalidBookmark.save(temporary: staged, name: "MustNotSave.zip", appDirectory: destination)
            throw TestFailure.expectedFailure
        } catch RepoError.downloadFolderAccess { }
        precondition(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("MustNotSave.zip").path))
        // Diagnostics never accept source, wrong bytes or inaccessible output.
        let probe = try FilesDiagnosticProbe(filename: "Probe.txt")
        defer { probe.cleanup() }
        precondition(FileManager.default.fileExists(atPath: probe.source.path))
        do { try probe.verifyExport(probe.source); throw TestFailure.expectedFailure }
        catch is FilesDiagnosticProbe.Failure { }
        let output = temporaryRoot.appendingPathComponent("Probe-output.txt")
        let bytes = FilesDiagnosticProbe.payload
        // Re-use exactly the same URL after changing its size and contents.
        // Cached URL metadata must never change the actual-contents verdict.
        for wrong in [Data(), Data("wrong".utf8), Data(repeating: 0x78, count: bytes.count), bytes + Data([0x00])] {
            try wrong.write(to: output)
            do { try probe.verifyExport(output); throw TestFailure.expectedFailure }
            catch FilesDiagnosticProbe.Failure.mismatched { }
            try bytes.write(to: output)
            try probe.verifyExport(output)
        }
        let directory = temporaryRoot.appendingPathComponent("Probe-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do { try probe.verifyExport(directory); throw TestFailure.expectedFailure }
        catch FilesDiagnosticProbe.Failure.unreadable { }
        probe.cleanup()
        precondition(!FileManager.default.fileExists(atPath: probe.root.path))
        print("PASS: diagnostic probe requires actual destination bytes, rejects source, short/oversized/same-size wrong bytes and directory; same URL rewrite and staging cleanup.")
        print("PASS: folder bookmark persistence, balanced scope access, stale/denied/invalid/no directory, coordinated save and collision behavior, no fallback on failure.")
        #endif
        print("PASS: release list/pre-release/draft, latest ID distinct from first result, latest 404/error, real paginated assets, source-specific Accept (reproduced 415 on old Actions header), binary release and ZIP redirect, secure downloads.")
        print("PASS: failed build timing, never-started allocation timing, unknown execution timing, streamed artifacts and release assets, expiration, safe names, collision-free save, HTTP/redirect/payload validation and token stripping.")
        print("PASS: actual job timestamps exclude queue time, active and completed durations, skipped/cancelled placeholders, latest attempt, caching, absent timing.")
        print("PASS: exact token-filtered repository discovery, pagination, GET-only Actions history, ordering, live duration, status, missing permissions and identity checks.")
        print("PASS: URL validation, open, close, stale state, changed repository identity, no write retry after a timeout.")
    }
}
