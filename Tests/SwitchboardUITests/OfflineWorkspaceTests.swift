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

        let position = current.frame.origin
        app.buttons["refresh-quotas"].click()
        XCTAssertTrue(app.staticTexts["workspace-notice"].waitForExistence(timeout: 3))
        XCTAssertEqual(current.label, "Product Studio")
        XCTAssertEqual(current.frame.origin, position)

        let cli = app.radioButtons["CLI"]
        XCTAssertTrue(cli.exists)
        let targetPosition = cli.frame.origin
        cli.click()
        XCTAssertEqual(cli.frame.origin, targetPosition)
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
    func testAddsFirstProjectByFolderPath() throws {
        continueAfterFailure = false
        let files = FileManager.default
        let storage = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: storage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: storage) }
        let project = storage.appendingPathComponent("Example Project", isDirectory: true)
        try files.createDirectory(at: project, withIntermediateDirectories: false)

        let app = XCUIApplication()
        app.launchArguments = ["--english"]
        app.launchEnvironment["SWITCHBOARD_HOME"] = storage.path
        app.launch()
        defer { app.terminate() }

        let projects = app.buttons["nav-projects"]
        XCTAssertTrue(projects.waitForExistence(timeout: 8))
        projects.click()
        let addProject = app.buttons["add-project"]
        XCTAssertTrue(addProject.waitForExistence(timeout: 5))
        addProject.click()

        let path = app.textFields["project-folder-path"]
        XCTAssertTrue(path.waitForExistence(timeout: 3))
        path.click()
        path.typeText(project.path)
        app.buttons["confirm-project-folder"].click()

        XCTAssertTrue(app.staticTexts["Example Project"].firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["chat-input"].exists)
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
