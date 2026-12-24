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
            let capture = XCTAttachment(screenshot: app.screenshot())
            capture.name = "Native-Open-unavailable"
            capture.lifetime = .keepAlways
            add(capture)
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
        // #30 logged these actual remote controls as Cell, including
        // "StorageFixture, Container" and "AskExportTarget, Folder".
        // Avoid .any descendants and title-button debug snapshot retries.
        func namedCell(_ name: String) -> XCUIElement {
            // The comma is the delimiter before Files' localized type
            // suffix. This matches the exact name, never another prefix.
            files.cells.matching(NSPredicate(format: "label == %@ OR label BEGINSWITH %@", name, name + ",")).firstMatch
        }
        let target = namedCell(targetName)
        let marker = namedCell(targetName + "-Marker")
        let storage = namedCell("StorageFixture")
        let local = files.cells.matching(NSPredicate(format:
            "label IN %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@",
            ["On My iPhone", "На iPhone"], "On My iPhone,", "На iPhone,")).firstMatch
        // Each destination has a unique visible child folder created by CI.
        // Confirm that exact child after a real navigation tap instead of
        // querying a remote title button that may not be exposed. A separate
        // on-disk oracle also requires the exact destination and bytes.
        func enterTarget() -> Bool {
            target.tap()
            guard marker.waitForExistence(timeout: 40) else {
                let capture = XCTAttachment(screenshot: app.screenshot())
                capture.name = "Missing-destination-marker"
                capture.lifetime = .keepAlways
                add(capture)
                XCTFail("Expected visible marker in StorageFixture/\(targetName)")
                return false
            }
            return true
        }

        for _ in 0..<7 {
            if marker.exists { return true }
            if target.exists && target.isHittable { return enterTarget() }
            if storage.exists && storage.isHittable {
                storage.tap()
                guard target.waitForExistence(timeout: 60), target.isHittable else {
                    XCTFail("Expected \(targetName) in StorageFixture")
                    return false
                }
                return enterTarget()
            }
            if local.exists && local.isHittable {
                local.tap()
                guard storage.waitForExistence(timeout: 60) else {
                    XCTFail("Expected StorageFixture in On My iPhone")
                    return false
                }
                continue
            }
            guard up.exists, up.isHittable else { break }
            let previous = up.label
            print("Files navigation: backing out via \(previous)")
            up.tap()
            // The awaited storage cell is a concrete destination, not a
            // broad remote hierarchy or potentially stale title snapshot.
            if previous == "On My iPhone" || previous == "На iPhone" {
                guard storage.waitForExistence(timeout: 60) else {
                    XCTFail("Expected StorageFixture after opening On My iPhone")
                    return false
                }
            } else {
                let changed = XCTNSPredicateExpectation(predicate: NSPredicate(
                    format: "exists == false OR label != %@", previous), object: up)
                guard XCTWaiter.wait(for: [changed], timeout: 45) == .completed else {
                    XCTFail("Expected completed Files navigation")
                    return false
                }
            }
        }
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "Files-navigation-failure"
        capture.lifetime = .keepAlways
        add(capture)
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
        let folder = app.cells.matching(NSPredicate(format: "label IN %@", ["FolderTest", "FolderTest, Folder", "FolderTest, Папка"])).firstMatch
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
        // Give the first real Open picker a deterministic starting folder;
        // the picker still requires genuine external navigation and grant.
        let app = launch(["-downloadFixture", "-folderFixture"])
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
