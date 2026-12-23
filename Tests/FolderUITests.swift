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
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 35), .completed, "Expected tappable control: \(element)")
        element.tap()
    }

    @MainActor private func waitForValue(_ value: String, on element: XCUIElement) {
        let condition = NSPredicate(format: "value CONTAINS %@", value)
        let changed = XCTNSPredicateExpectation(predicate: condition, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 35), .completed, "Expected selected folder")
    }

    @MainActor private func openRelease(_ app: XCUIApplication) {
        tap(app.buttons["expand-7"])
        tap(app.buttons["Releases"])
        tap(app.buttons["release-55"])
    }

    // The Files exporter may be compact or expanded. Match semantic actions,
    // including the icon-only Close control; never tap a coordinate or the
    // app's own cancel button. Today's fixture contains no account or user data.
    @MainActor private func exportControl(_ app: XCUIApplication, save: Bool) -> XCUIElement {
        let labels = save ? ["Save", "Сохранить"] :
            ["Cancel", "Close", "Dismiss", "Отменить", "Отмена", "Закрыть"]
        let ids = save ? ["Save", "SaveButton", "DOCSaveButton", "DoneButton"] :
            ["Cancel", "Close", "CancelButton", "CloseButton", "DOCNavigationBarCancelButton"]
        let ending = save ? "SaveButton" : "CancelButton"
        let predicates = [
            NSPredicate(format: "label IN %@ OR identifier IN %@ OR identifier ENDSWITH[c] %@", labels, ids, ending),
            NSPredicate(format: "label BEGINSWITH[c] %@", save ? "Save file" : "Cancel "),
            NSPredicate(format: "label BEGINSWITH[c] %@", save ? "Сохранить файл" : "Закрыть "),
            NSPredicate(format: "identifier ENDSWITH[c] %@", save ? "SaveAction" : "CloseButton")
        ]
        let p = NSCompoundPredicate(orPredicateWithSubpredicates: predicates)
        if save {
            // The real Files navigation bar owns Save. Do not select an app
            // control or the trailing "More" item that occupies Cancel's frame.
            return app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].buttons.matching(p).firstMatch
        }
        // iOS 26 exposes the host's localized Cancel as XCUIElementTypeOther,
        // outside the remote navigation bar. Other OS versions use a Button.
        return app.descendants(matching: .any).matching(p).firstMatch
    }

    @MainActor private func expectExport(_ app: XCUIApplication, save: Bool,
                                        file: StaticString = #filePath, line: UInt = #line) {
        let control = exportControl(app, save: save)
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let browse = app.otherElements["Browse View (Picker)"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "exists == true AND hittable == true AND enabled == true"), object: control)
        let result = XCTWaiter.wait(for: [ready], timeout: 35)
        guard result == .completed, nav.exists, browse.exists else {
            let hierarchy = app.debugDescription
            let snapshot = XCTAttachment(screenshot: app.screenshot())
            snapshot.name = save ? "Files-save-failure" : "Files-cancel-failure"
            snapshot.lifetime = .keepAlways
            add(snapshot)
            XCTFail("Files \(save ? "Save" : "Cancel") control unavailable. Native navigation=\(nav.exists), Files browser=\(browse.exists). Fixture hierarchy:\n\(hierarchy)", file: file, line: line)
            return
        }
        control.tap()
    }

    @MainActor private func chooseExternalExportTarget(_ app: XCUIApplication) {
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let files = app.otherElements["Browse View (Picker)"]
        XCTAssertTrue(nav.waitForExistence(timeout: 30))
        XCTAssertTrue(files.waitForExistence(timeout: 30))
        let up = nav.buttons["BackButton"]
        func folderNamed(_ prefix: String) -> XCUIElement {
            files.cells.matching(NSPredicate(format: "label BEGINSWITH[c] %@", prefix)).firstMatch
        }
        // The exporter starts in this app's ExportFixture. In #20 the Save
        // button was disabled there. Explicitly browse to another app's
        // real, writable directory, just as a user would in Files.
        let storage = folderNamed("StorageFixture")
        if !storage.exists {
            tap(up)
            let parent = XCTNSPredicateExpectation(predicate: NSPredicate(
                format: "exists == true AND label != %@", "RepoSwitch"), object: up)
            XCTAssertEqual(XCTWaiter.wait(for: [parent], timeout: 20), .completed, "Expected On My iPhone parent")
            if !storage.exists { tap(up) }
        }
        tap(storage)
        tap(folderNamed("AskExportTarget"))
        let title = nav.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "AskExportTarget")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 20), "Expected chosen external destination in Files")
    }

    @MainActor private func waitForStatus(_ message: String, in app: XCUIApplication) {
        let status = app.descendants(matching: .any).matching(identifier: "transferMessage").firstMatch
        let predicate = NSPredicate(format: "label CONTAINS %@", message)
        let changed = XCTNSPredicateExpectation(predicate: predicate, object: status)
        let result = XCTWaiter.wait(for: [changed], timeout: 35)
        guard result == .completed else {
            // A tap on an overlapping remote bar item is not a cancellation.
            // Report the complete fixture tree instead of treating dismissal as success.
            XCTFail("No confirmed transfer callback: \(message). Fixture hierarchy:\n\(app.debugDescription)")
            return
        }
    }

    @MainActor private func launchAskMode() -> XCUIApplication {
        let app = launch(["-downloadFixture"])
        tap(app.buttons["settings"])
        let ask = app.buttons["Спрашивать каждый раз"]
        tap(ask)
        let hidden = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                              object: app.buttons["pickFolder"])
        XCTAssertEqual(XCTWaiter.wait(for: [hidden], timeout: 10), .completed, "Ask mode must hide the fixed folder")
        tap(app.navigationBars["Настройки"].buttons["BackButton"])
        openRelease(app)
        return app
    }

    @MainActor func testAskCancelProducesNoFile() {
        let app = launchAskMode()
        tap(app.buttons["asset-13"])
        expectExport(app, save: false)
        waitForStatus("Сохранение отменено", in: app)
    }

    @MainActor func testAskSaveProducesOnlyOneExternalFile() {
        let app = launchAskMode()
        tap(app.buttons["asset-12"])
        chooseExternalExportTarget(app)
        expectExport(app, save: true)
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
        XCTAssertTrue(open.waitForExistence(timeout: 30))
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
        XCTAssertTrue(open.waitForExistence(timeout: 30))
        // From RepoSwitch/FolderTest go to RepoSwitch and then On My iPhone.
        let up = nav.buttons["BackButton"]
        tap(up)
        let parentReady = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND label != %@", "RepoSwitch"), object: up)
        XCTAssertEqual(XCTWaiter.wait(for: [parentReady], timeout: 20), .completed)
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
