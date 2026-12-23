import XCTest

final class FolderUITests: XCTestCase {
    @MainActor
    func testOpenFolderAndRestoreSelection() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-folderFixture", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let settings = app.buttons["settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        let choose = app.buttons["pickFolder"]
        XCTAssertTrue(choose.waitForExistence(timeout: 10))
        choose.tap()

        // This is the actual Files UI. Do not synthesize a delegate callback.
        let open = app.buttons.matching(NSPredicate(format: "label IN %@", ["Open", "Открыть"])).firstMatch
        guard open.waitForExistence(timeout: 25) else {
            XCTFail("Files did not open. \(app.debugDescription)")
            return
        }
        let folder = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'FolderTest'")).firstMatch
        if !open.isEnabled && folder.exists { folder.tap() }
        XCTAssertTrue(open.isEnabled)
        open.tap()
        let destination = app.staticTexts["destination"]
        let selected = NSPredicate(format: "label CONTAINS 'FolderTest'")
        let changed = XCTNSPredicateExpectation(predicate: selected, object: destination)
        guard XCTWaiter.wait(for: [changed], timeout: 15) == .completed else {
            XCTFail("No selection after Open. \(app.debugDescription)")
            return
        }
        app.terminate()
        app.launch()
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        XCTAssertTrue(destination.waitForExistence(timeout: 10))
        XCTAssertTrue(selected.evaluate(with: destination))
    }
}
