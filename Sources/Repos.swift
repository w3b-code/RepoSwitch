import Foundation
import Combine

struct ReleaseKey: Hashable {
    let repositoryID: Int64
    let releaseID: Int64
}

enum DownloadTarget: Equatable {
    case run(Int64)
    case asset(String)
}

struct DownloadChoice: Identifiable {
    let id = UUID()
    let repo: SavedRepo
    let tokenVersion: UUID
    let runID: Int64
    let assets: [DownloadAsset]
}

struct DownloadStatus {
    enum Phase {
        case loading, saving, choosingFolder(DownloadAsset), finished(URL?), failed, empty

        var saving: Bool {
            switch self { case .saving, .choosingFolder: return true; default: return false }
        }

        var active: Bool {
            switch self {
            case .loading, .saving, .choosingFolder: return true
            default: return false
            }
        }
    }

    let id = UUID()
    let repo: SavedRepo
    let target: DownloadTarget
    var message: String
    var phase: Phase = .loading
    var progress: DownloadProgress?
}

@MainActor
final class Repos: ObservableObject {
    @Published var entries: [SavedRepo]
    @Published private(set) var locks: RepoLocks
    @Published var states: [Int64: GitHubRepo] = [:]
    @Published var errors: [Int64: String] = [:]
    @Published var busy = false
    @Published var hasToken = false
    @Published private(set) var confirmedExpiration: Date?
    @Published private(set) var manualExpiration: Date?
    @Published private(set) var tokenRejected = false
    @Published var message: String?
    @Published private(set) var available: [GitHubRepo]?
    @Published private(set) var availableLoading = false
    @Published private(set) var availableError: String?
    @Published private(set) var runs: [Int64: [GitHubRun]] = [:]
    @Published private(set) var runLoading: Set<Int64> = []
    @Published private(set) var runErrors: [Int64: String] = [:]
    @Published private(set) var runRefreshed: [Int64: Date] = [:]
    @Published private(set) var releases: [Int64: ReleaseFeed] = [:]
    @Published private(set) var releaseLoading: Set<Int64> = []
    @Published private(set) var releaseErrors: [Int64: String] = [:]
    @Published private(set) var releaseRefreshed: [Int64: Date] = [:]
    @Published private(set) var releaseFiles: [ReleaseKey: [DownloadAsset]] = [:]
    @Published private(set) var releaseFileLoading: Set<ReleaseKey> = []
    @Published private(set) var releaseFileErrors: [ReleaseKey: String] = [:]
    @Published var downloadChoice: DownloadChoice?
    @Published private(set) var download: DownloadStatus?
    private var folderBeingPresented: UUID?
    var pendingFolderID: UUID? {
        guard case .choosingFolder? = download?.phase else { return nil }
        return download?.id
    }
    private var transfer: Task<Void, Never>?
    var downloadBusy: Bool { checkingFolder || download?.phase.active == true || downloadChoice != nil }
    var savingFile: Bool { download?.phase.saving == true }

    func isDownloading(_ repo: SavedRepo, _ target: DownloadTarget) -> Bool {
        download?.repo == repo && download?.target == target && download?.phase.active == true
    }

    @Published private(set) var downloadDestination: DownloadDestination
    @Published private(set) var downloadFolderProblem: String?
    @Published private(set) var checkingFolder = false
    @Published private(set) var selectionError: String?
    private let api: GitHub
    private let defaults: UserDefaults
    private let readToken: () throws -> String?
    private let documents: URL?
    private let folderAccess: SharedFolderAccess
    private static let lastFixedKey = "download-destination-last-fixed.v1"
    private static let key = "favorite-repositories.v1"
    private static let locksKey = "repository-visibility-locks.v1"
    private static let folderKey = "download-destination-bookmark.v1"
    private static let confirmedKey = "github-token-expiration-confirmed.v1"
    private static let manualKey = "github-token-expiration-manual.v1"
    private var tokenVersion = UUID()
    private var checkingExpiration = false

