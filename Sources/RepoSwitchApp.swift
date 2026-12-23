import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct RepoSwitchApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ReleaseKey: Hashable {
    let repositoryID: Int64
    let releaseID: Int64
}

enum RepositoryPanel: String, CaseIterable, Hashable {
    case actions = "Actions"
    case releases = "Releases"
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
        case loading, saving, finished(URL?), failed, empty

        var saving: Bool {
            if case .saving = self { return true }
            return false
        }

        var active: Bool {
            switch self {
            case .loading, .saving: return true
            default: return false
            }
        }
    }

    let id = UUID()
    let repo: SavedRepo
    let target: DownloadTarget
    var message: String
    var phase: Phase = .loading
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
    private var transfer: Task<Void, Never>?
    var downloadBusy: Bool { download?.phase.active == true || downloadChoice != nil }
    var savingFile: Bool { download?.phase.saving == true }

    func isDownloading(_ repo: SavedRepo, _ target: DownloadTarget) -> Bool {
        download?.repo == repo && download?.target == target && download?.phase.active == true
    }

    @Published private(set) var downloadDestination: DownloadDestination
    @Published private(set) var downloadFolderProblem: String?
    private let api = GitHub.live
    private let defaults = UserDefaults.standard
    private static let key = "favorite-repositories.v1"
    private static let locksKey = "repository-visibility-locks.v1"
    private static let folderKey = "download-destination-bookmark.v1"
    private static let confirmedKey = "github-token-expiration-confirmed.v1"
    private static let manualKey = "github-token-expiration-manual.v1"
    private var tokenVersion = UUID()
    private var checkingExpiration = false

    init() {
        entries = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([SavedRepo].self, from: $0) } ?? []
        locks = RepoLocks.restore(UserDefaults.standard.data(forKey: Self.locksKey))
        downloadDestination = DownloadDestination.restore(UserDefaults.standard.data(forKey: Self.folderKey))
        if downloadDestination == .invalidBookmark { downloadFolderProblem = RepoError.downloadFolderAccess.errorDescription }
        hasToken = (try? Vault.get()) != nil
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
        guard let value = try Vault.get() else { throw RepoError.token }
        return value
    }

    func saveToken(_ input: String, manualDate: Date?) throws {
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

    func selectDownloadFolder(_ url: URL) {
        guard !downloadBusy else { return }
        do {
            let folder = try SharedFolderAccess.select(url)
            defaults.set(try JSONEncoder().encode(folder), forKey: Self.folderKey)
            downloadDestination = .selected(folder)
            downloadFolderProblem = nil
        } catch { downloadFolderProblem = Self.downloadError(error) }
    }

    func resetDownloadFolder() {
        guard !downloadBusy else { return }
        defaults.removeObject(forKey: Self.folderKey)
        downloadDestination = .appFolder
        downloadFolderProblem = nil
    }

    func dismissDownload() {
        // Once the file provider is committing the write it cannot be cancelled.
        guard !savingFile else { return }
        transfer?.cancel()
        transfer = nil
        download = nil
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
                download?.message = "Подготовка · \(file.name)"
                try await Task.detached(priority: .utility) { try destination.validate() }.value
                guard download?.id == status.id else { return }
                downloadFolderProblem = nil
                download?.message = "Скачивается \(file.name) · \(file.displaySize)"
                let temporary = try await api.download(repo: repo, asset: file, token: key)
                defer { try? FileManager.default.removeItem(at: temporary) }
                guard download?.id == status.id else { return }
                guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
                    throw RepoError.downloadStorage
                }
                let folder = documents.appendingPathComponent("Downloads", isDirectory: true)
                download?.phase = .saving
                download?.message = "Сохраняем \(file.name)…"
                let saved = try await Task.detached(priority: .utility) {
                    try destination.save(temporary: temporary, name: file.name, appDirectory: folder)
                }.value
                guard download?.id == status.id else { return }
                download?.message = "Скачано · \(saved.url.lastPathComponent)\n\(saved.label)"
                download?.phase = .finished(saved.inAppFolder ? saved.url : nil)
            } catch {
                guard download?.id == status.id else { return }
                download?.message = Self.downloadError(error)
                download?.phase = .failed
                if let problem = error as? RepoError, case .downloadFolderAccess = problem {
                    downloadFolderProblem = Self.downloadError(error)
                }
            }
        }
    }

    private static func downloadError(_ error: Error) -> String {
        // Do not expose signed storage URLs from transport/decoding errors.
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

struct ContentView: View {
    @StateObject private var model = Repos()
    @State private var adding = false
    @State private var settings = false
    @State private var search = ""
    @State private var expanded: Set<Int64> = []
    @State private var panelSelections: [Int64: RepositoryPanel] = [:]
    @State private var expandedReleases: Set<ReleaseKey> = []
    @State private var draftToken = ""
    @State private var manualDateOn = false
    @State private var draftDate = Date()
    @State private var formError: String?
    @State private var unlockingRepo: SavedRepo?
    @State private var unlockConfirmation = false
    @State private var choosingDownloadFolder = false

    var body: some View {
        NavigationStack {
            List {
                if !model.hasToken {
                    Section {
                        Button { openSettings() } label: { Label("Подключить GitHub", systemImage: "key.fill") }
                    } footer: {
                        Text("Один раз добавьте токен. Коды 2FA приложение не запрашивает и не хранит.")
                    }
                }
                if model.hasToken {
                    Section {
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            expirationStatus(at: context.date)
                        }
                    }
                }
                Section("Репозитории") {
                    if model.entries.isEmpty {
                        Text("Добавьте репозитории, которыми хотите управлять.").foregroundStyle(.secondary)
                    }
                    ForEach(model.entries) { repo in
                        repositoryRow(repo)
                        .listRowBackground(rowBackground(model.states[repo.id]))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                expanded.remove(repo.id)
                                panelSelections[repo.id] = nil
                                expandedReleases = Set(expandedReleases.filter { $0.repositoryID != repo.id })
                                model.remove(repo)
                            } label: { Label("Убрать из списка", systemImage: "trash") }
                                .disabled(model.busy || (model.savingFile && model.download?.repo == repo))
                        }
                    }
                }
                if let message = model.message {
                    Section { Text(message).font(.footnote) }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let status = model.download {
                    TransferBar(status: status, dismiss: model.dismissDownload)
                }
            }
            .navigationTitle("RepoSwitch")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { openSettings() } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Подключение GitHub").disabled(model.busy)
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    if model.busy {
                        ProgressView().accessibilityLabel("Запрос к GitHub")
                    } else {
                        Button { Task { await refreshAll() } } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Обновить").disabled(!model.hasToken)
                    }
                    Button { search = ""; formError = nil; adding = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Добавить репозиторий").disabled(!model.hasToken || model.busy)
                }
            }
            .refreshable { await refreshAll() }
            .task { await refreshAll() }
            .sheet(isPresented: $adding) { addSheet }
            .onChange(of: model.hasToken) {
                if !$0 { expanded = []; expandedReleases = []; panelSelections = [:] }
            }
            .sheet(isPresented: $settings, onDismiss: { draftToken = "" }) { settingsSheet }
            .sheet(item: $model.downloadChoice) { choice in downloadSheet(choice) }
            .confirmationDialog("Снять замок?", isPresented: $unlockConfirmation, titleVisibility: .visible, presenting: unlockingRepo) { repo in
                Button("Снять замок") { model.unlock(repo, confirmed: true); unlockingRepo = nil }
                Button("Отмена", role: .cancel) { unlockingRepo = nil }
            } message: { repo in
                Text("После этого видимость \(repo.name) снова можно будет изменить одним нажатием.")
            }
        }
    }

    private func refreshAll() async {
        async let expiration: Void = model.refreshExpiration()
        await model.refresh()
        for repo in model.entries where expanded.contains(repo.id) {
            if panelSelections[repo.id] == .releases {
                await model.refreshReleases(repo, force: true)
            } else { await model.refreshRuns(repo, force: true) }
        }
        await expiration
    }

    private func expirationStatus(at now: Date) -> some View {
        let date = model.confirmedExpiration ?? model.manualExpiration
        let remaining = date.map { $0.timeIntervalSince(now) }
        let subtitle: String
        if model.tokenRejected {
            subtitle = "GitHub не принимает токен"
        } else if let date, let remaining {
            if remaining <= 0 {
                subtitle = "Срок истёк"
            } else if remaining >= 86_400 {
                subtitle = "Осталось \(Int(ceil(remaining / 86_400))) дн. · до \(date.formatted(date: .abbreviated, time: .omitted))"
            } else {
                subtitle = "Меньше суток · до \(date.formatted(date: .omitted, time: .shortened))"
            }
        } else {
            subtitle = "Дата не указана. Можно добавить в настройках."
        }
        let urgent = model.tokenRejected || (remaining.map { $0 < 7 * 86_400 } ?? false)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "key")
                .foregroundStyle(urgent ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Срок токена").font(.subheadline.weight(.semibold))
                Text(subtitle).font(.footnote).foregroundStyle(urgent ? Color.orange : Color.secondary)
                if date != nil, model.confirmedExpiration == nil, !model.tokenRejected {
                    Text("По указанной дате").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func repositoryRow(_ repo: SavedRepo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            repositoryHeader(repo)
            if expanded.contains(repo.id), model.hasToken {
                detailPanel(repo)
            }
        }
        .padding(.vertical, 8)
    }

    private func repositoryHeader(_ repo: SavedRepo) -> some View {
        let state = model.states[repo.id]
        let locked = model.locks.isLocked(repo.id)
        return VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if expanded.contains(repo.id) { expanded.remove(repo.id) }
                    else { expanded.insert(repo.id) }
                }
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: "book.closed").foregroundStyle(.secondary)
                    Text(repo.name).font(.headline).foregroundStyle(Color.accentColor)
                        .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: expanded.contains(repo.id) ? "chevron.down" : "chevron.right")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.hasToken)
            .accessibilityLabel((expanded.contains(repo.id) ? "Скрыть Actions и Releases " : "Показать Actions и Releases ") + repo.name)
            HStack(spacing: 6) {
                if let state {
                    status(state)
                } else if let problem = model.errors[repo.id] {
                    Text(problem).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Видимость не проверена").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button {
                    if locked {
                        unlockingRepo = repo
                        unlockConfirmation = true
                    } else { model.lock(repo) }
                } label: {
                    Image(systemName: locked ? "lock.fill" : "lock.open")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(locked ? Color.orange : Color.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.busy)
                .accessibilityLabel((locked ? "Снять замок с " : "Заблокировать видимость ") + repo.name)
                if let state, state.editable {
                    let isPublic = state.visibility == "public"
                    Button {
                        Task { await model.toggle(repo) }
                    } label: {
                        Text(isPublic ? "Сделать приватным" : "Сделать публичным")
                            .font(.subheadline.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minWidth: 86, minHeight: 44)
                            .foregroundStyle(.white)
                            .background(locked ? Color.gray : actionColor(isPublic), in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .opacity(model.busy || !model.hasToken ? 0.55 : 1)
                    .disabled(locked || model.busy || !model.hasToken)
                    .accessibilityLabel((locked ? "Видимость заблокирована: " : isPublic ? "Сделать приватным " : "Сделать публичным ") + repo.name)
                }
            }
        }
    }

    private func detailPanel(_ repo: SavedRepo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                ForEach(RepositoryPanel.allCases, id: \.self) { panel in
                    let selected = panel == (panelSelections[repo.id] ?? .actions)
                    Button {
                        panelSelections[repo.id] = panel
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: panel == .actions ? "play.circle" : "tag")
                            Text(panel.rawValue).fontWeight(selected ? .semibold : .regular)
                        }
                        .font(.subheadline)
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .contentShape(Rectangle())
                        .overlay(alignment: .bottom) {
                            if selected {
                                Capsule().fill(Color(red: 1, green: 0.49, blue: 0.36))
                                    .frame(height: 3).padding(.horizontal, 10)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            Divider()
            if panelSelections[repo.id] == .releases { releasesPanel(repo) }
            else { actionsPanel(repo) }

            if model.downloadFolderProblem != nil {
                Button("Выбрать папку загрузок заново") { openSettings() }
                    .buttonStyle(.plain)
                    .font(.footnote.weight(.medium)).foregroundStyle(Color.accentColor)
                    .padding(12)
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5))
    }

    private func actionsPanel(_ repo: SavedRepo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Последние 3 сборки").font(.subheadline.weight(.semibold))
                Spacer()
                if model.runLoading.contains(repo.id) { ProgressView().controlSize(.small) }
                Button {
                    Task { await model.refreshRuns(repo, force: true) }
                } label: { Image(systemName: "arrow.clockwise").frame(width: 44, height: 44) }
                .buttonStyle(.plain)
                .disabled(model.runLoading.contains(repo.id))
                .accessibilityLabel("Обновить сборки")
            }
            .padding(.horizontal, 12)
            if let error = model.runErrors[repo.id] {
                Text(error).font(.footnote).foregroundStyle(.red).padding(12)
            }
            if let runs = model.runs[repo.id] {
                if runs.isEmpty {
                    Text("Сборок пока нет").font(.footnote).foregroundStyle(.secondary).padding(12)
                } else {
                    if model.runErrors[repo.id] != nil {
                        Text("Последние доступные данные").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12)
                    }
                    ForEach(runs) { run in
                        Divider()
                        ActionRunRow(run: run, repository: repo,
                                     canDownload: !model.downloadBusy,
                                     downloading: model.isDownloading(repo, .run(run.id))) {
                            model.prepareDownloads(repo: repo, runID: run.id)
                        }
                    }
                }
            } else if model.runErrors[repo.id] == nil {
                Text("Загрузка сборок…").font(.footnote).foregroundStyle(.secondary).padding(12)
            }
        }
        .task {
            while !Task.isCancelled {
                await Task { await model.refreshRuns(repo) }.value
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { break }
            }
        }
    }

    private func releasesPanel(_ repo: SavedRepo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Последние 3 релиза").font(.subheadline.weight(.semibold))
                Spacer()
                if model.releaseLoading.contains(repo.id) { ProgressView().controlSize(.small) }
                Button {
                    Task { await model.refreshReleases(repo, force: true) }
                } label: { Image(systemName: "arrow.clockwise").frame(width: 44, height: 44) }
                .buttonStyle(.plain)
                .disabled(model.releaseLoading.contains(repo.id))
                .accessibilityLabel("Обновить релизы")
            }
            .padding(.horizontal, 12)
            if let error = model.releaseErrors[repo.id] {
                Text(error).font(.footnote).foregroundStyle(.red).padding(12)
            }
            if let feed = model.releases[repo.id] {
                if let warning = feed.latestWarning {
                    Text(warning).font(.caption).foregroundStyle(.orange).padding(.horizontal, 12).padding(.bottom, 8)
                }
                if feed.releases.isEmpty {
                    Text("Релизов пока нет").font(.footnote).foregroundStyle(.secondary).padding(12)
                } else {
                    if model.releaseErrors[repo.id] != nil {
                        Text("Последние доступные данные").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12)
                    }
                    ForEach(feed.releases) { release in
                        Divider()
                        releaseRow(repo, release: release)
                    }
                }
            } else if model.releaseErrors[repo.id] == nil {
                Text("Загрузка релизов…").font(.footnote).foregroundStyle(.secondary).padding(12)
            }
        }
        .task {
            while !Task.isCancelled {
                await Task { await model.refreshReleases(repo) }.value
                do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { break }
            }
        }
    }

    private func releaseRow(_ repo: SavedRepo, release: ReleaseSummary) -> some View {
        let key = ReleaseKey(repositoryID: repo.id, releaseID: release.id)
        let isExpanded = expandedReleases.contains(key)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if isExpanded { expandedReleases.remove(key) }
                        else { expandedReleases.insert(key) }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(release.title)
                            .font(.headline).foregroundStyle(Color.accentColor)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 6) {
                            if !release.tag.isEmpty {
                                Label(release.tag, systemImage: "tag")
                                    .font(.caption.monospaced()).lineLimit(1)
                                    .truncationMode(.middle).foregroundStyle(.secondary)
                            }
                            if release.latest { releaseBadge("Latest", color: .green) }
                            if release.prerelease { releaseBadge("Pre-release", color: .orange) }
                            if release.draft { releaseBadge("Draft", color: .secondary) }
                        }
                        if let date = release.date {
                            Text((release.published ? "Опубликован " : "Создан ") +
                                  date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        HStack(spacing: 7) {
                            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption.weight(.semibold)).frame(width: 12)
                            Text("Файлы").font(.subheadline.weight(.semibold))
                            if let files = model.releaseFiles[key] {
                                Text("\(files.count)").font(.caption.monospacedDigit())
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                            if model.releaseFileLoading.contains(key) { ProgressView().controlSize(.small) }
                        }
                        .padding(.top, 3)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isExpanded ? "Файлы показаны" : "Файлы скрыты")
                if let link = release.link(repo: repo) {
                    Link(destination: link) {
                        Image(systemName: "arrow.up.right.square").frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Открыть на GitHub · \(release.title)")
                }
            }
            if isExpanded {
                releaseFileList(repo, release: release, key: key)
                    .onAppear {
                        if release.files == nil {
                            Task { await model.refreshReleaseFiles(repo, release: release) }
                        }
                    }
                    .onChange(of: model.releaseRefreshed[repo.id]) { _ in
                        if release.files == nil {
                            Task { await model.refreshReleaseFiles(repo, release: release, force: true) }
                        }
                    }
            }
        }
        .padding(12)
    }

    private func releaseBadge(_ label: String, color: Color) -> some View {
        Text(label).font(.caption2.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .overlay(Capsule().strokeBorder(color.opacity(0.75), lineWidth: 1))
    }

    private func releaseFileList(_ repo: SavedRepo, release: ReleaseSummary, key: ReleaseKey) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = model.releaseFileErrors[key] {
                Text(error).font(.footnote).foregroundStyle(.red).padding(10)
                Button("Повторить") {
                    Task { await model.refreshReleaseFiles(repo, release: release, force: true) }
                }
                .buttonStyle(.borderless).padding(10)
            } else if let files = model.releaseFiles[key] {
                if files.isEmpty {
                    Text("В этом релизе нет прикреплённых файлов.")
                        .font(.footnote).foregroundStyle(.secondary).padding(12)
                }
                ForEach(files) { asset in
                    if asset.id != files.first?.id { Divider() }
                    let active = model.isDownloading(repo, .asset(asset.id))
                    Button {
                        model.downloadReleaseAsset(asset, repo: repo, release: release)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "shippingbox").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(asset.name).font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color.accentColor).fixedSize(horizontal: false, vertical: true)
                                Text(asset.displaySize).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            if active { ProgressView().controlSize(.small) }
                            else { Image(systemName: "arrow.down.to.line").foregroundStyle(Color.accentColor) }
                        }
                        .frame(minHeight: 44)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(model.downloadBusy)
                    .opacity(model.downloadBusy && !active ? 0.45 : 1)
                    .accessibilityLabel("Скачать \(asset.name), \(asset.displaySize)")
                }
            } else {
                Text("Загрузка файлов…").font(.footnote).foregroundStyle(.secondary).padding(12)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color(uiColor: .separator), lineWidth: 0.5))
    }

    private func downloadSheet(_ choice: DownloadChoice) -> some View {
        NavigationStack {
            List {
                ForEach(choice.assets) { asset in
                    Button {
                        model.chooseDownload(asset, from: choice)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(asset.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                Text([asset.label ?? "", asset.displaySize].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                        }
                        .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Скачать файл")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { model.downloadChoice = nil }
                }
            }
        }
    }

    private func actionColor(_ isPublic: Bool) -> Color {
        isPublic ? Color(red: 0.66, green: 0.15, blue: 0.22) : Color(red: 0.07, green: 0.43, blue: 0.30)
    }

    private func rowBackground(_ repo: GitHubRepo?) -> Color {
        guard let repo, repo.supported else { return Color(uiColor: .secondarySystemGroupedBackground) }
        return (repo.visibility == "public" ? Color.green : Color.red).opacity(0.16)
    }

    private func status(_ repo: GitHubRepo) -> some View {
        Label(repo.visibility == "public" ? "Публичный" : repo.visibility == "private" ? "Приватный" : "Внутренний",
              systemImage: repo.visibility == "public" ? "globe" : "lock.fill")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private func openSettings() {
        draftToken = ""
        manualDateOn = model.manualExpiration != nil
        draftDate = model.manualExpiration ?? Date()
        formError = nil
        settings = true
    }

    private var addSheet: some View {
        NavigationStack {
            List {
                if model.availableLoading && model.available == nil {
                    HStack { Spacer(); ProgressView("Получаем доступные репозитории…"); Spacer() }
                } else if let problem = model.availableError {
                    Section {
                        Text(problem).foregroundStyle(.secondary)
                        Button("Повторить") { Task { await model.loadAvailable() } }
                    }
                } else if let available = model.available {
                    let candidates = available.filter {
                        search.isEmpty || $0.full_name.localizedCaseInsensitiveContains(search)
                    }
                    if candidates.isEmpty {
                        Text(search.isEmpty ? "Нет доступных репозиториев. Проверьте выбранные репозитории и право Administration: Read and write." : "Ничего не найдено.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(candidates) { repo in
                        let alreadyAdded = model.entries.contains { $0.id == repo.id }
                        Button {
                            Task {
                                formError = nil
                                do { try await model.add(repo); adding = false }
                                catch { formError = error.localizedDescription }
                            }
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(repo.full_name).font(.headline).foregroundStyle(.primary)
                                    status(repo)
                                }
                                Spacer()
                                Image(systemName: alreadyAdded ? "checkmark.circle.fill" : "plus.circle")
                                    .foregroundStyle(alreadyAdded ? Color.secondary : Color.accentColor)
                                    .accessibilityLabel(alreadyAdded ? "Уже добавлен" : "Добавить")
                            }
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .disabled(alreadyAdded || model.busy || model.availableLoading)
                    }
                }
                if let formError { Text(formError).foregroundStyle(.red) }
                Section {
                    Text("Показаны репозитории с подтверждённым административным доступом токена. Добавление не меняет видимость, а кнопка «Сделать публичным» делает репозиторий публичным сразу.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .searchable(text: $search, prompt: "Поиск репозитория")
            .navigationTitle("Добавить репозиторий")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(model.busy)
            .refreshable { await model.loadAvailable() }
            .task { await model.loadAvailable() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { adding = false }.disabled(model.busy) }
                ToolbarItem(placement: .confirmationAction) {
                    if model.availableLoading || model.busy { ProgressView().controlSize(.small) }
                    else { Button { Task { await model.loadAvailable() } } label: { Image(systemName: "arrow.clockwise") }.accessibilityLabel("Обновить список") }
                }
            }
        }
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("Папка загрузок") {
                    Text(model.downloadDestination.label).font(.subheadline)
                    if let problem = model.downloadFolderProblem {
                        Text(problem).font(.footnote).foregroundStyle(.red)
                    }
                    Button {
                        choosingDownloadFolder = true
                    } label: { Label("Выбрать папку в Файлах", systemImage: "folder") }
                    .disabled(model.downloadBusy)
                    if model.downloadDestination.isShared {
                        Button("Вернуть папку RepoSwitch") { model.resetDownloadFolder() }
                            .disabled(model.downloadBusy)
                    }
                    Text("Выберите общую папку «Загрузки» на iPhone или в iCloud Drive. Следующие файлы будут сохраняться туда автоматически. При потере доступа приложение попросит выбрать папку заново.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Доступ к GitHub") {
                    if model.hasToken { Label("Токен хранится на этом iPhone", systemImage: "checkmark.shield") }
                    SecureField("github_pat_…", text: $draftToken)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Link(destination: URL(string: "https://github.com/settings/personal-access-tokens/new")!) {
                        Label("Создать токен на GitHub", systemImage: "safari")
                    }
                    Text("Выберите только нужные репозитории и права Administration: Read and write, Actions: Read-only (для сборок и файлов) и Contents: Read-only (для Releases). Токен хранится в Связке ключей; пароль и коды 2FA приложению не нужны.")
                        .font(.footnote)
                    Toggle("Указать дату вручную", isOn: $manualDateOn)
                    if manualDateOn {
                        DatePicker("Действует до", selection: $draftDate, displayedComponents: .date)
                    }
                    if let formError { Text(formError).foregroundStyle(.red) }
                    if model.hasToken {
                        Button("Удалить токен с iPhone", role: .destructive) { model.removeToken(); draftToken = ""; settings = false }
                            .disabled(model.savingFile || model.busy)
                    }
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $choosingDownloadFolder) {
                DownloadFolderPicker { url in
                    if let url { model.selectDownloadFolder(url) }
                    choosingDownloadFolder = false
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { settings = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        do {
                            let manual = manualDateOn ? draftDate : nil
                            if draftToken.isEmpty {
                                model.updateManualExpiration(manual)
                            } else {
                                try model.saveToken(draftToken, manualDate: manual)
                            }
                            draftToken = ""
                            settings = false
                            Task { await refreshAll() }
                        } catch { formError = error.localizedDescription }
                    }.disabled(model.savingFile || model.busy || (draftToken.isEmpty && !model.hasToken))
                }
            }
        }
    }
}


/// Open a directory in place so the system grants the real security-scoped
/// URL. Using asCopy:true would copy instead of grant persistent access.
private struct DownloadFolderPicker: UIViewControllerRepresentable {
    let finish: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: (URL?) -> Void
        init(finish: @escaping (URL?) -> Void) { self.finish = finish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls.first)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
    }
}

private struct ActionRunRow: View {
    let run: GitHubRun
    let repository: SavedRepo
    let canDownload: Bool
    let downloading: Bool
    let download: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if let url = run.link(repo: repository) {
                    Link(destination: url) { content }
                        .buttonStyle(.plain)
                } else { content }
            }
            Button(action: download) {
                Group {
                    if downloading { ProgressView().controlSize(.small) }
                    else {
                        Image(systemName: "square.and.arrow.down")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canDownload)
            .opacity(canDownload || downloading ? 1 : 0.45)
            .accessibilityLabel("Скачать файлы сборки " + run.title)
            .padding(.trailing, 4)
        }
    }

    private var color: Color {
        switch run.state {
        case .success: return .green
        case .failure, .timedOut: return .red
        case .queued, .running, .actionRequired: return .orange
        default: return .secondary
        }
    }

    private var icon: String {
        switch run.state {
        case .success: return "checkmark.circle.fill"
        case .failure: return "xmark.circle.fill"
        case .timedOut: return "clock.badge.xmark"
        case .cancelled: return "slash.circle"
        case .queued: return "clock"
        case .running: return "circle.dotted"
        case .actionRequired: return "exclamationmark.circle.fill"
        case .skipped: return "arrow.right.circle"
        case .neutral: return "minus.circle"
        case .unknown: return "questionmark.circle"
        }
    }

    private var content: some View {
        HStack(alignment: .top, spacing: 9) {
            Group {
                if run.state == .running { ProgressView().tint(color) }
                else { Image(systemName: icon).foregroundStyle(color) }
            }
            .frame(width: 20, height: 20)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(run.title).font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary).lineLimit(2)
                HStack(spacing: 5) {
                    if let name = run.name, name != run.title { Text(name).lineLimit(1) }
                    if let number = run.run_number { Text("#\(number)") }
                    if let attempt = run.run_attempt, attempt > 1 { Text("· попытка \(attempt)") }
                }
                .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text(run.state.title).font(.caption.weight(.medium)).foregroundStyle(color)
                    if let branch = run.head_branch {
                        Text(branch).font(.caption2.monospaced()).lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .foregroundStyle(Color.accentColor)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                    }
                }
                Label("\(run.startLabel): \(run.start?.formatted(date: .abbreviated, time: .standard) ?? "—")", systemImage: "calendar")
                    .font(.caption2).foregroundStyle(.secondary)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Label(run.duration(at: context.date), systemImage: "stopwatch")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.up.right").font(.caption2).foregroundStyle(.secondary)
        }
        .padding(12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct TransferBar: View {
    let status: DownloadStatus
    let dismiss: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 10) {
                Group {
                    switch status.phase {
                    case .loading, .saving: ProgressView()
                    case .finished: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    case .empty: Image(systemName: "info.circle").foregroundStyle(.secondary)
                    }
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(status.repo.name).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Text(status.message).font(.footnote.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                if case .finished(let file) = status.phase, let file {
                    ShareLink(item: file) {
                        Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Поделиться файлом")
                }
                if !status.phase.saving {
                    Button(action: dismiss) {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(status.phase.active ? "Отменить скачивание" : "Скрыть сообщение")
                }
            }
            .padding(.leading, 16).padding(.trailing, 6).padding(.vertical, 10)
        }
        .background(.regularMaterial)
    }
}
