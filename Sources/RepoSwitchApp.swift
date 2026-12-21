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
        do { try persist() } catch { message = error.localizedDescription }
    }

    func add(_ input: String) async throws {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let repo = try await api.read(name: input, token: token())
        guard !entries.contains(where: { $0.id == repo.id }) else { throw RepoError.duplicate }
        entries.append(repo.saved)
        try persist()
        states[repo.id] = repo
        message = nil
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
    @State private var value = ""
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
                            Button(role: .destructive) { model.remove(repo) } label: { Label("Убрать из списка", systemImage: "trash") }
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
                    Button { value = ""; formError = nil; adding = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Добавить репозиторий").disabled(!model.hasToken || model.busy)
                }
            }
            .refreshable { await refreshAll() }
            .task { await refreshAll() }
            .sheet(isPresented: $adding) { addSheet }
            .sheet(isPresented: $settings, onDismiss: { draftToken = "" }) { settingsSheet }
        }
    }

    private func refreshAll() async {
        async let expiration: Void = model.refreshExpiration()
        await model.refresh()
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
        let state = model.states[repo.id]
        return HStack(alignment: .top, spacing: 14) {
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
        .padding(.vertical, 8)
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
            Form {
                TextField("owner/repo или ссылка GitHub", text: $value)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                Text("Кнопка «Сделать публичным» действует сразу. Исходники, история и логи Actions могут стать доступны всем.").font(.footnote)
                if let formError { Text(formError).foregroundStyle(.red) }
            }
            .navigationTitle("Добавить репозиторий")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(model.busy)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { adding = false }.disabled(model.busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") {
                        Task {
                            formError = nil
                            do { try await model.add(value); adding = false }
                            catch { formError = error.localizedDescription }
                        }
                    }.disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.busy)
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
                    Text("Выберите только нужные репозитории и право Administration: Read and write. Токен хранится в Связке ключей; пароль и коды 2FA приложению не нужны.")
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
