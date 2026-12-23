import Foundation

/// A persisted document-picker bookmark, not a string path.
struct SharedDownloadFolder: Codable, Equatable, Sendable {
    let bookmark: Data
    let label: String
}

enum DownloadDestination: Equatable, Sendable {
    case appFolder
    case appRoot
    case local([String])
    case askEveryTime
    case selected(SharedDownloadFolder)
    case invalidBookmark

    // Keep the existing bookmark format. The app container can move on upgrade,
    // so its two built-in locations are identified without an absolute path.
    private static let rootMarker = Data("RepoSwitch.Documents.v1".utf8)

    private static let exportMarker = Data("RepoSwitch.Export.v1".utf8)

    func encoded() throws -> Data? {
        switch self {
        case .appFolder: return nil
        case .appRoot: return Self.rootMarker
        case .local(let parts): return try JSONEncoder().encode(parts)
        case .askEveryTime: return Self.exportMarker
        case .selected(let folder): return try JSONEncoder().encode(folder)
        case .invalidBookmark: throw RepoError.downloadFolderAccess
        }
    }

    static func restore(_ stored: Data?) -> Self {
        guard let stored else { return .appFolder }
        if stored == rootMarker { return .appRoot }
        if stored == exportMarker { return .askEveryTime }
        if let parts = try? JSONDecoder().decode([String].self, from: stored),
           validComponents(parts) { return .local(parts) }
        guard let folder = try? JSONDecoder().decode(SharedDownloadFolder.self, from: stored),
              !folder.bookmark.isEmpty, !folder.label.isEmpty else { return .invalidBookmark }
        return .selected(folder)
    }

    var label: String {
        switch self {
        case .askEveryTime: return "Сохранить копию через «Файлы» после скачивания"
        case .local(let parts): return "RepoSwitch → " + parts.joined(separator: " → ")
        case .appRoot: return "Файлы → На iPhone → RepoSwitch"
        case .appFolder: return "Файлы → На iPhone → RepoSwitch → Downloads"
        case .selected(let folder): return folder.label
        case .invalidBookmark: return "Выбранная папка недоступна"
        }
    }

    var isShared: Bool {
        switch self {
        case .appRoot, .appFolder, .local, .askEveryTime: return false
        case .selected, .invalidBookmark: return true
        }
    }

    private static func validComponents(_ parts: [String]) -> Bool {
        !parts.isEmpty && parts.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0")
        }
    }

    private static func localDirectory(_ parts: [String], in documents: URL) throws -> URL {
        guard validComponents(parts) else { throw RepoError.downloadFolderAccess }
        let root = documents.resolvingSymlinksInPath().standardizedFileURL
        let folder = parts.reduce(root) { $0.appendingPathComponent($1, isDirectory: true) }
        let resolved = folder.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.pathComponents == root.pathComponents + parts,
              (try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
              FileManager.default.isWritableFile(atPath: resolved.path) else { throw RepoError.downloadFolderAccess }
        return resolved
    }

    static func selecting(_ url: URL, documents: URL?, access: SharedFolderAccess = .live,
                          pickerGrant: Bool = false) throws -> Self {
        guard url.isFileURL else { throw RepoError.downloadFolderAccess }
        // Files can return /private/var/... for the same /var/... container.
        if let documents {
            let local = documents.resolvingSymlinksInPath().standardizedFileURL
            let picked = url.resolvingSymlinksInPath().standardizedFileURL
            if picked.path == local.path { return .appRoot }
            if picked.path == local.appendingPathComponent("Downloads", isDirectory: true).path { return .appFolder }
            // A directory already inside Documents needs no security scope.
            // Retain relative components so container changes survive updates.
            if picked.pathComponents.starts(with: local.pathComponents) {
                let parts = Array(picked.pathComponents.dropFirst(local.pathComponents.count))
                _ = try localDirectory(parts, in: local)
                return .local(parts)
            }
        }
        let destination = Self.selected(try access.select(url, pickerGrant: pickerGrant))
        // Verify that the bookmark itself can be opened before replacing the preference.
        try destination.validate(access: access)
        return destination
    }

    func validate(access: SharedFolderAccess = .live, documents: URL? = nil) throws {
        switch self {
        case .appFolder, .appRoot, .askEveryTime: return
        case .local(let parts):
            guard let documents else { throw RepoError.downloadFolderAccess }
            _ = try Self.localDirectory(parts, in: documents)
        case .invalidBookmark: throw RepoError.downloadFolderAccess
        case .selected(let folder):
            try access.withFolder(folder.bookmark) { url in
                _ = try SharedFolderAccess.inspect(url)
            }
        }
    }

    func save(temporary: URL, name: String, appDirectory: URL,
              access: SharedFolderAccess = .live) throws -> SavedDownload {
        switch self {
        case .local(let parts):
            let directory = try Self.localDirectory(parts, in: appDirectory.deletingLastPathComponent())
            let file = try GitHub.saveDownload(temporary, name: name, directory: directory, createDirectory: false)
            return SavedDownload(url: file, label: label, inAppFolder: true)
        case .appFolder, .appRoot, .askEveryTime:
            let directory = self == .appRoot ? appDirectory.deletingLastPathComponent() : appDirectory
            let file = try GitHub.saveDownload(temporary, name: name, directory: directory)
            return SavedDownload(url: file, label: self == .askEveryTime ? Self.appFolder.label : label,
                                 inAppFolder: true)
        case .invalidBookmark:
            throw RepoError.downloadFolderAccess
        case .selected(let folder):
            return try access.withFolder(folder.bookmark) { url in
                // Coordinate the write with the provider. A changed/missing
                // directory must fail; never create a new destination or silently
                // fall back to the app folder.
                var coordinationError: NSError?
                var result: Result<SavedDownload, Error>?
                NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { directory in
                    result = Result {
                        guard GitHub.safeFilename(name) else { throw RepoError.downloadInvalid }
                        let location = try SharedFolderAccess.directoryLabel(directory)
                        // Stage with a unique name so an incomplete transfer is
                        // never presented under the expected final filename.
                        let stage = directory.appendingPathComponent(".reposwitch-\(UUID().uuidString).part")
                        defer { try? FileManager.default.removeItem(at: stage) }
                        do { try FileManager.default.moveItem(at: temporary, to: stage) }
                        catch { throw RepoError.downloadFolderAccess }
                        let file: URL
                        do {
                            file = try GitHub.saveDownload(stage, name: name, directory: directory, createDirectory: false)
                        } catch RepoError.downloadStorage {
                            throw RepoError.downloadFolderAccess
                        }
                        return SavedDownload(url: file, label: location, inAppFolder: false)
                    }
                }
                guard coordinationError == nil, let result else { throw RepoError.downloadFolderAccess }
                return try result.get()
            }
        }
    }
}

