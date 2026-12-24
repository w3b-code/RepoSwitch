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
        case .askEveryTime: return "Папка выбирается в «Файлах» перед каждым скачиванием"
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
        // Keep the original URL's picker grant. Do not reopen a just-created bookmark
        // while the provider is still dismissing the picker. Resolve it on actual use.
        return .selected(try access.select(url, pickerGrant: pickerGrant))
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
        case .askEveryTime:
            // Never route an export through a persistent app directory.
            throw RepoError.downloadStorage
        case .appFolder, .appRoot:
            let directory = self == .appRoot ? appDirectory.deletingLastPathComponent() : appDirectory
            let file = try GitHub.saveDownload(temporary, name: name, directory: directory)
            return SavedDownload(url: file, label: label,
                                 inAppFolder: true)
        case .invalidBookmark:
            throw RepoError.downloadFolderAccess
        case .selected(let folder):
            return try access.withFolder(folder.bookmark) { url in
                try SharedFolderAccess.copyDownload(temporary: temporary, name: name, directory: url)
            }
        }
    }
}

enum FolderFailure: LocalizedError {
    case bookmark, resolve, stale, write

    var errorDescription: String? {
        switch self {
        case .bookmark: return "Папка открылась, но «Файлы» не сохранили разрешение. Выберите папку повторно."
        case .resolve: return "«Файлы» не нашли сохранённую папку. Подключите её провайдер или выберите папку заново."
        case .stale: return "Ссылка на папку устарела. Выберите её заново."
        case .write: return "Папка открылась, но провайдер не разрешил создать файл. Проверьте место и доступ к папке."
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

    var acceptsImplicitGrant = false

    static var live: Self {
        var result = Self(resolve: { data in
            var stale = false
            let url = try URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale)
            return (url, stale)
        }, begin: { $0.startAccessingSecurityScopedResource() },
           end: { $0.stopAccessingSecurityScopedResource() })
        #if os(iOS)
        result.acceptsImplicitGrant = true
        #endif
        return result
    }

    func withFolder<T>(_ bookmark: Data, operation: (URL) throws -> T) throws -> T {
        let url: URL
        let stale: Bool
        do {
            let resolved = try resolve(bookmark)
            url = resolved.0
            stale = resolved.1
        }
        catch { throw FolderFailure.resolve }
        guard !stale else { throw FolderFailure.stale }
        guard url.isFileURL else { throw RepoError.downloadFolderAccess }
        let acquired = begin(url)
        // Do not infer access from a stored path. On iOS only, a resolved picker
        // URL can already be accessible without acquiring an additional scope.
        // Confirm that by a coordinated directory read; the provider also
        // independently enforces the subsequent write.
        if !acquired {
            guard acceptsImplicitGrant else { throw RepoError.downloadFolderAccess }
            _ = try Self.inspect(url)
        }
        defer { if acquired { end(url) } }
        return try operation(url)
    }

    /// Apple's iOS directory-picker pattern uses a minimal bookmark preserving
    /// the implicitly granted security scope, not the macOS-only explicit flag.
    func select(_ url: URL, pickerGrant: Bool) throws -> SharedDownloadFolder {
        guard url.isFileURL else { throw RepoError.downloadFolderAccess }
        let acquired = !pickerGrant && begin(url)
        guard pickerGrant || acquired || acceptsImplicitGrant else { throw RepoError.downloadFolderAccess }
        defer { if acquired { end(url) } }
        let name = try Self.inspect(url)
        do {
            let data = try bookmark(url)
            guard !data.isEmpty else { throw FolderFailure.bookmark }
            return SharedDownloadFolder(bookmark: data, label: name)
        } catch { throw FolderFailure.bookmark }
    }

    /// One collision-safe write to an already granted directory. Used for
    /// persistent bookmarks and for a one-time folder selected in Files.
    static func copyDownload(temporary: URL, name: String, directory url: URL) throws -> SavedDownload {
        guard GitHub.safeFilename(name) else { throw RepoError.downloadInvalid }
        let location = try SharedFolderAccess.inspect(url)
        let nsName = name as NSString
        let stem = nsName.deletingPathExtension, ext = nsName.pathExtension
        let fm = FileManager.default
        for n in 1...10000 {
            let filename = n == 1 ? name : "\(stem) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            let target = url.appendingPathComponent(filename, isDirectory: false)
            var coordinatorError: NSError?
            var result: Result<URL?, Error>?
            NSFileCoordinator().coordinate(writingItemAt: target, options: [], error: &coordinatorError) { coordinatedURL in
                result = Result {
                    // copyItem does not replace existing entries. No provider-side
                    // hidden file, cross-volume rename or directory creation.
                    if fm.fileExists(atPath: coordinatedURL.path) { return nil }
                    do { try fm.copyItem(at: temporary, to: coordinatedURL) }
                    catch let e as CocoaError where e.code == .fileWriteFileExists { return nil }
                    return coordinatedURL
                }
            }
            guard coordinatorError == nil, let result else { throw FolderFailure.write }
            do {
                if let file = try result.get() {
                    return SavedDownload(url: file, label: location, inAppFolder: false)
                }
            } catch let error as CocoaError where error.code == .fileWriteOutOfSpace {
                throw RepoError.downloadStorage
            } catch { throw FolderFailure.write }
        }
        throw RepoError.downloadStorage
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
        guard directory.isFileURL else { throw RepoError.downloadFolderAccess }
        // Some providers omit writable/name metadata or return unreliable POSIX
        // access flags. An explicit non-directory is invalid; the coordinated
        // file creation is the authority on whether a directory accepts writes.
        do {
            let resource = try directory.resourceValues(forKeys: [.isDirectoryKey])
            guard resource.isDirectory == true else { throw RepoError.downloadFolderAccess }
        } catch { throw RepoError.downloadFolderAccess }
        let name = (try? directory.resourceValues(forKeys: [.nameKey]).name) ?? directory.lastPathComponent
        let cloud = (try? directory.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
        return (cloud ? "iCloud Drive → " : "Файлы → ") + (name.isEmpty ? "Выбранная папка" : name)
    }
}


/// A folder chosen for one transfer. Acquire the original picker grant
/// synchronously before returning to UIKit; keep it alive until the network
/// download/write task finishes or is cancelled. Never save a bookmark or
/// change the user's persistent download destination for this choice.
final class PickedDownloadFolder: @unchecked Sendable {
    let url: URL
    private let access: SharedFolderAccess
    private let lock = NSLock()
    private var acquired: Bool

    init(url: URL, access: SharedFolderAccess) throws {
        guard url.isFileURL else { throw RepoError.downloadFolderAccess }
        self.url = url
        self.access = access
        acquired = access.begin(url)
        guard acquired || access.acceptsImplicitGrant else { throw RepoError.downloadFolderAccess }
    }

    func close() {
        lock.lock()
        let held = acquired
        acquired = false
        lock.unlock()
        if held { access.end(url) }
    }

    deinit { close() }

    func validate() throws {
        _ = try SharedFolderAccess.inspect(url)
    }

    func save(temporary: URL, name: String) throws -> SavedDownload {
        try SharedFolderAccess.copyDownload(temporary: temporary, name: name, directory: url)
    }
}

/// Remove only staging left by older versions of RepoSwitch. The new
/// ask-before-download flow never creates these export directories.
enum LegacyExportCleanup {
    private static let clean: Void = {
        let fm = FileManager.default
        for name in ["RepoSwitch-PendingExports-v1", "RepoSwitch-FilesProbe-v1"] {
            let root = fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
            if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                for entry in entries where UUID(uuidString: entry.lastPathComponent) != nil {
                    try? fm.removeItem(at: entry)
                }
            }
        }
    }()
    static func prepareForLaunch() { _ = clean }
}

/// A missing UIKit delegate is never evidence that a file was successfully
/// exported. Adaptive dismissal is evidence that presentation happened,
/// not a document result. Retain the callback during a grace period and
/// only count foreground, transition-free observations.
enum FilesPickerFailure: Error {
    case dismissedWithoutResult
    case diagnosticTimeout
}

struct FilesDismissalMonitor {
    enum Decision: Equatable { case wait, unconfirmed, presentationFailed }
    private var wasPresented = false
    private var missingSamples = 0

