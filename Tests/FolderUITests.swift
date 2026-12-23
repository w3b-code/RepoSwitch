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

    @MainActor private func waitForStatus(_ message: String, in app: XCUIApplication) {
        let status = app.descendants(matching: .any).matching(identifier: "transferMessage").firstMatch
        let predicate = NSPredicate(format: "label CONTAINS %@", message)
        let changed = XCTNSPredicateExpectation(predicate: predicate, object: status)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 35), .completed, "Expected transfer result: \(message)")
    }

    @MainActor func testAskForDestinationHasOnlyOneFinalCopy() {
        let app = launch(["-downloadFixture", "-askFixture"])
        openRelease(app)
        tap(app.buttons["asset-13"])
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "Отменить", "Отмена"])).firstMatch
        tap(cancel)
        waitForStatus("Сохранение отменено", in: app)
        tap(app.buttons["asset-12"])
        let save = app.buttons.matching(NSPredicate(format: "label IN %@", ["Save", "Сохранить"])).firstMatch
        tap(save)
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
