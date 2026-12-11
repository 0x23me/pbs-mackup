import AppKit
import XCTest

/// A whole-home restore with updates on. Not a journey that runs through: a restore needs a
/// person at the screen (the helper under Login Items, an administrator's go-ahead, logging in
/// again), and the logout ends the session the tests run in. Scripts/update-test/restore runs
/// these one at a time and says what the person does in between. Each starts from what the one
/// before left; the app is installed as the older of two builds and not set up.
final class RestoreUpdateTests: UITestCase {
    private static let environment = ProcessInfo.processInfo.environment
    private static let root = URL(fileURLWithPath: environment["UITEST_UPDATE_ROOT"] ?? "/tmp/pbs-mackup-update")
    private static let versions = (environment["UITEST_UPDATE_VERSIONS"] ?? "").split(separator: " ").map(String.init)
    private static let installed = URL(fileURLWithPath: "/Applications/PBSMackup.app")
    /// How long a person gets for a step at the screen.
    private static let person: TimeInterval = 600

    /// Leaves the app as it is: for the host script to look at the screen.
    override func setUp() async throws {
        continueAfterFailure = false
        if name.contains("test00") { return }
        try await super.setUp()
    }

    /// Nothing but a picture of the screen, for the person running the steps.
    func test00Look() throws {
        add(screenshot("the screen"))
    }

    /// What System Settings and the system's password box show, as the tests see them.
    func test00Tree() throws {
        for id in ["com.apple.systempreferences", "com.apple.SecurityAgent", "com.apple.loginwindow", "com.apple.UserNotificationCenter"] {
            let other = XCUIApplication(bundleIdentifier: id)
            let tree = XCTAttachment(string: other.state == .notRunning ? "not running" : other.debugDescription)
            tree.name = "tree of \(id)"
            tree.lifetime = .keepAlways
            add(tree)
        }
        add(screenshot("the screen"))
    }

    // MARK: Before the restore

    /// Like the first journey, but the whole home folder stays in the list: it is what a restore
    /// brings back.
    func test01SetUp() throws {
        let repository = try Parameters.repository, namespace = try Parameters.namespace, name = try Parameters.backupName
        step("Open Settings from the menu") {
            openMenu()
            XCTAssertTrue(find("menu.settings", .button).label.hasPrefix("Set Up"), "the app is already set up: the run didn't start from a fresh Mac")
            press("menu.settings")
            find("settings", .window)
        }
        step("The home folder is what gets backed up") {
            showSettingsTab("What to Back Up")
            let home = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier == 'settings.removeFolder' AND label CONTAINS 'your home folder'")).firstMatch
            XCTAssertTrue(home.waitForExistence(timeout: 15), "the list doesn't start with the home folder")
        }
        step("Fill in the server") {
            showSettingsTab("Server")
            let token = find("settings.token")
            XCTAssertFalse(pasteboardIsEmpty, "the host script put nothing on the pasteboard")
            pasteAndClear(into: token)
            XCTAssertFalse((token.value as? String ?? "").isEmpty, "the token field is still empty after the paste")
            fill("settings.repository", with: repository)
            fill("settings.namespace", with: namespace)
            fill("settings.backupName", with: name)
        }
        step("Test the connection") {
            press("settings.testConnection")
            let trust = element("trustServer", .button)
            wait("the server's answer", timeout: 90) {
                if trust.exists && trust.isHittable { click(trust) }
                return !text("settings.message").isEmpty
            }
            XCTAssertEqual(text("settings.message"), "The server accepted the connection.")
        }
        step("Create a key from the prompt") {
            // With no key yet, the accepted connection asks for one and shows the Encryption Key tab.
            press("keyPrompt.create", timeout: 15)
            find("settings.saveRecoveryFile", timeout: 60)
            XCTAssertEqual(text("settings.keyMessage"), "")
        }
        try step("Save the recovery file") {
            try FileManager.default.createDirectory(at: TestFolder.recovery, withIntermediateDirectories: true)
            press("settings.saveRecoveryFile")
            choose(TestFolder.recovery, inPanelWithButton: "Save")
            wait("the recovery file to be written", timeout: 30) { FileManager.default.fileExists(atPath: self.recoveryFile(name).path) }
            let stored = find("settings.recoveryStored")
            wait("the recovery copy to count as saved", timeout: 30) { stored.isEnabled }
            click(stored)
        }
        step("Finish with Done") {
            press("settings.done", timeout: 30)
            wait("the Settings window to close", timeout: 15) { !self.element("settings", .window).exists }
        }
        closeMenu()
    }