    // The presenter samples every 250 ms. Allow ~12 seconds for a legitimate
    // delayed result after dismissal and ~20 seconds for initial presentation.
    mutating func observe(attached: Bool, presentationCompleted: Bool,
                          adaptiveDismissed: Bool, transitioning: Bool,
                          foreground: Bool) -> Decision {
        let presentationObserved = attached || presentationCompleted || adaptiveDismissed
        if !wasPresented && presentationObserved { missingSamples = 0 }
        wasPresented = wasPresented || presentationObserved
        guard foreground, !transitioning, !attached else {
            missingSamples = 0
            return .wait
        }
        missingSamples += 1
        if !wasPresented {
            return missingSamples >= 80 ? .presentationFailed : .wait
        }
        guard missingSamples >= 48 else { return .wait }
        return .unconfirmed
    }
}

/// Synthetic, opt-in Files diagnostic. No account data, no network and no
/// persistent copy in Documents. The user explicitly chooses where to put it.
struct FilesDiagnosticProbe: Sendable {
    enum Failure: Error { case unreadable, mismatched }
    let root: URL
    let source: URL
    static let payload = Data("RepoSwitch Files diagnostic v1\n".utf8)

    init(filename: String) throws {
        guard GitHub.safeFilename(filename) else { throw RepoError.downloadInvalid }
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent("RepoSwitch-FilesProbe-v1", isDirectory: true)
        root = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        source = root.appendingPathComponent(filename, isDirectory: false)
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            try Self.payload.write(to: source, options: .atomic)
        } catch {
            try? fm.removeItem(at: root)
            throw error
        }
    }

