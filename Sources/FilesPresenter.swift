import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Retained by the root view. UIKit holds its document picker delegate weakly
/// and may send the result after the picker is no longer on screen.
@MainActor
final class FilesPresenter: NSObject, ObservableObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
    @Published private(set) var presenting = false
    weak var anchor: UIView?
    private var active: UIDocumentPickerViewController?
    private var callback: ((Result<URL, Error>) -> Void)?
    private var presentation: Task<Void, Never>?
    private var dismissalWatch: Task<Void, Never>?
    private var presentationID: UUID?
    private var presentationCompleted = false
    private var adaptiveDismissed = false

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
        // The source is in private tmp, never Documents. Files creates the
        // sole final copy; the model disposes of staging on every outcome.
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-downloadFixture"),
           let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            let folder = documents.appendingPathComponent("ExportFixture", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            picker.directoryURL = folder
        }
        #endif
        present(picker, completion: completion)
    }

    private func present(_ picker: UIDocumentPickerViewController,
                         completion: @escaping (Result<URL, Error>) -> Void) {
        // Never discard an earlier callback: before presentation and during
        // Files dismissal a valid picker also has no presenting controller.
        guard active == nil, let root = anchor?.window?.rootViewController else {
            completion(.failure(RepoError.downloadFolderAccess))
            return
        }
        let id = UUID()
        presentationID = id
        presentationCompleted = false
        adaptiveDismissed = false
        active = picker
        presenting = true
        callback = completion
        picker.delegate = self
        picker.isModalInPresentation = true // Cancel remains available inside Files.
        presentation = Task { [weak self, weak picker, weak root] in
            guard let picker else { return }
            guard let root else { self?.finish(picker, .failure(RepoError.downloadFolderAccess)); return }
            // Use this scene's visible presenter. If the artifact chooser is
            // still dismissing, wait for that transition rather than dropping
            // the request or presenting behind another controller.
            for _ in 0..<40 {
                guard !Task.isCancelled, self?.active === picker else { return }
                var host = root
                while let next = host.presentedViewController, !next.isBeingDismissed { host = next }
                if host.presentedViewController == nil, !host.isBeingPresented, !host.isBeingDismissed,
                   host.transitionCoordinator == nil, host.viewIfLoaded?.window != nil {
                    host.view.endEditing(true)
                    let scene = host.viewIfLoaded?.window?.windowScene
                    picker.presentationController?.delegate = self
                    host.present(picker, animated: true) { [weak self, weak picker] in
                        guard let picker, self?.active === picker, self?.presentationID == id else { return }
                        self?.presentationCompleted = true
                        picker.presentationController?.delegate = self
                    }
                    guard self?.active === picker, self?.presentationID == id else { return }
                    picker.presentationController?.delegate = self
                    self?.watchDismissal(of: picker, host: host, scene: scene, id: id)
                    return
                }
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            }
            self?.finish(picker, .failure(RepoError.downloadFolderAccess))
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        // Only UIKit's dismissal of this exact picker is an explicit cancel.
        // Leave the normal document-picker result delegate first in priority.
        guard let picker = active,
              presentationController.presentedViewController === picker else { return }
        adaptiveDismissed = true
    }

    private func watchDismissal(of picker: UIDocumentPickerViewController,
                                host: UIViewController, scene: UIWindowScene?, id: UUID) {
        dismissalWatch?.cancel()
        dismissalWatch = Task { [weak self, weak picker, weak host, weak scene] in
            var monitor = FilesDismissalMonitor()
            while !Task.isCancelled {
                guard let picker, self?.active === picker, self?.presentationID == id else { return }
                // During backgrounding and while Files animates away, a view
                // can temporarily disappear. Inspect the presentation
                // relationships as well as the window, not visibility alone.
                let attached = picker.presentingViewController != nil
                    || host?.presentedViewController === picker
                    || picker.viewIfLoaded?.window != nil
                let transitioning = picker.isBeingPresented || picker.isBeingDismissed
                    || picker.transitionCoordinator != nil
                let foreground = scene.map { $0.activationState == .foregroundActive }
                    ?? (UIApplication.shared.applicationState == .active)
                let decision = monitor.observe(attached: attached,
                    presentationCompleted: self?.presentationCompleted == true,
                    adaptiveDismissed: self?.adaptiveDismissed == true,
                    transitioning: transitioning, foreground: foreground)
                switch decision {
                case .wait: break
                case .cancel:
                    self?.finish(picker, .failure(CocoaError(.userCancelled)))
                    return
                case .unconfirmed:
                    // The view was actually dismissed, but no delegate
                    // confirmed the operation. Do not invent a successful
                    // export or claim that the user's destination is empty.
                    self?.finish(picker, .failure(FilesPickerFailure.dismissedWithoutResult))
                    return
                case .presentationFailed:
                    self?.finish(picker, .failure(RepoError.downloadFolderAccess))
                    return
                }
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            }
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
        dismissalWatch?.cancel()
        dismissalWatch = nil
        presentationID = nil
        presentationCompleted = false
        adaptiveDismissed = false
        let completion = callback
        callback = nil
        active = nil
        presenting = false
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
