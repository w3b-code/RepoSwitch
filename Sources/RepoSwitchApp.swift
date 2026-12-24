import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct RepoSwitchApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

enum RepositoryPanel: String, CaseIterable, Hashable {
    case actions = "Actions"
    case releases = "Releases"
}

struct ContentView: View {
    @StateObject private var model = Repos.forAppLaunch()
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
    @StateObject private var files = FilesPresenter()
    @State private var probeExpanded = false
    @State private var probeBusy = false
    @State private var probeStatus = ""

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
                    TransferBar(status: status, dismiss: cancelTransfer)
                }
            }
            .navigationTitle("RepoSwitch")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button { openSettings() } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Подключение GitHub").accessibilityIdentifier("settings").disabled(model.busy)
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
            .navigationDestination(isPresented: $settings) { settingsView }
            .onChange(of: settings) { visible in
                if !visible { draftToken = "" }
            }
            .sheet(item: $model.downloadChoice) { choice in downloadSheet(choice) }
            .confirmationDialog("Снять замок?", isPresented: $unlockConfirmation, titleVisibility: .visible, presenting: unlockingRepo) { repo in
                Button("Снять замок") { model.unlock(repo, confirmed: true); unlockingRepo = nil }
                Button("Отмена", role: .cancel) { unlockingRepo = nil }
            } message: { repo in
                Text("После этого видимость \(repo.name) снова можно будет изменить одним нажатием.")
            }
        }
        .background(FilesAnchor(presenter: files))
        .task(id: model.pendingFolderID) {
            guard let id = model.pendingFolderID, model.takeFolderRequest(id: id) else { return }
            files.chooseFolder(forDownload: true) { [weak model] result in
                model?.receivedDownloadFolder(id: id, result: result)
            }
        }
    }

    private func cancelTransfer() {
        if model.pendingFolderID != nil {
            files.cancelSelection()
            model.cancelFolderRequest()
        } else {
            model.dismissDownload()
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
            .accessibilityIdentifier("expand-\(repo.id)")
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
                .accessibilityIdentifier("release-\(release.id)")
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
                    .accessibilityIdentifier("asset-\(asset.assetID)")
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

    private var folderSettings: some View {
        Section("Сохранение файлов") {
            Picker("Место сохранения", selection: Binding(
                get: { model.downloadDestination == .askEveryTime },
                set: { ask in
                    if ask { model.useBuiltInDestination(.askEveryTime) }
                    else { model.useFixedDestination() }
                })) {
                Text("В папку").tag(false)
                Text("Спрашивать каждый раз").tag(true)
            }
            .pickerStyle(.segmented)
            .disabled(model.downloadBusy || files.presenting || probeBusy)
            if model.downloadDestination != .askEveryTime {
                Button {
                    guard let id = model.beginFixedFolderSelection() else { return }
                    files.chooseFolder { [weak model] result in
                        model?.receivedFolder(id: id, result: result)
                    }
                } label: {
                    HStack {
                        Image(systemName: "folder").foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Папка загрузок").font(.caption).foregroundStyle(.secondary)
                            Text(model.downloadDestination.label).foregroundStyle(.primary)
                                .accessibilityIdentifier("destination")
                        }
                        Spacer()
                        if model.checkingFolder { ProgressView() }
                        else { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary) }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("pickFolder")
                .accessibilityLabel("Папка загрузок")
                .accessibilityValue(model.downloadDestination.label)
                .disabled(model.downloadBusy || files.presenting || probeBusy)
                // Normally Files closes itself. Keep an escape hatch if an
                // external provider returns to Settings without a callback.
                if model.checkingFolder && files.presenting {
                    Button("Отменить выбор", role: .cancel) { files.cancelSelection() }
                        .accessibilityIdentifier("cancelFixedFolder")
                }
            } else {
                Text("Перед скачиванием выберите папку в «Файлах» и нажмите «Открыть». Файл сразу сохранится туда.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if model.downloadDestination != .appFolder {
                Button("Использовать «Загрузки RepoSwitch»") {
                    model.useBuiltInDestination(.appFolder)
                }
                .accessibilityIdentifier("localDownloadsFallback")
                .disabled(model.downloadBusy || files.presenting || probeBusy)
            } else {
                Text("Файлы → На iPhone → RepoSwitch → Downloads. Не требует системного выбора папки.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let error = model.selectionError ?? model.downloadFolderProblem {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }

    private func runFilesProbe(export: Bool) {
        guard !probeBusy, !model.downloadBusy, !files.presenting else { return }
        let title = export ? "Сохранить" : "Открыть"
        var filename = "RepoSwitch-\(export ? "Save" : "Open")-\(UUID().uuidString.prefix(8)).txt"
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-downloadFixture") {
            filename = export ? "RepoSwitchNativeSaveProbe.txt" : "RepoSwitchNativeOpenProbe.txt"
        }
        #endif
        let probe: FilesDiagnosticProbe
        do { probe = try FilesDiagnosticProbe(filename: filename) }
        catch {
            probeStatus = "\(title): не удалось создать локальный тестовый файл."
            return
        }
        probeBusy = true
        probeStatus = "\(title): ожидается результат системного окна (до 4 мин)."
        let completion: (Result<URL, Error>) -> Void = { result in
            let url: URL
            do { url = try result.get() }
            catch {
                probe.cleanup()
                probeBusy = false
                if (error as? CocoaError)?.code == .userCancelled {
                    probeStatus = export ? "Сохранить: отмена без подтверждения. Проверьте, не создан ли тестовый TXT." : "Открыть: отмена, результат выбора не получен."
                } else if error is FilesPickerFailure {
                    probeStatus = "\(title): «Файлы» не вернули результат. При сохранении проверьте, не создан ли тестовый TXT."
                } else {
                    probeStatus = "\(title): не удалось получить результат системного окна."
                }
                return
            }
            probeStatus = "\(title): системная кнопка подтвердила выбор. Проверяем байты…"
            if export {
                // Capture the grant while the native delegate is still active.
                guard url.startAccessingSecurityScopedResource() else {
                    // The native exporter may grant write-only access. Do
                    // not coordinate a read on an ungranted remote URL.
                    probe.cleanup()
                    probeBusy = false
                    probeStatus = "Сохранить: системное подтверждение есть, но содержимое проверить не удалось."
                    return
                }
                Task {
                    defer {
                        url.stopAccessingSecurityScopedResource()
                        probe.cleanup()
                        probeBusy = false
                    }
                    do {
                        try await Task.detached(priority: .utility) { try probe.verifyExport(url) }.value
                        probeStatus = "Сохранить: подтверждено и проверены байты."
                    } catch {
                        probeStatus = "Сохранить: системное подтверждение есть, но содержимое проверить не удалось."
                    }
                }
            } else {
                let folder: PickedDownloadFolder
                do { folder = try PickedDownloadFolder(url: url, access: .live) }
                catch {
                    probe.cleanup()
                    probeBusy = false
                    probeStatus = "Открыть: кнопка сработала, но нет разрешения на папку."
                    return
                }
                Task {
                    defer {
                        folder.close()
                        probe.cleanup()
                        probeBusy = false
                    }
                    do {
                        try await Task.detached(priority: .utility) { try probe.verifyFolder(folder) }.value
                        probeStatus = "Открыть: подтверждено, запись и чтение прошли."
                    } catch let error as FolderFailure {
                        probeStatus = "Открыть: кнопка сработала. " + (error.errorDescription ?? "Ошибка доступа.")
                    } catch is FilesDiagnosticProbe.Failure {
                        probeStatus = "Открыть: кнопка сработала, но содержимое проверить не удалось."
                    } catch {
                        probeStatus = "Открыть: кнопка сработала, но папка недоступна для записи или чтения."
                    }
                }
            }
        }
        if export { files.exportDiagnostic(probe.source, completion: completion) }
        else { files.chooseFolder(diagnostic: true, completion: completion) }
    }

    private var settingsView: some View {
        Form {
            folderSettings
            Section {
                Button {
                    withAnimation { probeExpanded.toggle() }
                } label: {
                    HStack {
                        Text("Диагностика «Файлов»")
                        Spacer()
                        Image(systemName: probeExpanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("filesDiagnostic")
                .disabled(probeBusy)
                if probeExpanded {
                    Text("Проверяет системные кнопки отдельно от GitHub. Выбор папки или сохранение создаст один маленький тестовый TXT; его можно удалить. Настройки загрузок не меняются.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Проверить «Открыть»") { runFilesProbe(export: false) }
                        .accessibilityIdentifier("probeOpen")
                        .disabled(probeBusy || model.downloadBusy || files.presenting)
                    Button("Проверить «Сохранить»") { runFilesProbe(export: true) }
                        .accessibilityIdentifier("probeSave")
                        .disabled(probeBusy || model.downloadBusy || files.presenting)
                    if probeBusy && files.presenting {
                        Button("Прервать проверку", role: .cancel) { files.cancelSelection() }
                    }
                    if !probeStatus.isEmpty {
                        Text(probeStatus).font(.footnote)
                            .accessibilityIdentifier("filesProbeStatus")
                            .textSelection(.enabled)
                    }
                }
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
        .toolbar {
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
                    case .loading, .saving, .choosingFolder:
                        if status.progress == nil { ProgressView() }
                        else { Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor) }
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
                        .lineLimit(status.progress == nil ? nil : 2).truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    if let progress = status.progress {
                        ProgressView(value: progress.fraction).progressViewStyle(.linear)
                            .padding(.vertical, 3)
                        HStack {
                            Text(progress.amount).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            if let fraction = progress.fraction {
                                Text("\(Int(fraction * 100))%").fontWeight(.semibold)
                            }
                        }
                        .font(.caption.monospacedDigit())
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("transferMessage")
                if case .finished(let file) = status.phase, let file {
                    ShareLink(item: file) {
                        Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("Поделиться файлом")
                }
                if case .choosingFolder = status.phase {
                    Button(action: dismiss) {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Отменить выбор папки")
                    .accessibilityIdentifier("cancelPendingFolder")
                } else if !status.phase.saving {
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


extension Repos {
    @MainActor static func forAppLaunch() -> Repos {
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-downloadFixture") {
            // No token, network request or test repository is used on a device.
            let api = GitHub(transport: { request in
                guard let url = request.url else { throw RepoError.unclear }
                let body: String
                switch url.path {
                case "/user": body = "{}"
                case "/repos/fixture/demo": body = #"{"id":7,"full_name":"fixture/demo","visibility":"private","archived":false}"#
                case "/repos/fixture/demo/actions/runs": body = #"{"workflow_runs":[]}"#
                case "/repos/fixture/demo/releases": body = #"[{"id":55,"tag_name":"v1","name":"Fixture","draft":false,"prerelease":false,"assets":[{"id":12,"name":"RepoSwitchSaveTest.txt","size":5,"state":"uploaded","content_type":"text/plain"},{"id":13,"name":"RepoSwitchCancelTest.txt","size":5,"state":"uploaded","content_type":"text/plain"},{"id":14,"name":"RepoSwitchLocalTest.txt","size":5,"state":"uploaded","content_type":"text/plain"}]}]"#
                case "/repos/fixture/demo/releases/latest": body = #"{"id":55}"#
                default: throw RepoError.unclear
                }
                return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }, downloadTransport: { request, progress in
                guard let url = request.url, ["/repos/fixture/demo/releases/assets/12","/repos/fixture/demo/releases/assets/13","/repos/fixture/demo/releases/assets/14"].contains(url.path) else { throw RepoError.unclear }
                // This is a simulator-only synthetic transport. Mark actual
                // byte-fetch calls so CI proves a cancelled folder choice
                // did not download even a temporary file.
                if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
                    try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
                    try Data([1]).write(to: caches.appendingPathComponent("RepoSwitch-FixtureFetch-" + url.lastPathComponent))
                }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try Data("hello".utf8).write(to: file)
                progress(5, 5)
                return (file, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                              headerFields: ["Content-Type":"text/plain"])!)
            })
            let model = Repos(api: api, defaults: UserDefaults(suiteName: "RepoSwitch.UITests.Transfer")!,
                              readToken: { "github_pat_mock_only_uitest_noncredential" })
            model.entries = [SavedRepo(id: 7, name: "fixture/demo")]
            if ProcessInfo.processInfo.arguments.contains("-askFixture") { model.useBuiltInDestination(.askEveryTime) }
            return model
        }
        #endif
        return Repos()
    }
}
