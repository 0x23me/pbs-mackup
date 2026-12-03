import AppKit
import XCTest

/// The app updating itself, in order; each test builds on what the one before left. They
/// start from an app that is set up and has made a backup (journeys 1 and 2), installed as the
/// oldest of the builds Scripts/update-test/vm made. That script serves a feed on the test Mac
/// itself and keeps one folder per newer version next to it; a test puts the version it needs
/// into the served folder.
final class UpdateTests: UITestCase {
    override class var stopsAfterFirstFailure: Bool { true }

    private static let environment = ProcessInfo.processInfo.environment
    /// `<root>/served` is what the web server shows; `<root>/releases/<version>` holds the feed
    /// and zip of each version.
    private static let root = URL(fileURLWithPath: environment["UITEST_UPDATE_ROOT"] ?? "/tmp/pbs-mackup-update")
    /// Oldest first; the first is the one installed at the start.
    private static let versions = (environment["UITEST_UPDATE_VERSIONS"] ?? "").split(separator: " ").map(String.init)
    private static let installed = URL(fileURLWithPath: "/Applications/PBSMackup.app")

    // MARK: 1

    /// Nothing is asked at the first launch (the journeys ran through it). The second launch
    /// asks, a check on the schedule then shows a row in the menu and opens no window, and a
    /// full restore doesn't begin while that update waits.
    func test1AsksThenOffersTheUpdateInTheMenu() throws {
        try serve(1)
        step("Before the owner has agreed, nothing was set and nothing checked") {
            XCTAssertEqual(preference("SUEnableAutomaticChecks"), "", "automatic checks were set without asking")
            XCTAssertEqual(preference("SUAutomaticallyUpdate"), "", "automatic installs were set without asking")
            XCTAssertEqual(preference("SULastCheckTime"), "", "the app checked for updates before asking")
        }
        step("Quit and open the app again") {
            quitFromMenu()
            app.activate()
        }
        step("Sparkle asks whether to check automatically, and offers to install too") {
            let check = app.buttons["Check Automatically"].firstMatch
            XCTAssertTrue(check.waitForExistence(timeout: 60), "no question about checking for updates at the second launch")
            XCTAssertTrue(app.buttons["Don’t Check"].firstMatch.exists)
            XCTAssertTrue(app.checkBoxes["Automatically download and install updates"].firstMatch.exists, "the question doesn't offer automatic installs")
            click(check)
            wait("the question to go away", timeout: 15) { !check.exists }
        }
        step("A check that is due finds the update: a row in the menu, no window") {
            // Sparkle checks at most hourly, so a check is made due: yesterday as the last one.
            quitFromMenu()
            setPreference("SULastCheckTime", date: Date().addingTimeInterval(-86400))
            app.activate()
            openMenu()
            let row = find("menu.updateAvailable", .button, timeout: 180)
            XCTAssertTrue(row.label.contains("Update available: \(Self.versions[1])"), "the row says: \(row.label)")
            XCTAssertFalse(app.buttons["Install Update"].firstMatch.exists, "the update window opened by itself")
            XCTAssertEqual(installedVersion, Self.versions[0])
        }
        step("The Updates tab shows the choices and the check") {
            press("menu.settings")
            find("settings", .window)
            showTab("Updates", shows: "settings.updates.checkNow")
            XCTAssertTrue(isOn("settings.updates.check"), "checking automatically is not on")
            XCTAssertFalse(isOn("settings.updates.install"), "installing automatically is on, though it wasn't chosen")
            XCTAssertNotEqual(text("settings.updates.lastCheck"), "Never")
            XCTAssertFalse(element("settings.updates.error").exists, "the last check failed: \(text("settings.updates.error"))")
            app.typeKey("w", modifierFlags: .command)
        }
        step("A full restore doesn't begin while the update waits") {
            chooseFromMenu("menu.restore")
            press("restore.allowHelper", timeout: 30)
            find("restore.updateWaits")
            XCTAssertTrue(find("restore.allowHelper").exists, "the helper was allowed although an update waits")
            app.typeKey("w", modifierFlags: .command)
        }
    }

    // MARK: 2

