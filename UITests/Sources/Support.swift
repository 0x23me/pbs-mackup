import AppKit
import XCTest

/// What the host script hands to the tests, as environment variables it writes into the
/// `.xctestrun` file. None of them is secret: the API token comes through the pasteboard.
enum Parameters {
    private static let environment = ProcessInfo.processInfo.environment

    static let bundleID = environment["UITEST_BUNDLE_ID"] ?? "me.0x23.pbs-mackup"
    static var repository: String { get throws { try value("UITEST_REPOSITORY") } }
    static var namespace: String { get throws { try value("UITEST_NAMESPACE") } }
    static var backupName: String { get throws { try value("UITEST_BACKUP_NAME") } }
    /// "backup" takes the test folder away before journey 2's backup, to check that a failing
    /// run is reported as one.
    static let breakAt = environment["UITEST_BREAK"] ?? ""

    private static func value(_ name: String) throws -> String {
        guard let value = environment[name], !value.isEmpty else { throw Missing(name: name) }
        return value
    }

    struct Missing: Error, CustomStringConvertible {
        let name: String
        var description: String { "\(name) is not set; run the tests through Scripts/ui-test/run" }
    }
}

/// Base of all UI tests: attaches to the installed app and finds its controls by identifier.
@MainActor
class UITestCase: XCTestCase {
    static let app = XCUIApplication(bundleIdentifier: Parameters.bundleID)
    var app: XCUIApplication { Self.app }

    /// True for a class whose tests build on each other. After its first failure the later
    /// tests skip, so the result names the failure that mattered.
    class var stopsAfterFirstFailure: Bool { false }
    /// Kept in a file named after the run: the test runner starts anew after a failed test, so
    /// a variable wouldn't survive.
    private static let failureNote = FileManager.default.temporaryDirectory
        .appendingPathComponent("pbs-mackup-uitest-failed-\((try? Parameters.backupName) ?? "run")")
    private static var firstFailure: String? {
        get { try? String(contentsOf: failureNote, encoding: .utf8) }
        set { try? newValue?.write(to: failureNote, atomically: true, encoding: .utf8) }
    }

    override func setUp() async throws {
        continueAfterFailure = false
        if Self.stopsAfterFirstFailure, let earlier = Self.firstFailure {
            throw XCTSkip("skipped because \(earlier) failed")
        }
        // Starts the app if it isn't running, and leaves a running one as it is.
        app.activate()
    }

    override func tearDown() async throws {
        guard failed else { return }
        add(screenshot("at the failure"))
        // What the app showed, as the tests see it: the first thing to read when a control
        // wasn't found.
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "element tree at the failure"
        tree.lifetime = .keepAlways
        add(tree)
        if Self.firstFailure == nil { Self.firstFailure = name }
    }

    /// Whether this test has failed so far.
    var failed: Bool {
        guard let run = testRun else { return false }
        return run.failureCount + run.unexpectedExceptionCount > 0
    }

    // MARK: Steps and screenshots

