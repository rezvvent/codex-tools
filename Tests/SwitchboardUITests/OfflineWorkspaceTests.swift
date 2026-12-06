import XCTest

final class OfflineWorkspaceTests: XCTestCase {
    @MainActor
    func testOverviewShowsTwoQuotasAndSelectsANewDefault() {
        let app = launchDemo()
        let current = app.descendants(matching: .any)["active-profile"]
        XCTAssertTrue(current.waitForExistence(timeout: 8))
        XCTAssertEqual(current.label, "Personal")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Available")).firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Near limit")).firstMatch.exists)

        let studio = app.buttons["pick-Product Studio"]
        XCTAssertTrue(studio.waitForExistence(timeout: 3))
        studio.click()
        XCTAssertEqual(current.label, "Product Studio")

        app.buttons["refresh-quotas"].click()
        XCTAssertEqual(current.label, "Product Studio")
    }

    @MainActor
    func testCommandPaletteAndProjectNavigation() {
        let app = launchDemo()
        let current = app.descendants(matching: .any)["active-profile"]
        XCTAssertTrue(current.waitForExistence(timeout: 8))

        app.typeKey("k", modifierFlags: .command)
        let search = app.textFields["palette-search"]
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        search.click()
        search.typeText("Product Studio")
        app.buttons["palette-profile-Product Studio"].click()
        XCTAssertEqual(current.label, "Product Studio")

        app.buttons["nav-projects"].click()
        XCTAssertTrue(app.staticTexts["Studio Website"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["nav-overview"].exists)
    }

    @MainActor
    func testBrowsingShowsQuotaWithoutChangingDefaultAndResetOpensAccount() {
        let app = launchDemo()
        let current = app.descendants(matching: .any)["active-profile"]
        XCTAssertTrue(current.waitForExistence(timeout: 8))

        app.buttons["next-profile"].click()
        let preview = app.descendants(matching: .any)["quota-preview-profile"]
        XCTAssertEqual(preview.label, "Product Studio")
        XCTAssertEqual(current.label, "Personal")

        app.buttons["reset-Product Studio"].click()
        let inspector = app.descendants(matching: .any)["inspected-profile"]
        XCTAssertTrue(inspector.waitForExistence(timeout: 3))
        XCTAssertEqual(inspector.label, "Product Studio")
    }

    @MainActor
    func testExhaustedScenarioKeepsItsOwnProfiles() {
        let app = launchDemo()
        let scenario = app.popUpButtons["demo-scenario"]
        XCTAssertTrue(scenario.waitForExistence(timeout: 8))
        scenario.click()
        let exhausted = app.menuItems["Quota exhausted"]
        XCTAssertTrue(exhausted.waitForExistence(timeout: 3))
        exhausted.click()

        let current = app.descendants(matching: .any)["active-profile"]
        XCTAssertTrue(current.exists)
        XCTAssertEqual(current.label, "Personal")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", "Exhausted")).firstMatch.exists)

        app.buttons["nav-accounts"].click()
        XCTAssertTrue(app.textFields["account-search"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Product Studio"].firstMatch.exists)
    }

    @MainActor
    private func launchDemo() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--english"]
        app.launch()
        return app
    }
}