    /// Install Update during a backup: the install waits, the menu says so, and after the run
    /// the app comes back as the new version with the backup recorded as a success.
    func test2AnInstallWaitsForTheBackup() throws {
        let big = TestFolder.folder.appendingPathComponent("big.bin")
        // Nothing but a hole: long to read, no room on the disk and next to none on the server.
        try step("Add a huge empty file, so the backup takes a while") { try TestFolder.writeSparse(to: big, gigabytes: 36) }
        // The update's window first: while a backup starts, the menu's rows move.
        let install = step("Choose the update in the menu") {
            let install = showUpdate(through: "menu.updateAvailable")
            XCTAssertTrue(app.buttons["Remind Me Later"].firstMatch.exists && app.buttons["Skip This Version"].firstMatch.exists)
            return install
        }
        let before = step("Start a backup") { startBackup() }
        step("Install Update, then Install and Relaunch, while the backup runs") {
            closeMenu()
            click(install)
            let relaunch = app.buttons["Install and Relaunch"].firstMatch
            XCTAssertTrue(relaunch.waitForExistence(timeout: 120), "the update was not downloaded and made ready")
            // At once: looking at the menu first costs seconds of the backup.
            click(relaunch)
        }
        step("The install waits and the menu says so") {
            openMenu()
            let row = find("menu.updateAvailable", .button, timeout: 30)
            wait("the row to say what the update waits for", timeout: 20) { row.label.contains("installs after the backup") }
            XCTAssertFalse(row.isEnabled, "the waiting update can be chosen again")
            XCTAssertTrue(backupIsRunning, "the backup had ended when the install was asked for; the test needs a longer one")
            XCTAssertEqual(installedVersion, Self.versions[0], "the app was replaced during the backup")
            XCTAssertFalse(app.buttons["Install and Relaunch"].firstMatch.exists, "the spent Install and Relaunch window is still up")
        }
        step("After the backup the app is replaced and starts again") {
            closeMenu()
            wait("the new version to be installed", timeout: 900, every: 2) { self.installedVersion == Self.versions[1] }
            wait("the app to run again", timeout: 60) { self.isRunning }
        }
        step("The backup that was running counts as a success") {
            openMenu()
            wait("the menu to show the backup", timeout: 60) { self.text("status.lastBackup") != before && self.text("status.lastBackup").hasPrefix("Last backup:") }
            XCTAssertEqual(text("status.headline"), "Backups are up to date", "the app says: \(text("status.detail"))")
            XCTAssertFalse(element("menu.updateAvailable").exists, "an update is still offered after installing it")
            closeMenu()
        }
        try FileManager.default.removeItem(at: big)
    }

    // MARK: 3

    /// The updated app goes on as before: the choices are kept, and a backup runs without a
    /// prompt, started by a launchd job the new version registered.
    func test3TheUpdatedAppBacksUp() throws {
        step("The choices are kept") {
            chooseFromMenu("menu.settings")
            find("settings", .window)
            showTab("Updates", shows: "settings.updates.checkNow")
            XCTAssertTrue(isOn("settings.updates.check"), "checking automatically was switched off by the update")
            XCTAssertFalse(isOn("settings.updates.install"), "installing automatically was switched on by the update")
            app.typeKey("w", modifierFlags: .command)
        }
        step("Back up with the new version") { backUp() }
        step("It read the test folder and checked files") {
            openMenu()
            XCTAssertTrue(text("status.lastBackup").contains("files checked"), text("status.lastBackup"))
            closeMenu()
        }
    }

    // MARK: 4

