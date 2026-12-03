import XCTest

/// Quick checks of the setup itself: that the tests reach the app's menu, and that the token
/// arrives through the pasteboard. They change nothing in the app.
final class SmokeTests: UITestCase {
    func testMenuOpens() {
        step("Open the menu") {
            openMenu()
            find("menu.quit", .button)
            find("menu.settings", .button)
        }
        closeMenu()
    }

    func testTokenReachesSettings() {
        step("Open Settings on the Server tab") {
            chooseFromMenu("menu.settings")
            find("settings", .window)
            showSettingsTab("Server")
        }
        step("Paste the token") {
            let field = find("settings.token")
            XCTAssertFalse(pasteboardIsEmpty, "the host script put nothing on the pasteboard")
            pasteAndClear(into: field)
            XCTAssertFalse((field.value as? String ?? "").isEmpty, "the token field is still empty after the paste")
            XCTAssertTrue(pasteboardIsEmpty, "the pasteboard still holds something after the paste")
        }
        // Closed without Done or Test Connection: nothing is stored.
        element("settings", .window).typeKey("w", modifierFlags: .command)
    }
}
