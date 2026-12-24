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

    /// Cancel the actual native Files presentation using its supported sheet
    /// dismissal gesture. The previous iOS 26 accessibility "Cancel" Other
    /// overlapped the real navigation More button; a tap there did not
    /// prove cancellation. Our presented page sheet exposes a grabber.
    @MainActor private func cancelDownloadPicker(_ app: XCUIApplication) {
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let browse = app.otherElements["Browse View (Picker)"]
        XCTAssertTrue(nav.waitForExistence(timeout: 90))
        XCTAssertTrue(browse.waitForExistence(timeout: 60))
        let before = XCTAttachment(screenshot: app.screenshot())
        before.name = "Folder-cancel-before-gesture"
        before.lifetime = .keepAlways
        add(before)
        // The page sheet's grabber sits just above its navigation bar.
        // Derive coordinates from the real sheet, not a remote proxy.
        let frame = nav.frame
        let appFrame = app.frame
        XCTAssertGreaterThan(frame.minY - appFrame.minY, 35, "Expected dismissible Files page sheet")
        XCTAssertLessThan(frame.minY - appFrame.minY, 250, "Expected top sheet grabber")
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let grabber = origin.withOffset(CGVector(dx: frame.midX - appFrame.minX,
                                                 dy: frame.minY - appFrame.minY - 9))
        let below = origin.withOffset(CGVector(dx: frame.midX - appFrame.minX,
                                               dy: appFrame.height * 0.75))
        print("Dismissing native Files page sheet via grabber, navigation frame=\(frame)")
        grabber.press(forDuration: 0.15, thenDragTo: below)
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: browse)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 45), .completed, "Actual Files browser must dismiss")
    }

    @MainActor private func confirmDownloadFolder(_ app: XCUIApplication) {
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let open = nav.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "Открыть"])).firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "exists == true AND hittable == true AND enabled == true"), object: open)
        guard XCTWaiter.wait(for: [ready], timeout: 60) == .completed else {
            print("Folder picker navigation: \(nav.buttons.allElementsBoundByIndex.map { $0.label })")
            XCTFail("Files Open unavailable in selected external folder")
            return
        }
        open.tap()
    }

    @MainActor private func chooseExternalDownloadTarget(_ app: XCUIApplication, targetName: String) -> Bool {
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let files = app.otherElements["Browse View (Picker)"]
        guard nav.waitForExistence(timeout: 90), files.waitForExistence(timeout: 60) else {
            XCTFail("Expected external Files folder browser")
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
        let title = nav.buttons.matching(NSPredicate(format: "label BEGINSWITH[c] %@", targetName)).firstMatch
        let target = folderNamed(targetName)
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
                XCTAssertTrue(confirmed, "Expected \(targetName) title")
                return confirmed
            }
            if storage.exists && storage.isHittable {
                tap(storage)
                guard target.waitForExistence(timeout: 60) else {
                    XCTFail("Expected \(targetName) in StorageFixture")
                    return false
                }
                tap(target)
                let confirmed = title.waitForExistence(timeout: 55)
                XCTAssertTrue(confirmed, "Expected \(targetName) title")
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
        XCTFail("Could not reach StorageFixture/\(targetName); refusing to save elsewhere.")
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
            if nav.exists { print("Files navigation: \(nav.buttons.allElementsBoundByIndex.map { $0.label })") }
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = "Folder-transfer-failure"
            attachment.lifetime = .keepAlways
            add(attachment)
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
        cancelDownloadPicker(app)
        waitForStatus("Скачивание отменено. Файл не загружался.", in: app)
        // The actual native sheet was dismissed, and the transfer must
        // release the controls. CI also proves zero files and zero byte fetches.
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"),
                                              object: app.buttons["asset-12"])
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 30), .completed, "Cancellation must release download controls")
    }

    @MainActor func testAskSaveProducesOnlyOneExternalFile() {
        let app = launchAskMode()
        tap(app.buttons["asset-12"])
        guard chooseExternalDownloadTarget(app, targetName: "AskExportTarget") else { return }
        confirmDownloadFolder(app)
        waitForStatus("Скачано · RepoSwitchSaveTest.txt", in: app)
        waitForStatus("AskExportTarget", in: app)
        // Ask must not turn its transient selection into a fixed destination.
        tap(app.buttons["settings"])
        XCTAssertFalse(app.buttons["pickFolder"].exists, "Mode must remain Ask after direct save")
        // The workflow checks both sandbox filesystems and the private staging
        // directory after this real Files cancel/folder selection (not a synthetic callback).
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
        // Files remembers its previous location; the preceding Ask test
        // leaves it in StorageFixture. Navigate semantically from any
        // current folder, rather than assuming two Back taps.
        guard chooseExternalDownloadTarget(app, targetName: "ExternalFolderTest") else { return }
        confirmDownloadFolder(app)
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
    @MainActor private func launchFilesProbe() -> XCUIApplication {
        let app = launch(["-downloadFixture"])
        tap(app.buttons["settings"])
        let disclosure = app.buttons["filesDiagnostic"]
        if !app.buttons["probeOpen"].exists { tap(disclosure) }
        XCTAssertTrue(app.buttons["probeOpen"].waitForExistence(timeout: 20))
        return app
    }

    @MainActor private func waitForProbeStatus(_ text: String, or alternative: String? = nil, in app: XCUIApplication) {
        let status = app.staticTexts["filesProbeStatus"]
        let predicate: NSPredicate
        if let alternative {
            predicate = NSPredicate(format: "exists == true AND (label CONTAINS %@ OR label CONTAINS %@)", text, alternative)
        } else {
            predicate = NSPredicate(format: "exists == true AND label CONTAINS %@", text)
        }
        let finished = XCTNSPredicateExpectation(predicate: predicate, object: status)
        guard XCTWaiter.wait(for: [finished], timeout: 75) == .completed else {
            let capture = XCTAttachment(screenshot: app.screenshot())
            capture.name = "Files-probe-failure"
            capture.lifetime = .keepAlways
            add(capture)
            XCTFail("No native result for diagnostic; last status: \(status.exists ? status.label : "<absent>")")
            return
        }
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: nav)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 45), .completed, "Actual native panel must dismiss")
    }

    @MainActor func testDiagnosticNativeOpenButtonReturnsGrantAndWritesActualBytes() {
        let app = launchFilesProbe()
        tap(app.buttons["probeOpen"])
        guard chooseExternalDownloadTarget(app, targetName: "NativeOpenTarget") else { return }
        confirmDownloadFolder(app)
        waitForProbeStatus("Открыть: подтверждено, запись и чтение прошли.", in: app)
        XCTAssertTrue(app.buttons["probeSave"].isEnabled)
    }

    @MainActor func testDiagnosticNativeSaveButtonExportsActualBytes() {
        let app = launchFilesProbe()
        tap(app.buttons["probeSave"])
        guard chooseExternalDownloadTarget(app, targetName: "NativeSaveTarget") else { return }
        let nav = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let save = nav.buttons.matching(NSPredicate(format: "label IN %@ OR identifier IN %@", ["Save", "Сохранить"], ["SaveButton", "DOCSaveButton"])).firstMatch
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(
            format: "exists == true AND hittable == true AND enabled == true"), object: save)
        guard XCTWaiter.wait(for: [ready], timeout: 60) == .completed else {
            let capture = XCTAttachment(screenshot: app.screenshot())
            capture.name = "Native-Save-unavailable"
            capture.lifetime = .keepAlways
            add(capture)
            XCTFail("Native Save button not tappable in verified external folder")
            return
        }
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Native-Save-before-tap"
        capture.lifetime = .keepAlways
        add(capture)
        save.tap()
        // Some exporters grant write but not subsequent read. A confirmed
        // native result is mandatory; the independent host filesystem oracle
        // verifies exact bytes, single destination, and no private copy.
        waitForProbeStatus("Сохранить: подтверждено и проверены байты.", or:
                           "Сохранить: системное подтверждение есть, но содержимое проверить не удалось.", in: app)
        XCTAssertTrue(app.buttons["probeOpen"].isEnabled)
    }

    @MainActor func testLocalDownloadsFallbackDoesNotRequireNativePicker() {
        let app = launch(["-downloadFixture"])
        tap(app.buttons["settings"])
        tap(app.buttons["Спрашивать каждый раз"])
        tap(app.buttons["localDownloadsFallback"])
        waitForValue("Downloads", on: app.buttons["pickFolder"])
        app.terminate()
        app.launch()
        tap(app.buttons["settings"])
        waitForValue("Downloads", on: app.buttons["pickFolder"])
        tap(app.navigationBars["Настройки"].buttons["BackButton"])
        openRelease(app)
        tap(app.buttons["asset-14"])
        waitForStatus("Скачано · RepoSwitchLocalTest.txt", in: app)
        waitForStatus("Downloads", in: app)
    }
}