    /// Quit during a backup with an update downloaded: Sparkle would install it at once, under
    /// the run. The app stays, says so, and quits when the run has ended.
    func test4AQuitWaitsForTheBackupWhenAnUpdateIsDownloaded() throws {
        try serve(2)
        let big = TestFolder.folder.appendingPathComponent("big.bin")
        try TestFolder.writeSparse(to: big, gigabytes: 36)
        let install = step("Check for Updates shows the update") { showUpdate(through: "menu.checkForUpdates") }
        let before = step("Start a backup") { startBackup() }
        step("Install Update, and leave it at ready to install") {
            closeMenu()
            click(install)
            XCTAssertTrue(app.buttons["Install and Relaunch"].firstMatch.waitForExistence(timeout: 120), "the update was not downloaded and made ready")
            XCTAssertTrue(backupIsRunning, "the backup ended too early; the test needs a longer one")
        }
        step("Quit: the app stays and says it quits after the backup") {
            let row = element("menu.updateAvailable", .button)
            for _ in 0..<3 where !(row.exists && row.label.contains("Quits after the backup")) {
                openMenu()
                pressSteady("menu.quit")
                openMenu()
                _ = row.waitForExistence(timeout: 5)
            }
            wait("the row to say the app quits after the backup", timeout: 20) { row.exists && row.label.contains("Quits after the backup") }
            XCTAssertTrue(isRunning && backupIsRunning)
            XCTAssertEqual(installedVersion, Self.versions[1], "the app was replaced during the backup")
            closeMenu()
        }
        step("After the backup the app quits and the update is installed") {
            wait("the app to quit", timeout: 900, every: 2) { !self.isRunning }
            wait("the update to be installed", timeout: 120, every: 2) { self.installedVersion == Self.versions[2] }
        }
        step("Opened again, it shows the backup as a success") {
            app.activate()
            openMenu()
            wait("the menu to show the backup", timeout: 60) { self.text("status.lastBackup") != before && self.text("status.lastBackup").hasPrefix("Last backup:") }
            XCTAssertEqual(text("status.headline"), "Backups are up to date", "the app says: \(text("status.detail"))")
            closeMenu()
        }
        try FileManager.default.removeItem(at: big)
    }

    // MARK: 5

    /// What the app never does itself, forced: the app is replaced under a running backup (the
    /// app is killed with an update downloaded, as a logout would end it). The run tool of the
    /// replaced version has no file any more. The new app must show its run, leave it alone,
    /// and the run must end as a success.
    func test5ABackupSurvivesTheAppBeingReplacedUnderIt() throws {
        try serve(3)
        let big = TestFolder.folder.appendingPathComponent("big.bin")
        try TestFolder.writeSparse(to: big, gigabytes: 36)
        let install = step("Check for Updates shows the update") { showUpdate(through: "menu.checkForUpdates") }
        let before = step("Start a backup") { startBackup() }
        step("Download the update and leave it at ready to install") {
            closeMenu()
            click(install)
            XCTAssertTrue(app.buttons["Install and Relaunch"].firstMatch.waitForExistence(timeout: 120), "the update was not downloaded and made ready")
        }
        step("Kill the app: Sparkle installs the update under the backup") {
            XCTAssertTrue(backupIsRunning, "the backup ended too early; the test needs a longer one")
            for running in NSRunningApplication.runningApplications(withBundleIdentifier: Parameters.bundleID) { kill(running.processIdentifier, SIGKILL) }
            wait("the update to be installed", timeout: 120, every: 1) { self.installedVersion == Self.versions[3] }
        }
        step("The new app shows the backup of the replaced version as running") {
            app.activate()
            openMenu()
            XCTAssertEqual(text("status.headline"), "Backing up", "the new app doesn't see the run that is in progress")
            XCTAssertTrue(element("menu.cancelBackup", .button).exists)
            closeMenu()
        }
        step("That backup ends as a success") {
            openMenu()
            wait("the backup to end", timeout: 1800, every: 2) { self.element("menu.backUpNow", .button).exists }
            wait("the menu to show the backup", timeout: 60) { self.text("status.lastBackup") != before && self.text("status.lastBackup").hasPrefix("Last backup:") }
            XCTAssertEqual(text("status.headline"), "Backups are up to date", "the app says: \(text("status.detail"))")
            closeMenu()
        }
        try FileManager.default.removeItem(at: big)
        step("And the next one runs, from the jobs the new version registered afterwards") { backUp() }
        closeMenu()
    }

    // MARK: Helpers

    /// Puts the feed and zip of `versions[index]` where the web server shows them.
    private func serve(_ index: Int) throws {
        guard Self.versions.count > index else { throw XCTSkip("UITEST_UPDATE_VERSIONS names no version \(index); run these tests through Scripts/update-test/vm") }
        let files = FileManager.default, served = Self.root.appendingPathComponent("served")
        let release = Self.root.appendingPathComponent("releases/\(Self.versions[index])")
        for old in try files.contentsOfDirectory(at: served, includingPropertiesForKeys: nil) { try files.removeItem(at: old) }
        for file in try files.contentsOfDirectory(at: release, includingPropertiesForKeys: nil) {
            try files.copyItem(at: file, to: served.appendingPathComponent(file.lastPathComponent))
        }
    }

