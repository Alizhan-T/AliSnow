import XCTest

final class MenuTests: XCTestCase {
    @MainActor
    func testOpenSettingsFromMenuBar() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        // SwiftUI exposes the status item under the weather symbol’s localized name.
        let menu = app.descendants(matching: .statusItem).element
        XCTAssertTrue(menu.waitForExistence(timeout: 10), app.debugDescription)
        menu.click()
        let settings = app.buttons["openSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5), app.debugDescription)
        settings.click()
        let surfaces = app.buttons["settings.surfaces"]
        XCTAssertTrue(surfaces.waitForExistence(timeout: 5))
        surfaces.click()
        XCTAssertTrue(app.descendants(matching: .any)["landOnWindowTops"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
    }
}
