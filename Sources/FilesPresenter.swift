import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Retained by the root view. UIKit holds its document picker delegate weakly
/// and may send the result after the picker is no longer on screen.
@MainActor
final class FilesPresenter: NSObject, ObservableObject, UIDocumentPickerDelegate {
    weak var anchor: UIView?
    private var active: UIDocumentPickerViewController?
    private var callback: ((Result<URL, Error>) -> Void)?
    private var presentation: Task<Void, Never>?

    func chooseFolder(completion: @escaping (Result<URL, Error>) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        #if targetEnvironment(simulator)
        // Give XCUITest a known starting directory in an empty simulator.
        if ProcessInfo.processInfo.arguments.contains("-folderFixture"),
           let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let folder = documents.appendingPathComponent("FolderTest", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            picker.directoryURL = folder
        }
        #endif
        present(picker, completion: completion)
    }

    func export(_ file: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        guard file.isFileURL, FileManager.default.isReadableFile(atPath: file.path) else {
            completion(.failure(RepoError.downloadStorage))
            return
        }
        // Exporting a copy works even when a provider won't grant access to
        // a whole directory. The downloaded original survives cancellation.
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        present(picker, completion: completion)
    }

    private func present(_ picker: UIDocumentPickerViewController,
                         completion: @escaping (Result<URL, Error>) -> Void) {
        // Only a new user request can supersede an unanswered picker. Files
        // may take several seconds to return a URL after its UI disappears.
        if let prior = active, prior.presentingViewController == nil {
            prior.delegate = nil
            presentation?.cancel()
            active = nil
            callback = nil
        }
        guard active == nil, let root = anchor?.window?.rootViewController else {
            completion(.failure(RepoError.downloadFolderAccess))
            return
        }
        active = picker
        callback = completion
        picker.delegate = self
        presentation = Task { [weak self, weak picker, weak root] in
            guard let root, let picker else { return }
            // The archive selection sheet may still be animating out.
            for _ in 0..<20 where root.presentedViewController != nil {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            }
            guard self?.active === picker else { return }
            guard root.presentedViewController == nil, root.viewIfLoaded?.window != nil else {
                self?.finish(picker, .failure(RepoError.downloadFolderAccess))
                return
            }
            root.view.endEditing(true)
            root.present(picker, animated: true)
            // Keep the delegate and completion alive until UIKit actually
            // reports selection or cancellation. No dismissal timer.
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else {
            finish(controller, .failure(CocoaError(.fileReadUnknown)))
            return
        }
        finish(controller, .success(url))
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
        finish(controller, .success(url))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        finish(controller, .failure(CocoaError(.userCancelled)))
    }

    private func finish(_ picker: UIDocumentPickerViewController, _ result: Result<URL, Error>) {
        guard active === picker else { return }
        presentation?.cancel()
        presentation = nil
        let completion = callback
        callback = nil
        active = nil
        completion?(result)
    }
}

/// Use the window of this view, including when several scenes are connected.
struct FilesAnchor: UIViewRepresentable {
    let presenter: FilesPresenter

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        presenter.anchor = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        presenter.anchor = view
    }
}