    /// One named step of a journey. The result bundle lists the steps by name, each with a
    /// screenshot taken when it ended.
    @discardableResult
    func step<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        try XCTContext.runActivity(named: name) { activity in
            let result = try body()
            activity.add(screenshot(name))
            return result
        }
    }

    func screenshot(_ name: String) -> XCTAttachment {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        return attachment
    }

    // MARK: Finding controls

    /// The element with this accessibility identifier, anywhere in the app. Doesn't wait.
    func element(_ id: String, _ type: XCUIElement.ElementType = .any) -> XCUIElement {
        app.descendants(matching: type).matching(identifier: id).firstMatch
    }

    /// Waits for the element with this identifier and fails the test if it doesn't appear.
    @discardableResult
    func find(_ id: String, _ type: XCUIElement.ElementType = .any, timeout: TimeInterval = 10,
              file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let found = element(id, type)
        XCTAssertTrue(found.waitForExistence(timeout: timeout), "\(id) did not appear within \(Int(timeout)) s", file: file, line: line)
        return found
    }

    /// Waits until the control can be pressed, then clicks it.
    func press(_ id: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        let control = find(id, timeout: timeout, file: file, line: line)
        // Enabled is the test; "hittable" is wrong for some controls, such as a window's bottom bar.
        wait("\(id) can be pressed", timeout: timeout, file: file, line: line) { control.isEnabled && !control.frame.isEmpty }
        click(control)
    }

    /// Clicks the middle of an element, by position. A click aimed at the element itself makes
    /// XCUITest deal with any notification banner near it first, which closes the menu; macOS
    /// has no command to keep banners away on the test Mac.
    func click(_ target: XCUIElement) {
        target.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
    }

    /// The text of a label: SwiftUI puts it in the value, AppKit in the label.
    func text(_ id: String) -> String {
        let found = element(id)
        guard found.exists else { return "" }
        if let value = found.value as? String, !value.isEmpty { return value }
        return found.label
    }

    /// Polls until the condition holds and fails the test if it doesn't in time.
    func wait(_ what: String, timeout: TimeInterval, every interval: TimeInterval = 0.5,
              file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end {
                XCTFail("waited \(Int(timeout)) s for: \(what)", file: file, line: line)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(interval))
        }
    }

    // MARK: The menu

    /// Opens the menu bar panel through the app's status item. The panel is not a window, so
    /// its Quit row tells whether it is open.
    func openMenu(file: StaticString = #filePath, line: UInt = #line) {
        let quit = element("menu.quit", .button)
        if quit.exists && quit.isHittable { return }
        let item = app.statusItems.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 20), "the app has no menu bar item", file: file, line: line)
        click(item)
        if !quit.waitForExistence(timeout: 5) {
            // The first click can land while the item is still being laid out.
            click(item)
        }
        wait("the menu to open", timeout: 10, file: file, line: line) { quit.exists && quit.isHittable }
    }

    func closeMenu() {
        let quit = element("menu.quit", .button)
        if quit.exists && quit.isHittable { click(app.statusItems.firstMatch) }
    }

    /// Opens the menu and presses one of its rows, e.g. `menu.settings`.
    func chooseFromMenu(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        openMenu(file: file, line: line)
        press(id, file: file, line: line)
    }

    // MARK: Settings and file panels

    /// Shows one of the Settings window's tabs, named as the user sees it, and waits for a
    /// control of that tab. A click that lands while the window is still opening misses the
    /// tab, so it is tried again.
    func showSettingsTab(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        let shows = ["What to Back Up": ["settings.addFolder"], "Server": ["settings.repository"],
                     "Encryption Key": ["settings.createKey", "settings.saveRecoveryFile"],
                     "About": ["settings.about.version"]][title] ?? []
        let window = find("settings", .window, file: file, line: line)
        let tab = window.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR title == %@", title, title)).firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "Settings has no tab \(title)", file: file, line: line)
        for _ in 0..<4 {
            click(tab)
            let end = Date().addingTimeInterval(4)
            while Date() < end {
                if shows.contains(where: { element($0).exists }) { return }
                RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            }
        }
        XCTFail("the tab \(title) didn't show its controls", file: file, line: line)
    }

    /// Replaces a text field's content. Pasted rather than typed, so the keyboard layout and
    /// autocorrection can't change it; checked afterwards.
    func fill(_ id: String, with value: String, file: StaticString = #filePath, line: UInt = #line) {
        let field = find(id, file: file, line: line)
        field.click()
        field.typeKey("a", modifierFlags: .command)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        field.typeKey("v", modifierFlags: .command)
        NSPasteboard.general.clearContents()
        XCTAssertEqual(field.value as? String, value, "\(id) doesn't hold what was entered", file: file, line: line)
    }

    /// A text with this content inside an element, e.g. a row's name in a table.
    func label(_ content: String, in container: XCUIElement) -> XCUIElement {
        container.descendants(matching: .staticText).matching(NSPredicate(format: "label == %@ OR value == %@", content, content)).firstMatch
    }

    /// Answers an open or save panel with a folder: Go to Folder, the path, then the panel's
    /// default button, named as it is in this panel ("Save", "Back Up").
    func choose(_ folder: URL, inPanelWithButton title: String, file: StaticString = #filePath, line: UInt = #line) {
        let confirm = app.buttons[title].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 15), "no file panel with a \(title) button", file: file, line: line)
        app.typeKey("g", modifierFlags: [.command, .shift])
        // The Go to Folder sheet takes the keyboard; Return goes there and closes the sheet.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        app.typeText(folder.path + "\n")
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        wait("the \(title) button", timeout: 15, file: file, line: line) { confirm.isEnabled && confirm.isHittable }
        click(confirm)
        wait("the file panel to close", timeout: 15, file: file, line: line) { !confirm.exists }
    }

    // MARK: The pasteboard

    /// Pastes what is on the pasteboard into the field and empties the pasteboard right after.
    /// A paste leaves only the keystroke in the test's activity log, where typing would leave
    /// the text.
    func pasteAndClear(into field: XCUIElement) {
        field.click()
        field.typeKey("v", modifierFlags: .command)
        NSPasteboard.general.clearContents()
    }

    var pasteboardIsEmpty: Bool {
        (NSPasteboard.general.string(forType: .string) ?? "").isEmpty
    }
}