    init(api: GitHub = .live, defaults: UserDefaults = .standard,
         readToken: @escaping () throws -> String? = Vault.get,
         documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
         folderAccess: SharedFolderAccess = .live) {
        self.api = api
        self.defaults = defaults
        self.readToken = readToken
        self.documents = documents
        self.folderAccess = folderAccess
        LegacyExportCleanup.prepareForLaunch()
        entries = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([SavedRepo].self, from: $0) } ?? []
        locks = RepoLocks.restore(defaults.data(forKey: Self.locksKey))
        downloadDestination = DownloadDestination.restore(defaults.data(forKey: Self.folderKey))
        if downloadDestination == .invalidBookmark { downloadFolderProblem = RepoError.downloadFolderAccess.errorDescription }
        hasToken = (try? readToken()) != nil
        if hasToken {
            confirmedExpiration = defaults.object(forKey: Self.confirmedKey) as? Date
            manualExpiration = defaults.object(forKey: Self.manualKey) as? Date
        }
    }

    private func persist() throws {
        defaults.set(try JSONEncoder().encode(entries), forKey: Self.key)
    }

    func lock(_ repo: SavedRepo) {
        guard !busy, entries.contains(repo), !locks.isLocked(repo.id) else { return }
        var updated = locks
        updated.lock(repo.id)
        persistLocks(updated)
    }

    func unlock(_ repo: SavedRepo, confirmed: Bool) {
        guard !busy, confirmed, entries.contains(repo), locks.isLocked(repo.id) else { return }
        var updated = locks
        updated.unlock(repo.id, confirmed: confirmed)
        persistLocks(updated)
    }

    private func persistLocks(_ updated: RepoLocks) {
        do {
            defaults.set(try JSONEncoder().encode(updated), forKey: Self.locksKey)
            locks = updated
        } catch { message = "Не удалось сохранить замок." }
    }

    private func token() throws -> String {
        guard let value = try readToken() else { throw RepoError.token }
        return value
    }

    func saveToken(_ input: String, manualDate: Date?) throws {
        guard !busy, !savingFile else { throw RepoError.unclear }
        try Vault.save(input)
        tokenVersion = UUID()
        clearRemoteLists()
        checkingExpiration = false
        tokenRejected = false
        confirmedExpiration = nil
        defaults.removeObject(forKey: Self.confirmedKey)
        updateManualExpiration(manualDate)
        hasToken = true
        states = [:]
        errors = [:]
        message = nil
    }

    func removeToken() {
        guard !busy, !savingFile else { return }
        do {
            try Vault.remove()
            tokenVersion = UUID()
            clearRemoteLists()
            checkingExpiration = false
            tokenRejected = false
            confirmedExpiration = nil
            defaults.removeObject(forKey: Self.confirmedKey)
            updateManualExpiration(nil)
            hasToken = false
            states = [:]
            errors = [:]
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func clearRemoteLists() {
        available = nil
        availableError = nil
        availableLoading = false
        runs = [:]
        runLoading = []
        runErrors = [:]
        runRefreshed = [:]
        releases = [:]
        releaseLoading = []
        releaseErrors = [:]
        releaseRefreshed = [:]
        releaseFiles = [:]
        releaseFileLoading = []
        releaseFileErrors = [:]
        downloadChoice = nil
        dismissDownload()
    }

    func updateManualExpiration(_ date: Date?) {
        manualExpiration = date.flatMap { Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: $0))?.addingTimeInterval(-1) }
        defaults.set(manualExpiration, forKey: Self.manualKey)
    }

    func refreshExpiration() async {
        guard hasToken, !checkingExpiration else { return }
        let version = tokenVersion
        checkingExpiration = true
        defer { if tokenVersion == version { checkingExpiration = false } }
        do {
            let date = try await api.tokenExpiration(token())
            guard version == tokenVersion else { return }
            confirmedExpiration = date
            defaults.set(date, forKey: Self.confirmedKey)
            tokenRejected = false
        } catch RepoError.rejected(401) {
            guard version == tokenVersion else { return }
            tokenRejected = true
        } catch {
            // An offline check doesn't erase the last confirmed date.
        }
    }

    func remove(_ repo: SavedRepo) {
        guard !busy, download?.repo != repo || !savingFile else { return }
        entries.removeAll { $0.id == repo.id }
        states[repo.id] = nil
        errors[repo.id] = nil
        runs[repo.id] = nil
        runErrors[repo.id] = nil
        runRefreshed[repo.id] = nil
        clearReleaseData(repo.id)
        releaseErrors[repo.id] = nil
        if downloadChoice?.repo.id == repo.id { downloadChoice = nil }
        if download?.repo == repo { dismissDownload() }
        do { try persist() } catch { message = error.localizedDescription }
    }

    func loadAvailable() async {
        guard hasToken, !availableLoading else { return }
        let version = tokenVersion
        availableLoading = true
        availableError = nil
        defer { if tokenVersion == version { availableLoading = false } }
        do {
            let result = try await api.availableRepositories(token: token())
            guard version == tokenVersion, !Task.isCancelled else { return }
            available = result
        } catch {
            guard version == tokenVersion, !Task.isCancelled else { return }
            available = nil
            availableError = error.localizedDescription
        }
    }

    func add(_ selection: GitHubRepo) async throws {
        guard !busy, hasToken else { throw RepoError.unclear }
        guard !entries.contains(where: { $0.id == selection.id }) else { throw RepoError.duplicate }
        let version = tokenVersion
        busy = true
        defer { busy = false }
        let key = try token()
        let repo = try await api.read(repo: selection.saved, token: key)
        guard try await api.hasAdministration(repo: repo, token: key) else { throw RepoError.rejected(403) }
        guard version == tokenVersion, !Task.isCancelled else { throw RepoError.unclear }
        guard !entries.contains(where: { $0.id == repo.id }) else { throw RepoError.duplicate }
        entries.append(repo.saved)
        do { try persist() } catch { entries.removeAll { $0.id == repo.id }; throw error }
        states[repo.id] = repo
        message = nil
    }

    // Reading runs never disables the visibility buttons.
    func refreshRuns(_ repo: SavedRepo, force: Bool = false) async {
        guard hasToken, entries.contains(repo), !runLoading.contains(repo.id) else { return }
        if !force, let last = runRefreshed[repo.id], Date().timeIntervalSince(last) < 15 { return }
        let version = tokenVersion
        runLoading.insert(repo.id)
        runErrors[repo.id] = nil
        defer { if version == tokenVersion { runLoading.remove(repo.id) } }
        do {
            let result = try await api.recentRuns(repo: repo, token: token(), previous: runs[repo.id] ?? [])
            guard tokenVersion == version, entries.contains(repo), !Task.isCancelled else { return }
            runs[repo.id] = result
            runRefreshed[repo.id] = Date()
        } catch {
            guard tokenVersion == version, entries.contains(repo), !Task.isCancelled else { return }
            // A revoked permission must not expose stale private run titles.
            if let error = error as? RepoError {
                switch error {
                case .actions(403), .actions(404), .rejected(401), .rejected(403), .rejected(404), .changed:
                    runs[repo.id] = nil
                    runRefreshed[repo.id] = nil
                default: break
                }
            }
            runErrors[repo.id] = error.localizedDescription
        }
    }

    private func clearReleaseData(_ repositoryID: Int64) {
        releases[repositoryID] = nil
        releaseRefreshed[repositoryID] = nil
        releaseFiles = releaseFiles.filter { $0.key.repositoryID != repositoryID }
        releaseFileErrors = releaseFileErrors.filter { $0.key.repositoryID != repositoryID }
    }

    func refreshReleases(_ repo: SavedRepo, force: Bool = false) async {
        guard hasToken, entries.contains(repo), !releaseLoading.contains(repo.id) else { return }
        if !force, let last = releaseRefreshed[repo.id], Date().timeIntervalSince(last) < 30 { return }
        let version = tokenVersion
        releaseLoading.insert(repo.id)
        releaseErrors[repo.id] = nil
        defer { if tokenVersion == version { releaseLoading.remove(repo.id) } }
        do {
            let result = try await api.recentReleases(repo: repo, token: token())
            guard version == tokenVersion, entries.contains(repo), !Task.isCancelled else { return }
            releases[repo.id] = result
            releaseRefreshed[repo.id] = Date()
            let active = Set(result.releases.map(\.id))
            releaseFiles = releaseFiles.filter { $0.key.repositoryID != repo.id || active.contains($0.key.releaseID) }
            releaseFileErrors = releaseFileErrors.filter { $0.key.repositoryID != repo.id || active.contains($0.key.releaseID) }
            for release in result.releases {
                let key = ReleaseKey(repositoryID: repo.id, releaseID: release.id)
                if let files = release.files {
                    releaseFiles[key] = files
                    releaseFileErrors[key] = nil
                } else if !releaseFileLoading.contains(key) {
                    releaseFiles[key] = nil
                }
            }
        } catch {
            guard version == tokenVersion, entries.contains(repo), !Task.isCancelled else { return }
            if let error = error as? RepoError {
                switch error {
                case .releases(403), .releases(404), .rejected(401), .rejected(403), .rejected(404), .changed:
                    clearReleaseData(repo.id)
                default: break
                }
            }
            releaseErrors[repo.id] = Self.downloadError(error)
        }
    }

    func refreshReleaseFiles(_ repo: SavedRepo, release: ReleaseSummary, force: Bool = false) async {
        let key = ReleaseKey(repositoryID: repo.id, releaseID: release.id)
        guard hasToken, entries.contains(repo), releases[repo.id]?.releases.contains(where: { $0.id == release.id && $0.files == nil }) == true,
              !releaseFileLoading.contains(key), force || releaseFiles[key] == nil else { return }
        let version = tokenVersion
        releaseFileLoading.insert(key)
        releaseFileErrors[key] = nil
        defer { if tokenVersion == version { releaseFileLoading.remove(key) } }
        do {
            let assets = try await api.releaseAssets(repo: repo, releaseID: release.id, token: token())
            guard version == tokenVersion, entries.contains(repo), !Task.isCancelled,
                  releases[repo.id]?.releases.contains(where: { $0.id == release.id && $0.files == nil }) == true else { return }
            releaseFiles[key] = assets
        } catch {
            guard version == tokenVersion, entries.contains(repo), !Task.isCancelled,
                  releases[repo.id]?.releases.contains(where: { $0.id == release.id && $0.files == nil }) == true else { return }
            if let error = error as? RepoError {
                switch error {
                case .releases(403), .releases(404), .rejected(401), .rejected(403), .rejected(404), .changed:
                    releaseFiles[key] = nil
                default: break
                }
            }
            releaseFileErrors[key] = Self.downloadError(error)
        }
    }

    private var folderSelection: Task<Void, Never>?
    private var fixedFolderRequestID: UUID?

    // Claim the operation before presenting Files, not on the later
    // asynchronous callback. A mode change or download cannot race it.
    func beginFixedFolderSelection() -> UUID? {
        guard !downloadBusy, downloadDestination != .askEveryTime else { return nil }
        let id = UUID()
        checkingFolder = true
        fixedFolderRequestID = id
        return id
    }

    func receivedFolder(id: UUID, result: Result<URL, Error>) {
        guard fixedFolderRequestID == id, checkingFolder else { return }
        // Only the first callback may use the picker grant.
        fixedFolderRequestID = nil
        let url = try? result.get()
        let granted = url?.startAccessingSecurityScopedResource() == true
        folderSelection = Task {
            defer {
                if granted { url?.stopAccessingSecurityScopedResource() }
                checkingFolder = false
                folderSelection = nil
            }
            await commitFolderSelection(result, pickerGrant: granted)
        }
    }

    func waitForFolderSelection() async {
        await folderSelection?.value
    }

    func selectDownloadFolder(_ result: Result<URL, Error>, pickerGrant: Bool = false) async {
        guard !downloadBusy else { return }
        checkingFolder = true
        defer { checkingFolder = false }
        await commitFolderSelection(result, pickerGrant: pickerGrant)
    }

    private func commitFolderSelection(_ result: Result<URL, Error>, pickerGrant: Bool) async {
        selectionError = nil
        let url: URL
        do {
            url = try result.get()
        } catch {
            if (error as? CocoaError)?.code == .fileReadUnknown {
                selectionError = "Система вернула пустой список папок. Можно использовать «Загрузки RepoSwitch»."
            } else if error is FilesPickerFailure {
                selectionError = "«Файлы» закрылись, не подтвердив выбор. Настройка не изменена."
            } else if (error as? CocoaError)?.code != .userCancelled {
                selectionError = "«Файлы» не вернули папку. Можно использовать «Загрузки RepoSwitch» без выбора папки."
            }
            return
        }

        let documents = self.documents
        let access = self.folderAccess
        do {
            // File providers can block while resolving bookmarks. Keep their
            // work off the UI thread, after Files has dismissed its picker.
            let choice = try await Task.detached(priority: .userInitiated) {
                try DownloadDestination.selecting(url, documents: documents, access: access, pickerGrant: pickerGrant)
            }.value
            try storeDestination(choice)
        } catch {
            selectionError = (error as? FolderFailure)?.errorDescription ?? "Не удалось открыть выбранную папку. Проверьте доступ в «Файлах» и выберите её заново. Настройка не изменена."
        }
    }

    private func storeDestination(_ choice: DownloadDestination) throws {
        let encoded = try choice.encoded()
        if choice == .askEveryTime, downloadDestination != .askEveryTime {
            // Keep a previous local subfolder or external bookmark across mode changes.
            defaults.set(defaults.data(forKey: Self.folderKey), forKey: Self.lastFixedKey)
        } else if choice != .askEveryTime {
            defaults.set(encoded, forKey: Self.lastFixedKey)
        }
        defaults.set(encoded, forKey: Self.folderKey)
        downloadDestination = choice
        downloadFolderProblem = nil
        selectionError = nil
    }

    func useBuiltInDestination(_ choice: DownloadDestination) {
        guard !downloadBusy, [.appFolder, .appRoot, .askEveryTime].contains(choice) else { return }
        do { try storeDestination(choice) }
        catch { selectionError = "Не удалось сохранить настройку." }
    }

    func useFixedDestination() {
        guard !downloadBusy, downloadDestination == .askEveryTime else { return }
        let fixed = DownloadDestination.restore(defaults.data(forKey: Self.lastFixedKey))
        // Preserve invalid data and require re-selection instead of silently
        // saving a user's private file to a different directory.
        if fixed == .invalidBookmark {
            defaults.set(defaults.data(forKey: Self.lastFixedKey), forKey: Self.folderKey)
            downloadDestination = fixed
            downloadFolderProblem = RepoError.downloadFolderAccess.errorDescription
        } else if fixed != .askEveryTime {
            do { try storeDestination(fixed) }
            catch { selectionError = "Не удалось восстановить папку." }
        }
    }

    func takeFolderRequest(id: UUID) -> Bool {
        guard download?.id == id, folderBeingPresented != id,
              case .choosingFolder? = download?.phase else { return false }
        folderBeingPresented = id
        return true
    }

    /// The one-shot picker callback must acquire the granted URL before
    /// returning to UIKit. Do not fetch file bytes until a valid directory
    /// has actually been chosen. No persistent bookmark for Ask mode.
    func receivedDownloadFolder(id: UUID, result: Result<URL, Error>) {
        guard let status = download, status.id == id, folderBeingPresented == id,
              case .choosingFolder(let file) = status.phase else { return }
        folderBeingPresented = nil
        let picked: PickedDownloadFolder
        do {
            picked = try PickedDownloadFolder(url: result.get(), access: folderAccess)
        } catch {
            if (error as? CocoaError)?.code == .userCancelled {
                // There cannot be a downloaded copy here: the picker ran
                // BEFORE the transfer. Safe even if iOS omitted Cancel.
                download?.phase = .empty
                download?.message = "Скачивание отменено. Файл не загружался."
            } else if error is FilesPickerFailure {
                download?.phase = .failed
                download?.message = "«Файлы» не подтвердили выбор. Файл не загружался. Можно использовать «Загрузки RepoSwitch» в настройках."
            } else {
                download?.phase = .failed
                download?.message = "Папка не выбрана или недоступна. Файл не загружался."
            }
            return
        }
        download?.phase = .loading
        download?.message = "Подготовка · " + file.name
        transfer = Task {
            defer {
                picked.close()
                if download?.id == status.id { transfer = nil }
            }
            await performDownload(status: status, file: file, destination: .askEveryTime, picked: picked)
        }
    }

    /// Explicit cancellation before any file bytes are fetched. Invalidate
    /// the request even if UIKit never delivered its dismissal callback.
    func cancelFolderRequest() {
        guard case .choosingFolder? = download?.phase else { return }
        folderBeingPresented = nil
        download?.phase = .empty
        download?.message = "Скачивание отменено. Файл не загружался."
    }

    func dismissDownload() {
        // Once the file provider is committing the write it cannot be cancelled.
        guard !savingFile else { return }
        transfer?.cancel()
        transfer = nil
        download = nil
    }

    func waitForDownload() async {
        await transfer?.value
    }

    func prepareDownloads(repo: SavedRepo, runID: Int64) {
        startDownload(repo: repo, target: .run(runID), asset: nil)
    }

    func chooseDownload(_ asset: DownloadAsset, from choice: DownloadChoice) {
        guard downloadChoice?.id == choice.id, tokenVersion == choice.tokenVersion,
              choice.assets.contains(asset) else { return }
        downloadChoice = nil
        startDownload(repo: choice.repo, target: .run(choice.runID), asset: asset)
    }

    func downloadReleaseAsset(_ asset: DownloadAsset, repo: SavedRepo, release: ReleaseSummary) {
        let key = ReleaseKey(repositoryID: repo.id, releaseID: release.id)
        guard releaseFiles[key]?.contains(asset) == true else { return }
        startDownload(repo: repo, target: .asset(asset.id), asset: asset)
    }

    private func startDownload(repo: SavedRepo, target: DownloadTarget, asset: DownloadAsset?) {
        guard hasToken, entries.contains(repo), !downloadBusy else { return }
        let status = DownloadStatus(repo: repo, target: target,
                                    message: asset?.name ?? "Получаем список файлов сборки…")
        download = status
        transfer = Task {
            guard download?.id == status.id else { return }
            defer { if download?.id == status.id { transfer = nil } }
            do {
                let key = try token()
                let file: DownloadAsset
                if let asset {
                    file = asset
                } else if case .run(let runID) = target {
                    let files = try await api.artifacts(repo: repo, runID: runID, token: key)
                    guard download?.id == status.id else { return }
                    guard let first = files.first else {
                        download?.message = "У сборки нет доступных файлов."
                        download?.phase = .empty
                        return
                    }
                    if files.count > 1 {
                        transfer = nil
                        download = nil
                        downloadChoice = DownloadChoice(repo: repo, tokenVersion: tokenVersion,
                                                        runID: runID, assets: files)
                        return
                    }
                    file = first
                } else { throw RepoError.downloadInvalid }

                let destination = downloadDestination
                if destination == .askEveryTime {
                    download?.message = "Выберите папку для \(file.name)"
                    download?.phase = .choosingFolder(file)
                    return
                }
                await performDownload(status: status, file: file, destination: destination)
            } catch {
                reportDownloadFailure(error, id: status.id)
            }
        }
    }

    private func performDownload(status: DownloadStatus, file: DownloadAsset,
                                 destination: DownloadDestination, picked: PickedDownloadFolder? = nil) async {
        do {
            guard download?.id == status.id else { return }
            let key = try token()
            let documents = self.documents
            let access = self.folderAccess
            // Retain a selected one-shot scope only for this transfer.
            download?.message = "Подготовка · \(file.name)"
            try await Task.detached(priority: .utility) {
                if let picked { try picked.validate() }
                else { try destination.validate(access: access, documents: documents) }
            }.value
            guard download?.id == status.id, !Task.isCancelled else { return }
            downloadFolderProblem = nil
            download?.message = file.name
            download?.progress = DownloadProgress(received: 0, expected: file.bytes, fallback: 0)
            let temporary = try await api.download(repo: status.repo, asset: file, token: key) { [weak self] update in
                Task { @MainActor in
                    guard let self, self.download?.id == status.id,
                          let prior = self.download?.progress, update.received >= prior.received else { return }
                    self.download?.progress = update
                }
            }
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard download?.id == status.id, !Task.isCancelled else { return }
            download?.progress = nil
            download?.phase = .saving
            download?.message = "Сохраняем \(file.name)…"
            let saved = try await Task.detached(priority: .utility) {
                if let picked { return try picked.save(temporary: temporary, name: file.name) }
                guard let documents else { throw RepoError.downloadStorage }
                let folder = documents.appendingPathComponent("Downloads", isDirectory: true)
                return try destination.save(temporary: temporary, name: file.name, appDirectory: folder, access: access)
            }.value
            guard download?.id == status.id else { return }
            download?.message = "Скачано · \(saved.url.lastPathComponent)\n\(saved.label)"
            download?.phase = .finished(saved.inAppFolder ? saved.url : nil)
        } catch {
            reportDownloadFailure(error, id: status.id, fixedDestination: picked == nil)
        }
    }

    private func reportDownloadFailure(_ error: Error, id: UUID, fixedDestination: Bool = false) {
        guard download?.id == id else { return }
        download?.progress = nil
        download?.message = Self.downloadError(error)
        download?.phase = .failed
        // A one-time choice is not a broken stored destination.
        guard fixedDestination else { return }
        if error is FolderFailure {
            downloadFolderProblem = Self.downloadError(error)
        } else if let problem = error as? RepoError, case .downloadFolderAccess = problem {
            downloadFolderProblem = Self.downloadError(error)
        }
    }

    private static func downloadError(_ error: Error) -> String {
        // Do not expose signed storage URLs from transport/decoding errors.
        if let folder = error as? FolderFailure { return folder.errorDescription ?? "Папка недоступна." }
        if let problem = error as? RepoError { return problem.errorDescription ?? "Не удалось скачать файл." }
        return "Не удалось скачать файл. Проверьте соединение и попробуйте ещё раз."
    }

    func refresh() async {
        guard !busy, hasToken else { return }
        busy = true
        defer { busy = false }
        message = nil
        do {
            let token = try token()
            for item in entries {
                do {
                    states[item.id] = try await api.read(repo: item, token: token)
                    errors[item.id] = nil
                } catch {
                    states[item.id] = nil
                    errors[item.id] = error.localizedDescription
                }
            }
        } catch { message = error.localizedDescription }
    }

    func toggle(_ repo: SavedRepo) async {
        guard !busy, entries.contains(repo), !locks.isLocked(repo.id),
              let current = states[repo.id], current.editable else { return }
        let target = current.visibility == "private" ? "public" : "private"
        busy = true
        message = nil
        defer { busy = false }
        do {
            let after = try await api.set(repo: repo, expected: current.visibility, target: target, token: token(),
                                          locked: locks.isLocked(repo.id))
            states[repo.id] = after
            errors[repo.id] = nil
            let scope = after.visibility == "public" ? "публичный" : "приватный"
            message = "\(repo.name): \(scope)."
        } catch {
            // Do not display stale information after an unconfirmed change.
            states[repo.id] = nil
            errors[repo.id] = error.localizedDescription
        }
    }
}
