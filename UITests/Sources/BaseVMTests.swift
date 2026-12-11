import XCTest

/// Not a test of the app: one step of preparing the base VM (see Scripts/ui-test/README.md).
/// It turns on Full Disk Access for the installed app in System Settings, the way a person
/// would. macOS keeps that for the app's signature, so later builds have it too.
final class BaseVMTests: UITestCase {
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.systempreferences")

    func testGrantFullDiskAccess() throws {
        step("Open Full Disk Access in System Settings from the app's menu") {
            chooseFromMenu("menu.fullDiskAccess")
            XCTAssertTrue(settings.windows.firstMatch.waitForExistence(timeout: 30), "System Settings didn't open")
        }
        // System Settings names each row's switch after the program: "<name>_Toggle".
        let toggle = settings.switches["PBSMackup_Toggle"]
        step("Switch on PBS Mackup") {
            XCTAssertTrue(toggle.waitForExistence(timeout: 30), "System Settings doesn't list the app under Full Disk Access")
            if !isOn(toggle) { click(toggle) }
        }
        step("Confirm") {
            // macOS asks the user to confirm with the login password. The test user has none,
            // so the field stays empty and only the button is pressed.
            let confirm = settings.buttons["Modify Settings"]
            if confirm.waitForExistence(timeout: 15) {
                click(confirm)
                wait("the confirmation to close", timeout: 20) { !confirm.exists }
            }
            // It then offers to restart the app; the test does that itself below.
            let later = settings.buttons["Later"]
            if later.waitForExistence(timeout: 5) { click(later) }
            wait("the switch to stay on", timeout: 15) { self.isOn(toggle) }
        }
        settings.terminate()
        step("The app has Full Disk Access after a restart") {
            app.terminate()
            app.activate()
            openMenu()
            wait("the Full Disk Access row to be gone from the menu", timeout: 30) { !self.element("menu.fullDiskAccess").exists }
        }
        closeMenu()
    }

    /// A switch's value is 1 or 0, as a number or as text depending on the control.
    private func isOn(_ toggle: XCUIElement) -> Bool { "\(toggle.value ?? "")" == "1" }
}