    /// Native Save has delivered a destination URL. Do not equate that to
    /// verified bytes if the provider withholds read access or returns source.
    func verifyExport(_ url: URL) throws {
        guard url.isFileURL, url.resolvingSymlinksInPath().standardizedFileURL != source.resolvingSymlinksInPath().standardizedFileURL else {
            throw Failure.unreadable
        }
        try Self.verify(url)
    }

    func verifyFolder(_ folder: PickedDownloadFolder) throws {
        try folder.validate()
        let file = try folder.save(temporary: source, name: source.lastPathComponent)
        try Self.verify(file.url)
    }

    private static func verify(_ url: URL) throws {
        var coordinationError: NSError?
        var result: Result<Bool, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinated in
            result = Result {
                // URL resource values may cache file size across rewrites.
                // Read the actual current contents, bounded to one byte more
                // than the known small payload. The extra byte detects even
                // an oversized file with an otherwise correct prefix.
                guard coordinated.isFileURL,
                      try coordinated.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw Failure.unreadable
                }
                let handle = try FileHandle(forReadingFrom: coordinated)
                defer { try? handle.close() }
                let limit = Self.payload.count + 1
                var actual = Data()
                while actual.count < limit {
                    guard let next = try handle.read(upToCount: limit - actual.count),
                          !next.isEmpty else { break }
                    actual.append(next)
                }
                return actual == Self.payload
            }
        }
        guard coordinationError == nil, let result else { throw Failure.unreadable }
        let verified: Bool
        do { verified = try result.get() } catch { throw Failure.unreadable }
        guard verified else { throw Failure.mismatched }
    }

    func cleanup() { try? FileManager.default.removeItem(at: root) }
}
