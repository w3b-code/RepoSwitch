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
    @Published var message: String?
    private let api = GitHub.live
    private let defaults = UserDefaults.standard
    private static let key = "favorite-repositories.v1"

    init() {
        entries = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([SavedRepo].self, from: $0) } ?? []
        hasToken = (try? Vault.get()) != nil
    }

    private func persist() throws {
        defaults.set(try JSONEncoder().encode(entries), forKey: Self.key)
    }

    private func token() throws -> String {
        guard let value = try Vault.get() else { throw RepoError.token }
        return value
    }

    func saveToken(_ input: String) throws {
        try Vault.save(input)
        hasToken = true
        states = [:]
        errors = [:]
        message = nil
    }

    func removeToken() {
        do {
            try Vault.remove()
            hasToken = false
            states = [:]
            errors = [:]
            message = nil
        } catch { message = error.localizedDescription }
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
    @State private var formError: String?
    @Environment(\.scenePhase) private var phase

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
                Section("Репозитории") {
                    if model.entries.isEmpty {
                        Text("Добавьте репозитории, которыми хотите управлять.").foregroundStyle(.secondary)
                    }
                    ForEach(model.entries) { repo in
                        VStack(alignment: .leading, spacing: 9) {
                            Text(repo.name).font(.headline).textSelection(.enabled)
                            if let state = model.states[repo.id] {
                                status(state)
                                if state.editable {
                                    Button {
                                        Task { await model.toggle(repo) }
                                    } label: {
                                        Label(state.visibility == "private" ? "Сделать публичным" : "Сделать приватным",
                                              systemImage: state.visibility == "private" ? "lock.open" : "lock")
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                    .buttonStyle(.bordered)
                                    .tint(state.visibility == "private" ? .orange : .blue)
                                    .disabled(model.busy || !model.hasToken)
                                    .accessibilityLabel((state.visibility == "private" ? "Сделать публичным " : "Сделать приватным ") + repo.name)
                                }
                            } else if let problem = model.errors[repo.id] {
                                Text(problem).font(.footnote).foregroundStyle(.secondary)
                            } else {
                                Text("Видимость не проверена").font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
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
                        Button { Task { await model.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Обновить").disabled(!model.hasToken)
                    }
                    Button { value = ""; formError = nil; adding = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Добавить репозиторий").disabled(!model.hasToken || model.busy)
                }
            }
            .refreshable { await model.refresh() }
            .task { await model.refresh() }
            .onChange(of: phase) { phase in
                if phase == .active { Task { await model.refresh() } }
            }
            .sheet(isPresented: $adding) { addSheet }
            .sheet(isPresented: $settings, onDismiss: { draftToken = "" }) { settingsSheet }
        }
    }

    private func status(_ repo: GitHubRepo) -> some View {
        Label(repo.visibility == "public" ? "Публичный" : repo.visibility == "private" ? "Приватный" : "Внутренний",
              systemImage: repo.visibility == "public" ? "globe" : "lock.fill")
            .font(.subheadline)
            .foregroundStyle(repo.visibility == "public" ? Color.orange : Color.secondary)
    }

    private func openSettings() {
        draftToken = ""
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
                            try model.saveToken(draftToken)
                            draftToken = ""
                            settings = false
                            Task { await model.refresh() }
                        } catch { formError = error.localizedDescription }
                    }.disabled(draftToken.isEmpty)
                }
            }
        }
    }
}