    /// Presses a row of the menu until Sparkle's window for the update is there, and returns its
    /// Install Update button. Done before a backup starts: while one starts the menu grows by
    /// the progress lines, and a click aimed at where a row was lands on its neighbour.
    private func showUpdate(through row: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let install = app.buttons["Install Update"].firstMatch
        for _ in 0..<4 where !install.exists {
            openMenu(file: file, line: line)
            pressSteady(row, file: file, line: line)
            if install.waitForExistence(timeout: 15) { break }
        }
        XCTAssertTrue(install.exists, "\(row) didn't show the update", file: file, line: line)
        return install
    }

    /// Clicks a row of the menu once it has stopped moving.
    private func pressSteady(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let control = find(id, file: file, line: line)
        var last = CGRect.null
        wait("\(id) to hold still", timeout: 20, every: 0.7, file: file, line: line) {
            let now = control.frame
            defer { last = now }
            return control.isEnabled && !now.isEmpty && now == last
        }
        click(control)
    }

    /// The version of the app in /Applications, read from the disk each time.
    private var installedVersion: String {
        (NSDictionary(contentsOf: Self.installed.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String) ?? ""
    }

    /// Whether a switch is on. Its value is a number, not text.
    private func isOn(_ id: String) -> Bool {
        let value = find(id).value
        return (value as? NSNumber)?.boolValue ?? ((value as? String) == "1")
    }

    private var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: Parameters.bundleID).isEmpty }

    private var backupIsRunning: Bool {
        openMenu()
        return element("menu.cancelBackup", .button).exists
    }

    private func quitFromMenu() {
        chooseFromMenu("menu.quit")
        wait("the app to quit", timeout: 30) { !self.isRunning }
    }

    @discardableResult
    private func run(_ program: String, _ arguments: [String]) -> String {
        let process = Process(), out = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One of the app's saved settings; empty if it has none of that name.
    private func preference(_ key: String) -> String { run("/usr/bin/defaults", ["read", Parameters.bundleID, key]) }

    /// Written while the app doesn't run, or it would not see it.
    private func setPreference(_ key: String, date: Date) {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        run("/usr/bin/defaults", ["write", Parameters.bundleID, key, "-date", format.string(from: date)])
    }

    private func showTab(_ title: String, shows id: String) {
        let window = find("settings", .window)
        let tab = window.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR title == %@", title, title)).firstMatch
        XCTAssertTrue(tab.waitForExistence(timeout: 10), "Settings has no tab \(title)")
        for _ in 0..<4 {
            click(tab)
            if element(id).waitForExistence(timeout: 4) { return }
        }
        XCTFail("the tab \(title) didn't show its controls")
    }

    /// Presses Back Up Now and returns the last-backup line from before, once the run shows.
    /// A small backup can be over before it was seen running; the changed line counts too.
    private func startBackup() -> String {
        openMenu()
        wait("a backup that runs by itself to end", timeout: 900, every: 2) { self.element("menu.backUpNow", .button).exists }
        let before = text("status.lastBackup")
        press("menu.backUpNow", timeout: 30)
        TestFolder.expect("success")
        let running = element("menu.cancelBackup", .button)
        wait("the backup to start", timeout: 90, every: 0.1) { running.exists || self.text("status.lastBackup") != before }
        return before
    }

    private func backUp() {
        let before = startBackup()
        wait("the backup to end", timeout: 900, every: 1) { self.element("menu.backUpNow", .button).exists }
        wait("the menu to show how the backup ended", timeout: 30) {
            self.text("status.lastBackup") != before || self.text("status.headline") != "Backups are up to date"
        }
        XCTAssertEqual(text("status.headline"), "Backups are up to date", "the app says: \(text("status.detail"))")
        XCTAssertNotEqual(text("status.lastBackup"), before, "the menu shows no new backup")
    }
}
