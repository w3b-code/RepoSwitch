import SwiftUI

@main
struct RepoSwitchApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

@MainActor
final class Repos: ObservableObject {
    @Published var entries: [SavedRepo]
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
    private let api = GitHub.live
    private let defaults = UserDefaults.standard
    private static let key = "favorite-repositories.v1"
    private static let confirmedKey = "github-token-expiration-confirmed.v1"
    private static let manualKey = "github-token-expiration-manual.v1"
    private var tokenVersion = UUID()
    private var checkingExpiration = false

    init() {
        entries = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([SavedRepo].self, from: $0) } ?? []
        hasToken = (try? Vault.get()) != nil
        if hasToken {
            confirmedExpiration = defaults.object(forKey: Self.confirmedKey) as? Date
            manualExpiration = defaults.object(forKey: Self.manualKey) as? Date
        }
    }

    private func persist() throws {
        defaults.set(try JSONEncoder().encode(entries), forKey: Self.key)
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
        guard !busy else { return }
        entries.removeAll { $0.id == repo.id }
        states[repo.id] = nil
        errors[repo.id] = nil
        runs[repo.id] = nil
        runErrors[repo.id] = nil
        runRefreshed[repo.id] = nil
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
        guard !busy, let current = states[repo.id], current.editable else { return }
        let target = current.visibility == "private" ? "public" : "private"
        busy = true
        message = nil
        defer { busy = false }
        do {
            let after = try await api.set(repo: repo, expected: current.visibility, target: target, token: token())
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
    @State private var draftToken = ""
    @State private var manualDateOn = false
    @State private var draftDate = Date()
    @State private var formError: String?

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
                            Button(role: .destructive) { expanded.remove(repo.id); model.remove(repo) } label: { Label("Убрать из списка", systemImage: "trash") }
                                .disabled(model.busy)
                        }
                    }
                }
                if let message = model.message {
                    Section { Text(message).font(.footnote) }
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
            .onChange(of: model.hasToken) { if !$0 { expanded = [] } }
            .sheet(isPresented: $settings, onDismiss: { draftToken = "" }) { settingsSheet }
        }
    }

    private func refreshAll() async {
        async let expiration: Void = model.refreshExpiration()
        await model.refresh()
        for repo in model.entries where expanded.contains(repo.id) { await model.refreshRuns(repo, force: true) }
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
                actionsPanel(repo)
            }
        }
        .padding(.vertical, 8)
    }

    private func repositoryHeader(_ repo: SavedRepo) -> some View {
        let state = model.states[repo.id]
        return HStack(alignment: .top, spacing: 9) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if expanded.contains(repo.id) { expanded.remove(repo.id) }
                    else { expanded.insert(repo.id) }
                }
            } label: {
                Image(systemName: expanded.contains(repo.id) ? "chevron.down" : "chevron.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!model.hasToken)
            .accessibilityLabel((expanded.contains(repo.id) ? "Скрыть сборки " : "Показать последние три сборки ") + repo.name)
            VStack(alignment: .leading, spacing: 5) {
                Text(repo.name)
                    .font(.headline)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let state {
                    status(state)
                } else if let problem = model.errors[repo.id] {
                    Text(problem).font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Видимость не проверена").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let state, state.editable {
                let isPublic = state.visibility == "public"
                Button {
                    Task { await model.toggle(repo) }
                } label: {
                    Text(isPublic ? "Закрыть" : "Открыть")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(minWidth: 112, minHeight: 44)
                        .foregroundStyle(.white)
                        .background(actionColor(isPublic), in: RoundedRectangle(cornerRadius: 8))
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .opacity(model.busy || !model.hasToken ? 0.55 : 1)
                .disabled(model.busy || !model.hasToken)
                .accessibilityLabel((isPublic ? "Сделать приватным " : "Сделать публичным ") + repo.name)
            }
        }
    }

    private func actionsPanel(_ repo: SavedRepo) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Actions · Последние 3").font(.subheadline.weight(.semibold))
                Spacer()
                if model.runLoading.contains(repo.id) { ProgressView().controlSize(.small) }
                Button {
                    Task { await model.refreshRuns(repo, force: true) }
                } label: { Image(systemName: "arrow.clockwise").frame(width: 36, height: 36) }
                .buttonStyle(.plain)
                .disabled(model.runLoading.contains(repo.id))
                .accessibilityLabel("Обновить сборки")
            }
            .padding(.horizontal, 12)
            if let error = model.runErrors[repo.id] {
                Text(error).font(.footnote).foregroundStyle(.secondary).padding(12)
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
                        ActionRunRow(run: run, repository: repo)
                    }
                }
            } else if model.runErrors[repo.id] == nil {
                Text("Загрузка сборок…").font(.footnote).foregroundStyle(.secondary).padding(12)
            }
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5))
        .task {
            while !Task.isCancelled {
                await model.refreshRuns(repo)
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { break }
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
                    Text("Показаны репозитории с подтверждённым административным доступом токена. Добавление не меняет видимость, а кнопка «Открыть» делает репозиторий публичным сразу.")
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
                Section("Доступ к GitHub") {
                    if model.hasToken { Label("Токен хранится на этом iPhone", systemImage: "checkmark.shield") }
                    SecureField("github_pat_…", text: $draftToken)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Link(destination: URL(string: "https://github.com/settings/personal-access-tokens/new")!) {
                        Label("Создать токен на GitHub", systemImage: "safari")
                    }
                    Text("Выберите только нужные репозитории и права Administration: Read and write и Actions: Read-only (для истории сборок). Токен хранится в Связке ключей; пароль и коды 2FA приложению не нужны.")
                        .font(.footnote)
                    Toggle("Указать дату вручную", isOn: $manualDateOn)
                    if manualDateOn {
                        DatePicker("Действует до", selection: $draftDate, displayedComponents: .date)
                    }
                    if let formError { Text(formError).foregroundStyle(.red) }
                    if model.hasToken {
                        Button("Удалить токен с iPhone", role: .destructive) { model.removeToken(); draftToken = ""; settings = false }
                    }
                }
            }
            .navigationTitle("Настройки")
            .navigationBarTitleDisplayMode(.inline)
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
                    }.disabled(draftToken.isEmpty && !model.hasToken)
                }
            }
        }
    }
}


private struct ActionRunRow: View {
    let run: GitHubRun
    let repository: SavedRepo

    var body: some View {
        if let url = run.link(repo: repository) {
            Link(destination: url) { content }
                .buttonStyle(.plain)
        } else { content }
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
