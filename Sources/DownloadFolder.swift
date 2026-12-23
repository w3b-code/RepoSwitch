import Foundation

/// A persisted document-picker bookmark, not a string path.
struct SharedDownloadFolder: Codable, Equatable, Sendable {
    let bookmark: Data
    let label: String
}

enum DownloadDestination: Equatable, Sendable {
    case appFolder
    case selected(SharedDownloadFolder)
    case invalidBookmark

    static func restore(_ stored: Data?) -> Self {
        guard let stored else { return .appFolder }
        guard let folder = try? JSONDecoder().decode(SharedDownloadFolder.self, from: stored),
              !folder.bookmark.isEmpty, !folder.label.isEmpty else { return .invalidBookmark }
        return .selected(folder)
    }

    var label: String {
        switch self {
        case .appFolder: return "Файлы → На iPhone → RepoSwitch → Downloads"
        case .selected(let folder): return folder.label
        case .invalidBookmark: return "Выбранная папка недоступна"
        }
    }

    var isShared: Bool {
        if case .appFolder = self { return false }
        return true
    }

    func validate(access: SharedFolderAccess = .live) throws {
        switch self {
        case .appFolder: return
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
        case .appFolder:
            let file = try GitHub.saveDownload(temporary, name: name, directory: appDirectory)
            return SavedDownload(url: file, label: label, inAppFolder: true)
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
    static func select(_ url: URL) throws -> SharedDownloadFolder {
        guard url.isFileURL, url.startAccessingSecurityScopedResource() else { throw RepoError.downloadFolderAccess }
        defer { url.stopAccessingSecurityScopedResource() }
        do {
            let name = try inspect(url)
            let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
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
              let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .nameKey]),
              values.isDirectory == true else { throw RepoError.downloadFolderAccess }
        let name = values.name ?? directory.lastPathComponent
        let cloud = (try? directory.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
        return (cloud ? "iCloud Drive → " : "Файлы → ") + (name.isEmpty ? "Выбранная папка" : name)
    }
}