    /// The second launch asks; the answer is to check, not to install by itself.
    func test02AgreeToChecks() throws {
        step("Quit and open the app again") {
            quitFromMenu()
            app.activate()
        }
        step("Check Automatically") {
            let check = app.buttons["Check Automatically"].firstMatch
            XCTAssertTrue(check.waitForExistence(timeout: 60), "no question about checking for updates at the second launch")
            click(check)
            wait("the question to go away", timeout: 15) { !check.exists }
        }
    }

    func test03BackUp() throws {
        step("Back up the home folder") {
            openMenu()
            wait("a backup that runs by itself to end", timeout: 3600, every: 2) { self.element("menu.backUpNow", .button).exists }
            let before = text("status.lastBackup")
            press("menu.backUpNow", timeout: 30)
            let running = element("menu.cancelBackup", .button), idle = element("menu.backUpNow", .button)
            wait("the backup to start", timeout: 90, every: 0.1) { running.exists || self.text("status.lastBackup") != before }
            wait("the backup to end", timeout: 3600, every: 2) { idle.exists }
            wait("the menu to show how the backup ended", timeout: 30) {
                self.text("status.lastBackup") != before || self.text("status.headline") != "Backups are up to date"
            }
            XCTAssertEqual(text("status.headline"), "Backups are up to date", "the app says: \(text("status.detail"))")
            XCTAssertTrue(text("status.lastBackup").hasPrefix("Last backup:"), text("status.lastBackup"))
        }
        closeMenu()
    }

    // MARK: The restore

    /// With an update found and waiting, the helper isn't allowed. After Remind Me Later it is,
    /// and System Settings opens for the person to turn it on.
    func test04AnUpdateHoldsTheRestoreBack() throws {
        try serve(1)
        step("A check that is due finds the update") {
            quitFromMenu()
            setLastCheck(Date().addingTimeInterval(-86400))
            app.activate()
            openMenu()
            let row = find("menu.updateAvailable", .button, timeout: 180)
            XCTAssertTrue(row.label.contains("Update available: \(Self.versions[1])"), "the row says: \(row.label)")
        }
        step("The restore helper isn't allowed while the update waits") {
            press("menu.restore")
            find("restore", .window)
            press("restore.allowHelper", timeout: 30)
            find("restore.updateWaits")
        }
        step("Show Update, then Remind Me Later") {
            press("restore.showUpdate")
            let later = app.buttons["Remind Me Later"].firstMatch
            XCTAssertTrue(later.waitForExistence(timeout: 30), "Show Update didn't bring up the update")
            click(later)
            wait("the update's window to close", timeout: 15) { !later.exists }
        }
        step("Now the helper is allowed: System Settings opens for the person") {
            app.activate()
            press("restore.allowHelper", timeout: 30)
            wait("the note about the update to go", timeout: 15) { !self.element("restore.updateWaits").exists }
            RunLoop.current.run(until: Date().addingTimeInterval(3))
        }
    }

