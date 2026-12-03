import AppKit
import XCTest

/// An update from one published release to the next, through the feed on GitHub. In order;
/// Scripts/update-test/released runs the first test before the newer release is published and
/// the other two after. They start from an app that is set up and has made a backup (journeys
/// 1 and 2).
final class ReleasedUpdateTests: UITestCase {
    override class var stopsAfterFirstFailure: Bool { true }

    /// The installed release, then the one published after it.
    private static let versions = (ProcessInfo.processInfo.environment["UITEST_UPDATE_VERSIONS"] ?? "").split(separator: " ").map(String.init)
    private static let installed = URL(fileURLWithPath: "/Applications/PBSMackup.app")

    // MARK: 1

    /// The second launch asks. The check after the answer reaches the feed, and the feed names
    /// nothing newer than what is installed.
    func test1AgreesAndFindsNothingNewer() throws {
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
        step("A check finds nothing newer and no error") {
            openMenu()
            chooseFromMenu("menu.checkForUpdates")
            let ok = app.buttons["OK"].firstMatch
            XCTAssertTrue(ok.waitForExistence(timeout: 60), "Check for Updates gave no answer")
            XCTAssertFalse(app.buttons["Install Update"].firstMatch.exists, "the feed offers an update to the newest release")
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "value CONTAINS 'up to date' OR label CONTAINS 'up to date'")).firstMatch.exists,
                          "the check didn't say the app is up to date")
            click(ok)
        }
        step("The Updates tab shows the check, without an error") {
            chooseFromMenu("menu.settings")
            find("settings", .window)
            showTab("Updates", shows: "settings.updates.checkNow")
            XCTAssertNotEqual(text("settings.updates.lastCheck"), "Never")
            XCTAssertFalse(element("settings.updates.error").exists, "the last check failed: \(text("settings.updates.error"))")
            app.typeKey("w", modifierFlags: .command)
        }
        closeMenu()
    }

    // MARK: 2

    /// With the newer release published, a check on the schedule shows it in the menu and opens
    /// no window.
    func test2ADueCheckOffersTheNewRelease() throws {
        let new = try newVersion()
        step("A check that is due finds \(new)") {
            // Sparkle checks at most hourly, so a check is made due: yesterday as the last one.
            quitFromMenu()
            setLastCheck(Date().addingTimeInterval(-86400))
            app.activate()
            openMenu()
            let row = find("menu.updateAvailable", .button, timeout: 180)
            XCTAssertTrue(row.label.contains("Update available: \(new)"), "the row says: \(row.label)")
            XCTAssertFalse(app.buttons["Install Update"].firstMatch.exists, "the update window opened by itself")
            XCTAssertEqual(installedVersion, Self.versions[0])
        }
        closeMenu()
    }

    // MARK: 3

    /// The update installs from its window, the app comes back as the new release, and backs up.
    func test3ItInstallsAndBacksUp() throws {
        let new = try newVersion()
        step("Choose the update in the menu and install it") {
            let install = app.buttons["Install Update"].firstMatch
            for _ in 0..<4 where !install.exists {
                chooseFromMenu("menu.updateAvailable")
                if install.waitForExistence(timeout: 20) { break }
            }
            XCTAssertTrue(install.exists, "the row in the menu didn't show the update")
            closeMenu()
            click(install)
            let relaunch = app.buttons["Install and Relaunch"].firstMatch
            XCTAssertTrue(relaunch.waitForExistence(timeout: 300), "the update was not downloaded and made ready")
            click(relaunch)
        }
        step("The app is back as \(new)") {
            wait("the new release to be installed", timeout: 300, every: 2) { self.installedVersion == new }
            wait("the app to run again", timeout: 60) { self.isRunning }
        }
        step("It backs up") {
            openMenu()
            wait("a backup that runs by itself to end", timeout: 900, every: 2) { self.element("menu.backUpNow", .button).exists }
            let before = text("status.lastBackup")
            press("menu.backUpNow", timeout: 30)
            TestFolder.expect("success")
            let running = element("menu.cancelBackup", .button), idle = element("menu.backUpNow", .button)
            wait("the backup to start", timeout: 90, every: 0.1) { running.exists || self.text("status.lastBackup") != before }
            wait("the backup to end", timeout: 900, every: 1) { idle.exists }
            wait("the menu to show how the backup ended", timeout: 30) {
                self.text("status.lastBackup") != before || self.text("status.headline") != "Backups are up to date"
            }
            XCTAssertEqual(text("status.headline"), "Backups are up to date", "the app says: \(text("status.detail"))")
            XCTAssertNotEqual(text("status.lastBackup"), before, "the menu shows no new backup")
            XCTAssertFalse(element("menu.updateAvailable").exists, "an update is still offered after installing it")
        }
        closeMenu()
    }

    // MARK: Helpers

    private func newVersion() throws -> String {
        guard Self.versions.count > 1 else { throw XCTSkip("UITEST_UPDATE_VERSIONS names no newer release; run these tests through Scripts/update-test/released") }
        return Self.versions[1]
    }

    /// The version of the app in /Applications, read from the disk each time.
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
}
