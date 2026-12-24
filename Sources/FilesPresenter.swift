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
    private var diagnosticTimeout: Task<Void, Never>?
    private var presentationID: UUID?
    private var presentationCompleted = false
    private var adaptiveDismissed = false

    func chooseFolder(forDownload: Bool = false, diagnostic: Bool = false, completion: @escaping (Result<URL, Error>) -> Void) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        #if targetEnvironment(simulator)
        // Give both real folder-picker tests and one-shot downloads a
        // known starting directory in an empty simulator.
        let args = ProcessInfo.processInfo.arguments
        if let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
           args.contains("-folderFixture") || (forDownload && args.contains("-downloadFixture")) {
            let folder = documents.appendingPathComponent(forDownload ? "ExportFixture" : "FolderTest", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            picker.directoryURL = folder
        }
        #endif
        fixtureEvent(forDownload ? "one-shot folder picker" : "fixed folder picker")
        present(picker, diagnostic: diagnostic, completion: completion)
    }

    /// A synthetic file only: exercise the native Save control independently
    /// of GitHub transport and the folder-before-download production flow.
    func exportDiagnostic(_ file: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        let picker = UIDocumentPickerViewController(forExporting: [file], asCopy: true)
        picker.allowsMultipleSelection = false
        fixtureEvent("diagnostic export picker")
        present(picker, diagnostic: true, completion: completion)
    }

    private func present(_ picker: UIDocumentPickerViewController,
                         diagnostic: Bool, completion: @escaping (Result<URL, Error>) -> Void) {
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
        fixtureEvent("presentation requested")
        picker.modalPresentationStyle = .pageSheet
        picker.isModalInPresentation = false
        picker.sheetPresentationController?.prefersGrabberVisible = true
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
                        self?.fixtureEvent("presentation completed")
                        picker.presentationController?.delegate = self
                        picker.sheetPresentationController?.prefersGrabberVisible = true
                    }
                    guard self?.active === picker, self?.presentationID == id else { return }
                    picker.presentationController?.delegate = self
                    self?.watchDismissal(of: picker, host: host, scene: scene, id: id)
                    if diagnostic { self?.watchDiagnosticTimeout(picker, id: id) }
                    return
                }
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            }
            self?.finish(picker, .failure(RepoError.downloadFolderAccess))
        }
    }

    // The test window has a bounded wait, unlike ordinary folder selection.
    // Timeouts are not success and cannot restart an earlier operation.
    private func watchDiagnosticTimeout(_ picker: UIDocumentPickerViewController, id: UUID) {
        diagnosticTimeout?.cancel()
        diagnosticTimeout = Task { [weak self, weak picker] in
            do { try await Task.sleep(nanoseconds: 240_000_000_000) } catch { return }
            guard let self, let picker, self.active === picker, self.presentationID == id else { return }
            let host = picker.presentingViewController
            picker.delegate = nil
            self.finish(picker, .failure(FilesPickerFailure.diagnosticTimeout))
            if let host, host.presentedViewController === picker, !picker.isBeingDismissed {
                host.dismiss(animated: true)
            }
        }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        // UIKit calls this for a user's interactive dismissal, not a
        // programmatic dismissal. There is no transfer until a folder URL
        // is delivered; swiping the sheet away is a safe cancellation.
        guard let picker = active,
              presentationController.presentedViewController === picker else { return }
        fixtureEvent("adaptive dismissal")
        finish(picker, .failure(CocoaError(.userCancelled)))
    }

    private func watchDismissal(of picker: UIDocumentPickerViewController,
                                host: UIViewController, scene: UIWindowScene?, id: UUID) {
        dismissalWatch?.cancel()
        dismissalWatch = Task { [weak self, weak picker, weak host, weak scene] in
            var monitor = FilesDismissalMonitor()
            #if targetEnvironment(simulator)
            var lastSample = ""
            #endif
            while !Task.isCancelled {
                guard let picker, self?.active === picker, self?.presentationID == id else { return }
                // During backgrounding and while Files animates away, a view
                // can temporarily disappear. Inspect the presentation
                // relationships as well as the window, not visibility alone.
                let pickerLink = picker.presentingViewController != nil
                let hostLink = host?.presentedViewController === picker
                // The presenter relationships determine whether a modal
                // remains attached. A remote picker can leave its view in a
                // window after the host has detached it; log this separately.
                let attached = pickerLink || hostLink
                let transitioning = picker.isBeingPresented || picker.isBeingDismissed
                    || picker.transitionCoordinator != nil
                let foreground = scene.map { $0.activationState == .foregroundActive }
                    ?? (UIApplication.shared.applicationState == .active)
                let decision = monitor.observe(attached: attached,
                    presentationCompleted: self?.presentationCompleted == true,
                    adaptiveDismissed: self?.adaptiveDismissed == true,
                    transitioning: transitioning, foreground: foreground)
                #if targetEnvironment(simulator)
                let hasWindow = picker.viewIfLoaded?.window != nil
                let sample = "pickerLink=\(pickerLink) hostLink=\(hostLink) window=\(hasWindow) transition=\(transitioning) foreground=\(foreground) completed=\(self?.presentationCompleted == true) adaptive=\(self?.adaptiveDismissed == true)"
                if sample != lastSample { self?.fixtureEvent(sample); lastSample = sample }
                #endif
                switch decision {
                case .wait: break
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
        fixtureEvent("document selection delegate")
        finish(controller, .success(url))
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentAt url: URL) {
        finish(controller, .success(url))
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        fixtureEvent("document cancel delegate")
        finish(controller, .failure(CocoaError(.userCancelled)))
    }

    /// Recover from a Files provider that returned to the app without its
    /// delegate. This is an explicit user cancellation, never a guessed
    /// success. Revoke the callback before asking UIKit to dismiss.
    func cancelSelection() {
        guard let picker = active else { return }
        fixtureEvent("app cancel")
        let host = picker.presentingViewController
        picker.delegate = nil
        finish(picker, .failure(CocoaError(.userCancelled)))
        if let host, host.presentedViewController === picker, !picker.isBeingDismissed {
            host.dismiss(animated: true)
        }
    }

    private func finish(_ picker: UIDocumentPickerViewController, _ result: Result<URL, Error>) {
        guard active === picker else { return }
        switch result {
        case .success: fixtureEvent("finish success")
        case .failure(let error):
            let outcome = (error as? CocoaError)?.code == .userCancelled ? "cancel" :
                (error is FilesPickerFailure ? "dismissed without result" : "other failure")
            fixtureEvent("finish " + outcome)
        }
        presentation?.cancel()
        presentation = nil
        dismissalWatch?.cancel()
        dismissalWatch = nil
        diagnosticTimeout?.cancel()
        diagnosticTimeout = nil
        presentationID = nil
        presentationCompleted = false
        adaptiveDismissed = false
        let completion = callback
        callback = nil
        active = nil
        presenting = false
        completion?(result)
    }

    /// Persist only lifecycle booleans and event names in the synthetic
    /// simulator fixture, never paths, tokens, file contents or real-device
    /// diagnostics. CI prints this file on a test failure.
    private func fixtureEvent(_ event: String) {
        #if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.arguments.contains("-downloadFixture"),
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        try? FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let log = caches.appendingPathComponent("RepoSwitch-FilesFixture.log")
        if !FileManager.default.fileExists(atPath: log.path) {
            _ = FileManager.default.createFile(atPath: log.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: log) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((event + "\n").utf8))
        } catch { }
        #endif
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