    /// From the helper turned on to "Log out to finish". The person allows the search as an
    /// administrator when macOS asks.
    func test05FindAndRestore() throws {
        let name = try Parameters.backupName
        let window = step("The helper is on") {
            if !element("restore", .window).exists { chooseFromMenu("menu.restore") }
            let window = find("restore", .window)
            // The test Mac's account has no password, so the tests can stand in for the person
            // at the screen: the switch under Login Items, then the password sheet.
            if !helperIsLoaded {
                let settings = XCUIApplication(bundleIdentifier: "com.apple.systempreferences")
                settings.activate()
                let helper = settings.switches["background-switch-PBSMackup"].firstMatch
                XCTAssertTrue(helper.waitForExistence(timeout: 30), "System Settings doesn't show PBS Mackup under Login Items")
                if !confirmPasswordBox() && (helper.value as? String) != "1" { click(helper) }
            }
            wait("PBS Mackup to be turned on under Login Items", timeout: Self.person, every: 2) {
                self.confirmPasswordBox()
                return self.helperIsLoaded
            }
            // The window reads the helper's state again when the app comes to the front.
            wait("the window to show the helper as on", timeout: 60, every: 3) {
                self.app.activate()
                return !self.element("restore.allowHelper").exists
            }
            return window
        }
        step("Enter the token and choose the recovery copy of the key") {
            XCTAssertFalse(pasteboardIsEmpty, "the host script put nothing on the pasteboard")
            let token = window.secureTextFields.firstMatch
            XCTAssertTrue(token.waitForExistence(timeout: 10), "the restore window has no token field")
            pasteAndClear(into: token)
            click(window.buttons["Choose…"].firstMatch)
            choose(recoveryFile(name), inPanelWithButton: "Open")
        }
        step("Find Backups; the person allows it as an administrator") {
            let search = window.buttons["Find Backups"].firstMatch
            wait("Find Backups can be pressed", timeout: 15) { search.exists && search.isEnabled }
            click(search)
            let restore = window.buttons["Restore…"].firstMatch
            wait("a backup to be found", timeout: Self.person, every: 2) {
                self.confirmPasswordBox()
                return restore.exists && restore.isEnabled
            }
        }
        step("Restore") {
            click(window.buttons["Restore…"].firstMatch)
            let confirm = app.buttons["Restore"].firstMatch
            XCTAssertTrue(confirm.waitForExistence(timeout: 15), "no question before the restore")
            click(confirm)
            wait("the restore to start", timeout: Self.person, every: 2) {
                self.confirmPasswordBox()
                return self.shows("Restoring your home folder") || self.shows("Log out to finish")
            }
        }
        step("Wait for the restore") {
            wait("the restore to end", timeout: 7200, every: 5) { !self.shows("Restoring your home folder") }
            XCTAssertTrue(shows("Log out to finish"), "the restore didn't end at Log out to finish")
        }
    }

    /// While the restore waits for the logout, a check that is due doesn't run, and one the
    /// person asks for doesn't either.
    func test06ADueCheckDoesNotRun() throws {
        let before = feedRequests
        step("Open the app again with a check due") {
            quitFromMenu()
            setLastCheck(Date().addingTimeInterval(-86400))
            app.activate()
            openMenu()
            closeMenu()
            RunLoop.current.run(until: Date().addingTimeInterval(90))
            XCTAssertEqual(feedRequests, before, "the app asked for the feed while a restore waits for the logout")
        }
        step("Check for Updates asks nothing either") {
            openMenu()
            let check = element("menu.checkForUpdates", .button)
            if check.exists && check.isEnabled {
                click(check)
                RunLoop.current.run(until: Date().addingTimeInterval(15))
            }
            XCTAssertEqual(feedRequests, before, "Check for Updates asked for the feed while a restore waits for the logout")
            XCTAssertFalse(app.buttons["Install Update"].firstMatch.exists, "an update is offered while a restore waits for the logout")
        }
        step("The restore still waits for the logout") {
            // Whatever the check answered with is put away first.
            let ok = app.buttons["OK"].firstMatch
            if ok.exists { click(ok) }
            chooseFromMenu("menu.restore")
            find("restore", .window)
            wait("the window to show the restore", timeout: 30) { self.shows("Log out to finish") }
        }
    }