struct SavedDownload: Sendable {
    let url: URL
    let label: String
    let inAppFolder: Bool
}

/// Injectable resource access so missing, stale and denied bookmarks can be
/// tested without requiring a physical Files provider in CI.
struct SharedFolderAccess {
    var resolve: (Data) throws -> (URL, Bool)
    var begin: (URL) -> Bool
    var end: (URL) -> Void
    var bookmark: (URL) throws -> Data = {
        try $0.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static var live: Self {
        Self(resolve: { data in
            var stale = false
            let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
            return (url, stale)
        }, begin: { $0.startAccessingSecurityScopedResource() },
           end: { $0.stopAccessingSecurityScopedResource() })
    }

    func withFolder<T>(_ bookmark: Data, operation: (URL) throws -> T) throws -> T {
        let url: URL
        let stale: Bool
        do {
            let resolved = try resolve(bookmark)
            url = resolved.0
            stale = resolved.1
        }
        catch { throw RepoError.downloadFolderAccess }
        guard !stale, url.isFileURL, begin(url) else { throw RepoError.downloadFolderAccess }
        defer { end(url) }
        return try operation(url)
    }

    /// Apple's iOS directory-picker pattern uses a minimal bookmark preserving
    /// the implicitly granted security scope, not the macOS-only explicit flag.
    func select(_ url: URL, pickerGrant: Bool) throws -> SharedDownloadFolder {
        guard url.isFileURL, pickerGrant || begin(url) else { throw RepoError.downloadFolderAccess }
        defer { if !pickerGrant { end(url) } }
        do {
            let name = try Self.inspect(url)
            let data = try bookmark(url)
            guard !data.isEmpty else { throw RepoError.downloadFolderAccess }
            return SharedDownloadFolder(bookmark: data, label: name)
        } catch { throw RepoError.downloadFolderAccess }
    }

    static func inspect(_ url: URL) throws -> String {
        var coordinationError: NSError?
        var result: Result<String, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { directory in
            result = Result { try directoryLabel(directory) }
        }
        guard coordinationError == nil, let result else { throw RepoError.downloadFolderAccess }
        return try result.get()
    }

    fileprivate static func directoryLabel(_ directory: URL) throws -> String {
        guard directory.isFileURL,
              let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .nameKey, .isWritableKey]),
              values.isDirectory == true, values.isWritable != false else { throw RepoError.downloadFolderAccess }
        let name = values.name ?? directory.lastPathComponent
        let cloud = (try? directory.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
        return (cloud ? "iCloud Drive → " : "Файлы → ") + (name.isEmpty ? "Выбранная папка" : name)
    }
}
