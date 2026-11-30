import XCTest

final class MenuTests: XCTestCase {
    @MainActor
    func testOpenSettingsFromMenuBar() throws {
        let app = XCUIApplication()
        app.launch()
        let menu = app.menuBars.menuBarItems.firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.click()
        let settings = app.buttons["openSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.click()
        let surfaces = app.buttons["settings.surfaces"]
        XCTAssertTrue(surfaces.waitForExistence(timeout: 5))
        surfaces.click()
        XCTAssertTrue(app.checkBoxes["landOnWindowTops"].waitForExistence(timeout: 5))
    }
}