    /// Presses Log Out. macOS asks the person, and the logout ends this test with the session.
    func test07LogOut() throws {
        step("Log Out") {
            if !element("restore", .window).exists { chooseFromMenu("menu.restore") }
            let window = find("restore", .window)
            wait("the window to show the restore", timeout: 30) { self.shows("Log out to finish") }
            click(window.buttons["Log Out…"].firstMatch)
            // macOS asks, and logs out by itself after a minute; the test answers sooner.
            let confirm = XCUIApplication(bundleIdentifier: "com.apple.loginwindow").buttons["Log Out"].firstMatch
            if confirm.waitForExistence(timeout: 15) { click(confirm) }
            RunLoop.current.run(until: Date().addingTimeInterval(90))
        }
    }

    // MARK: After logging in again

    /// The app opened the restore window by itself, stored the token and key again, and neither
    /// checked for updates nor put a window of the updater over it, with a check due.
    func test08AfterLoggingInAgain() throws {
        let before = feedRequests
        step("The restore window is open and says the home folder is back") {
            find("restore", .window, timeout: 120)
            wait("the window to show the restore as done", timeout: 60) { self.shows("Your home folder is back") }
        }
        step("The token and the key are stored again") {
            wait("the note about the token and key", timeout: 60) { self.showsPart("Your API token and encryption key are stored on this Mac again") }
        }
        step("No check ran and no window of the updater is up") {
            XCTAssertNotEqual(installedVersion, "", "the app is gone")
            RunLoop.current.run(until: Date().addingTimeInterval(90))
            XCTAssertEqual(feedRequests, before, "the app asked for the feed before Finish")
            for title in ["Install Update", "Check Automatically", "Remind Me Later", "Install and Relaunch"] {
                XCTAssertFalse(app.buttons[title].firstMatch.exists, "the updater shows \(title) over the restore")
            }
            XCTAssertFalse(element("menu.updateAvailable").exists, "the menu offers an update before Finish")
            XCTAssertTrue(shows("Your home folder is back"))
        }
    }

    /// Finish; the person allows it as an administrator.
    func test09Finish() throws {
        step("Finish") {
            let window = find("restore", .window, timeout: 30)
            click(window.buttons["Finish"].firstMatch)
            wait("the restore to be finished", timeout: Self.person, every: 2) {
                self.confirmPasswordBox()
                return !self.shows("Your home folder is back")
            }
            XCTAssertTrue(find("restore.allowHelper", timeout: 30).exists, "the window doesn't offer a new restore after Finish")
            XCTAssertFalse(FileManager.default.fileExists(atPath: TestFolder.home.path + ".before-restore"), "the home folder from before is still there")
            app.typeKey("w", modifierFlags: .command)
        }
    }

    /// With the restore finished, checks are back: the update is found, installs, and the new
    /// version backs up with the token and key the restore stored.
    func test10UpdatesWorkAgain() throws {
        step("Check for Updates finds the update") {
            let install = app.buttons["Install Update"].firstMatch
            for _ in 0..<4 where !install.exists {
                chooseFromMenu("menu.checkForUpdates")
                if install.waitForExistence(timeout: 20) { break }
            }
            XCTAssertTrue(install.exists, "Check for Updates didn't show the update")
            closeMenu()
            click(install)
        }
        step("Install and Relaunch") {
            let relaunch = app.buttons["Install and Relaunch"].firstMatch
            XCTAssertTrue(relaunch.waitForExistence(timeout: 120), "the update was not downloaded and made ready")
            click(relaunch)
            wait("the new version to be installed", timeout: 300, every: 2) { self.installedVersion == Self.versions[1] }
            wait("the app to run again", timeout: 60) { self.isRunning }
        }
        step("The new version backs up") {
            openMenu()
            wait("a backup that runs by itself to end", timeout: 3600, every: 2) { self.element("menu.backUpNow", .button).exists }
            let before = text("status.lastBackup")
            press("menu.backUpNow", timeout: 30)
            let running = element("menu.cancelBackup", .button), idle = element("menu.backUpNow", .button)
            wait("the backup to start", timeout: 90, every: 0.1) { running.exists || self.text("status.lastBackup") != before }
            wait("the backup to end", timeout: 3600, every: 2) { idle.exists }
            wait("the menu to show how the backup ended", timeout: 30) {
                self.text("status.lastBackup") != before || self.text("status.headline") != "Backups are up to date"
            }
            XCTAssertEqual(text("status.headline"), "Backups are up to date", "the app says: \(text("status.detail"))")
            XCTAssertNotEqual(text("status.lastBackup"), before, "the menu shows no new backup")
        }
        closeMenu()
    }

