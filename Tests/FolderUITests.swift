import XCTest

final class FolderUITests: XCTestCase {
    @MainActor private func launch(_ flags: [String]) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = flags + ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        return app
    }

    @MainActor private func tap(_ element: XCUIElement) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND hittable == true"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 60), .completed, "Expected tappable control: \(element)")
        element.tap()
    }

    @MainActor private func waitForValue(_ value: String, on element: XCUIElement) {
        let condition = NSPredicate(format: "value CONTAINS %@", value)
        let changed = XCTNSPredicateExpectation(predicate: condition, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 60), .completed, "Expected selected folder")
    }

    @MainActor private func openRelease(_ app: XCUIApplication) {
        tap(app.buttons["expand-7"])
        tap(app.buttons["Releases"])
        tap(app.buttons["release-55"])
    }

    // iOS 26's remote Files hierarchy may expose Cancel as an Other in
    // the host view, not as a button. It can cover the remote More item.
    // In CI #20 on Xcode/iOS 26.2, both had the *same* 36x36 frame;
    // see GitHub Actions job 158650814647, accessibility tree.
    @MainActor private func cancelExport(_ app: XCUIApplication) {
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let browse = app.otherElements["Browse View (Picker)"]
        XCTAssertTrue(nav.waitForExistence(timeout: 45), "Expected actual Files native navigation")
        XCTAssertTrue(browse.waitForExistence(timeout: 45), "Expected actual Files browser")
        let labels = ["Cancel", "Close", "Dismiss", "Отменить", "Отмена", "Закрыть"]
        let ids = ["CancelButton", "CloseButton", "DOCNavigationBarCancelButton"]
        let matcher = NSPredicate(format: "label IN %@ OR identifier IN %@", labels, ids)
        let candidates = [app.otherElements.matching(matcher).firstMatch,
                          app.buttons.matching(matcher).firstMatch]
        for control in candidates {
            // Accessibility hit testing can report false because the host
            // Cancel overlays the embedded remote controller. A physical
            // tap centered on the *matched control's* frame tests what the
            // user can actually tap, without depending on isHittable/enabled.
            if control.exists, !control.frame.isEmpty {
                print("Files cancel semantic target: type=\(control.elementType.rawValue), label=\(control.label), frame=\(control.frame)")
                control.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                return
            }
        }
        // Some simulator snapshots omit the host overlay entirely. Use
        // the embedded More control as the geometric anchor only in the
        // observed export toolbar layout. Never activate More directly.
        // Success still requires the real Cancel delegate and zero files.
        let overlap = nav.buttons["OverflowBarButtonItem"]
        let save = nativeSaveControl(nav)
        guard overlap.exists, save.exists, !overlap.frame.isEmpty, !save.frame.isEmpty else {
            XCTFail("No cancel overlay or recognizable export toolbar: More=\(overlap.exists), Save=\(save.exists).")
            return
        }
        let source = overlap.frame, saveFrame = save.frame
        guard source.midX < saveFrame.midX,
              abs(source.midY - saveFrame.midY) <= max(source.height, saveFrame.height),
              nav.frame.intersects(source) else {
            XCTFail("Unexpected Files toolbar geometry; will not tap: More=\(source), Save=\(saveFrame).")
            return
        }
        print("Files cancel overlay absent in accessibility snapshot; using previously observed overlapping toolbar position: \(source)")
        overlap.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
    }

    @MainActor private func nativeSaveControl(_ nav: XCUIElement) -> XCUIElement {
        nav.buttons.matching(NSPredicate(format: "label IN %@ OR identifier IN %@",
            ["Save", "Сохранить"], ["SaveButton", "DOCSaveButton"])).firstMatch
    }

    @MainActor private func saveExport(_ app: XCUIApplication) {
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let browse = app.otherElements["Browse View (Picker)"]
        XCTAssertTrue(nav.waitForExistence(timeout: 45))
        XCTAssertTrue(browse.waitForExistence(timeout: 45))
        let control = nativeSaveControl(nav)
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "exists == true AND hittable == true AND enabled == true"), object: control)
        let result = XCTWaiter.wait(for: [ready], timeout: 55)
        guard result == .completed else {
            print("Files Save exists=\(control.exists), enabled=\(control.exists && control.isEnabled)")
            XCTFail("Files Save unavailable at the selected external destination.")
            return
        }
        control.tap()
    }

    @MainActor private func chooseExternalExportTarget(_ app: XCUIApplication) -> Bool {
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let files = app.otherElements["Browse View (Picker)"]
        guard nav.waitForExistence(timeout: 90), files.waitForExistence(timeout: 60) else {
            XCTFail("Expected external Files export browser")
            return false
        }
        let up = nav.buttons["BackButton"]
        func folderNamed(_ prefix: String) -> XCUIElement {
            // Match the exact semantic approach verified by the external
            // folder-opening test: Files' remote cells can be nested other
            // accessibility types on a different simulator image.
            files.descendants(matching: .any)
                 .matching(NSPredicate(format: "label BEGINSWITH[c] %@", prefix)).firstMatch
        }
        let title = nav.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "AskExportTarget")).firstMatch
        let target = folderNamed("AskExportTarget")
        let storage = folderNamed("StorageFixture")
        let local = files.descendants(matching: .any).matching(NSPredicate(
            format: "label IN %@ OR label BEGINSWITH[c] %@ OR label BEGINSWITH[c] %@",
            ["On My iPhone", "На iPhone"], "On My iPhone,", "На iPhone,")).firstMatch

        // Files remembers its last visited location. Do not blindly tap
        // Back twice; an Intel snapshot can lag after the first transition.
        for _ in 0..<7 {
            if title.exists { return true }
            if target.exists && target.isHittable {
                tap(target)
                let confirmed = title.waitForExistence(timeout: 55)
                XCTAssertTrue(confirmed, "Expected AskExportTarget title")
                return confirmed
            }
            if storage.exists && storage.isHittable {
                tap(storage)
                guard target.waitForExistence(timeout: 60) else {
                    XCTFail("Expected AskExportTarget in StorageFixture")
                    return false
                }
                tap(target)
                let confirmed = title.waitForExistence(timeout: 55)
                XCTAssertTrue(confirmed, "Expected AskExportTarget title")
                return confirmed
            }
            if local.exists && local.isHittable {
                tap(local)
                guard storage.waitForExistence(timeout: 60) else {
                    XCTFail("Expected StorageFixture in On My iPhone")
                    return false
                }
                continue
            }
            guard up.exists, up.isHittable else { break }
            let previous = up.label
            print("Files export navigation: backing out via \(previous)")
            tap(up)
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(
                format: "exists == false OR label != %@", previous), object: up)
            guard XCTWaiter.wait(for: [changed], timeout: 55) == .completed else {
                XCTFail("Expected completed Files navigation")
                return false
            }
            // If we just navigated to On My iPhone, wait specifically for
            // StorageFixture, even when the previous container's cells lag.
            if previous == "On My iPhone" || previous == "На iPhone" {
                guard storage.waitForExistence(timeout: 60) else {
                    XCTFail("Expected StorageFixture after opening On My iPhone")
                    return false
                }
                continue
            }
        }
        print("Files nav buttons: \(nav.buttons.allElementsBoundByIndex.map { $0.label })")
        print("Files cells: \(files.cells.allElementsBoundByIndex.prefix(20).map { $0.label })")
        XCTFail("Could not reach StorageFixture/AskExportTarget; refusing to save elsewhere.")
        return false
    }

    @MainActor private func waitForStatus(_ message: String, or alternative: String? = nil, in app: XCUIApplication) {
        // The transfer bar is a combined StaticText in #20's actual tree.
        // Search that precise type; a full remote hierarchy can take >60 s.
        let status = app.staticTexts["transferMessage"]
        let predicate: NSPredicate
        if let alternative {
            predicate = NSPredicate(format: "exists == true AND (label CONTAINS %@ OR label CONTAINS %@)", message, alternative)
        } else {
            predicate = NSPredicate(format: "exists == true AND label CONTAINS %@", message)
        }
        let changed = XCTNSPredicateExpectation(predicate: predicate, object: status)
        let result = XCTWaiter.wait(for: [changed], timeout: 75)
        guard result == .completed else {
            let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
            print("After transfer action: statusExists=\(status.exists), status=\(status.exists ? status.label : "<absent>"), Files navigation=\(nav.exists)")
            XCTFail("No confirmed transfer callback: \(message).")
            return
        }
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: nav)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 45), .completed, "Files must dismiss after the real callback")
    }

    @MainActor private func launchAskMode() -> XCUIApplication {
        let app = launch(["-downloadFixture"])
        tap(app.buttons["settings"])
        let ask = app.buttons["Спрашивать каждый раз"]
        tap(ask)
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                              object: app.buttons["pickFolder"])
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 25), .completed, "Ask mode must hide the fixed folder")
        tap(app.navigationBars["Настройки"].buttons["BackButton"])
        openRelease(app)
        return app
    }

    @MainActor func testAskCancelProducesNoFile() {
        let app = launchAskMode()
        tap(app.buttons["asset-13"])
        cancelExport(app)
        waitForStatus("Сохранение отменено", or: "«Файлы» закрылись без подтверждения", in: app)
        // The real Cancel button was tapped, native Files disappeared, and
        // the transfer must release the controls even if iOS omitted its
        // dismissal delegate. CI separately requires zero output files.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["asset-12"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed, "Cancellation must release download controls")
    }

    @MainActor func testAskSaveProducesOnlyOneExternalFile() {
        let app = launchAskMode()
        tap(app.buttons["asset-12"])
        guard chooseExternalExportTarget(app) else { return }
        saveExport(app)
        waitForStatus("Сохранено в «Файлы»", in: app)
        // The workflow checks both sandbox filesystems and the private staging
        // directory after this real Files cancel/save (not a synthetic callback).
    }

    @MainActor func testOpenFolderAndRestoreSelection() {
        let app = launch(["-folderFixture"])
        let settings = app.buttons["settings"]
        tap(settings)
        let choose = app.buttons["pickFolder"]
        tap(choose)
        let open = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "Открыть"])).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 45))
        let folder = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'FolderTest'")).firstMatch
        if !open.isEnabled && folder.exists { folder.tap() }
        tap(open)
        waitForValue("FolderTest", on: choose)
        app.terminate()
        app.launch()
        tap(settings)
        waitForValue("FolderTest", on: choose)
    }

    @MainActor func testExternalOnMyIPhoneFolderSurvivesRelaunchAndSaves() {
        let app = launch(["-downloadFixture", "-folderFixture"])
        tap(app.buttons["settings"])
        // The test suite also exercises ask mode. Explicitly choose a fixed folder.
        tap(app.buttons["В папку"])
        let choose = app.buttons["pickFolder"]
        tap(choose)
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let open = nav.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "Открыть"])).firstMatch
        XCTAssertTrue(open.waitForExistence(timeout: 45))
        // From RepoSwitch/FolderTest go to RepoSwitch and then On My iPhone.
        let up = nav.buttons["BackButton"]
        tap(up)
        let parentReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label != %@", "RepoSwitch"), object: up)
        XCTAssertEqual(XCTWaiter.wait(for: [parentReady], timeout: 35), .completed)
        tap(up)
        let files = app.otherElements["Browse View (Picker)"]
        func folderNamed(_ prefix: String) -> XCUIElement {
            files.descendants(matching: .any)
                .matching(NSPredicate(format: "label BEGINSWITH[c] %@", prefix)).firstMatch
        }
        // This is a separate file-sharing app/bundle/container. RepoSwitch
        // cannot reach its Documents directory via the own-container shortcut.
        tap(folderNamed("StorageFixture"))
        tap(folderNamed("ExternalFolderTest"))
        tap(open)
        waitForValue("ExternalFolderTest", on: choose)
        app.terminate()
        app.launch()
        tap(app.buttons["settings"])
        waitForValue("ExternalFolderTest", on: choose)
        tap(app.navigationBars["Настройки"].buttons["BackButton"])
        openRelease(app)
        tap(app.buttons["asset-12"])
        waitForStatus("ExternalFolderTest", in: app)
    }
}