    // MARK: Helpers

    private func recoveryFile(_ name: String) -> URL {
        TestFolder.recovery.appendingPathComponent("pbs-backup-key-\(name).json")
    }

    /// Whether a text with exactly this content is on screen in the app.
    private func shows(_ content: String) -> Bool {
        app.staticTexts.matching(NSPredicate(format: "label == %@ OR value == %@", content, content)).firstMatch.exists
    }

    private func showsPart(_ content: String) -> Bool {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", content, content)).firstMatch.exists
    }

    /// How often the feed was asked for, from the log of the web server that serves it.
    private var feedRequests: Int {
        let log = (try? String(contentsOf: Self.root.appendingPathComponent("server.log"), encoding: .utf8)) ?? ""
        return log.components(separatedBy: "GET /appcast.xml").count - 1
    }

    /// Puts the feed and zip of `versions[index]` where the web server shows them.
    private func serve(_ index: Int) throws {
        guard Self.versions.count > index else { throw XCTSkip("UITEST_UPDATE_VERSIONS names no version \(index); run these tests through Scripts/update-test/restore") }
        let files = FileManager.default, served = Self.root.appendingPathComponent("served")
        let release = Self.root.appendingPathComponent("releases/\(Self.versions[index])")
        for old in try files.contentsOfDirectory(at: served, includingPropertiesForKeys: nil) { try files.removeItem(at: old) }
        for file in try files.contentsOfDirectory(at: release, includingPropertiesForKeys: nil) {
            try files.copyItem(at: file, to: served.appendingPathComponent(file.lastPathComponent))
        }
    }

    /// Confirms a password box of macOS with the empty password, if one is up: the sheet of
    /// System Settings, or the system's box for an administrator. True if it pressed something.
    /// Only for a test Mac whose account has no password.
    @discardableResult
    private func confirmPasswordBox() -> Bool {
        for id in ["com.apple.systempreferences", "com.apple.SecurityAgent"] {
            let asking = XCUIApplication(bundleIdentifier: id)
            guard asking.state != .notRunning, asking.secureTextFields.firstMatch.exists else { continue }
            for title in ["Modify Settings", "OK", "Allow", "Unlock", "Continue", "Install Helper"] {
                let confirm = asking.buttons[title].firstMatch
                guard confirm.exists else { continue }
                click(confirm)
                RunLoop.current.run(until: Date().addingTimeInterval(2))
                return true
            }
        }
        return false
    }

    /// Whether launchd has the restore helper, which it has once the person turned it on.
    private var helperIsLoaded: Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "system/\(Parameters.bundleID).restore"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private var installedVersion: String {
        (NSDictionary(contentsOf: Self.installed.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String) ?? ""
    }

    private var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: Parameters.bundleID).isEmpty }

    private func quitFromMenu() {
        chooseFromMenu("menu.quit")
        wait("the app to quit", timeout: 30) { !self.isRunning }
    }

    /// Written while the app doesn't run, or it would not see it.
    private func setLastCheck(_ date: Date) {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = ["write", Parameters.bundleID, "SULastCheckTime", "-date", format.string(from: date)]
        try? process.run()
        process.waitUntilExit()
    }
}
