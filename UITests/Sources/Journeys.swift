import CryptoKit
import XCTest

/// The four journeys, in order; each builds on what the one before left. They start from an
/// app that is not set up.
final class JourneyTests: UITestCase {
    override class var stopsAfterFirstFailure: Bool { true }

    // MARK: 1

    func test1SetUp() throws {
        let repository = try Parameters.repository, namespace = try Parameters.namespace, name = try Parameters.backupName
        try step("Seed the test folder") { try TestFolder.seed() }

        step("Open Settings from the menu") {
            openMenu()
            XCTAssertTrue(find("menu.settings", .button).label.hasPrefix("Set Up"), "the app is already set up: the run didn't start from a fresh Mac")
            press("menu.settings")
            find("settings", .window)
        }
        step("Back up the test folder instead of the whole home folder") {
            showSettingsTab("What to Back Up")
            // A new setup starts with the home folder in the list.
            let home = folderRow("your home folder")
            XCTAssertTrue(home.waitForExistence(timeout: 15), "the list doesn't start with the home folder")
            // The row is one element to accessibility; its remove button is at the right end.
            home.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -9, dy: 0)).click()
            wait("the home folder to leave the list", timeout: 10) { !home.exists }
            press("settings.addFolder")
            choose(TestFolder.folder, inPanelWithButton: "Back Up")
            XCTAssertTrue(folderRow("~/MackupUITest").waitForExistence(timeout: 15), "the test folder is not in the list")
        }
        step("Fill in the server") {
            showSettingsTab("Server")
            // The token first: it is what the pasteboard holds when the tests start.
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
                // A certificate macOS can't verify by itself needs confirming once.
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
            let file = TestFolder.recovery.appendingPathComponent("pbs-backup-key-\(name).json")
            wait("the recovery file to be written", timeout: 30) { FileManager.default.fileExists(atPath: file.path) }
            let stored = find("settings.recoveryStored")
            wait("the recovery copy to count as saved", timeout: 30) { stored.isEnabled }
            click(stored)
        }
        step("About names the app's version and the client's") {
            showSettingsTab("About")
            let version = text("settings.about.version"), client = text("settings.about.client")
            XCTAssertNotNil(version.range(of: #"^\d+\.\d+"#, options: .regularExpression), "About shows no version of the app: “\(version)”")
            XCTAssertNotNil(client.range(of: #"^\d+\.\d+\.\d+ \([0-9a-f]{7}"#, options: .regularExpression),
                            "About shows no version of the client and no commit: “\(client)”")
        }
        step("Finish with Done") {
            press("settings.done", timeout: 30)
            wait("the Settings window to close", timeout: 15) { !self.element("settings", .window).exists }
        }
        step("The menu offers Settings, not Set Up") {
            openMenu()
            let row = find("menu.settings", .button)
            wait("the menu to show the app as set up", timeout: 30) { row.label.hasPrefix("Settings") }
        }
        closeMenu()
    }

    // MARK: 2

    func test2BackUpAndCheck() throws {
        if Parameters.breakAt == "backup" {
            try step("Take the test folder away (the run was asked to fail here)") {
                try FileManager.default.moveItem(at: TestFolder.folder, to: TestFolder.home.appendingPathComponent("MackupUITest-away"))
            }
        }
        step("Back up with Back Up Now") { backUp() }
        step("The menu shows the backup") {
            openMenu()
            XCTAssertTrue(text("status.lastBackup").contains("files checked"), "the menu doesn't say files were checked: \(text("status.lastBackup"))")
        }
        closeMenu()
    }

    // MARK: 3

    func test3BrowseAndRestore() throws {
        let file = TestFolder.folder.appendingPathComponent(TestFolder.restored)
        try step("Change a file that is in the backup") {
            try Data("changed after the backup\n".utf8).write(to: file)
            XCTAssertNotEqual(try TestFolder.hash(of: file), TestFolder.seededHash)
        }
        let window = step("Open Browse Backups") {
            chooseFromMenu("menu.browse")
            return find("timeline", .window)
        }
        step("Open the test folder in the newest backup") {
            let files = find("timeline.files", timeout: 60)
            let folder = label("MackupUITest", in: files)
            XCTAssertTrue(folder.waitForExistence(timeout: 90), "the backup doesn't list the test folder")
            folder.doubleClick()
            XCTAssertTrue(label(TestFolder.restored, in: files).waitForExistence(timeout: 60), "\(TestFolder.restored) is not in the backup")
        }
        step("Restore the file to its original location") {
            click(label(TestFolder.restored, in: find("timeline.files")))
            press("timeline.restoreToOriginal", timeout: 30)
            // The file exists, so the app asks what to do with it.
            click(find("timeline.replace", timeout: 30))
            wait("the restore to finish", timeout: 120) { self.text("timeline.message").hasPrefix("Restored 1 item") }
        }
        try step("The file is as it was backed up") {
            XCTAssertEqual(try TestFolder.hash(of: file), TestFolder.seededHash)
        }
        window.typeKey("w", modifierFlags: .command)
    }

    // MARK: 4

    func test4PauseResumeCancel() throws {
        step("Pause automatic backups") {
            chooseFromMenu("menu.pause")
            find("menu.resume", .button)
            XCTAssertEqual(text("status.headline"), "Automatic backups are paused")
        }
        step("Resume them") {
            press("menu.resume")
            find("menu.pause", .button)
            XCTAssertNotEqual(text("status.headline"), "Automatic backups are paused")
        }

        let big = TestFolder.folder.appendingPathComponent("big.bin")
        // 64 GB of nothing: long enough to read that Cancel Backup can be pressed on a fast
        // network, while it takes no room on the disk and next to none on the server.
        try step("Add a huge empty file, so the next backup takes a while") { try TestFolder.writeSparse(to: big, gigabytes: 64) }
        step("Start a backup and cancel it") {
            waitForNoBackup()
            let before = text("status.lastBackup")
            chooseFromMenu("menu.backUpNow")
            let cancel = element("menu.cancelBackup", .button)
            wait("Cancel Backup to appear", timeout: 60, every: 0.1) { cancel.exists }
            // The big file is all there is to upload, so the bar goes by its 64 GB.
            let amount = app.staticTexts.matching(NSPredicate(format: "value CONTAINS ' of about ' OR label CONTAINS ' of about '")).firstMatch
            wait("the menu to say how much of the changed files is done", timeout: 20, every: 0.2) { amount.exists }
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "a running backup"
            shot.lifetime = .keepAlways
            add(shot)
            click(cancel)
            TestFolder.expect("cancelled")
            XCTAssertTrue(element("menu.backUpNow", .button).waitForExistence(timeout: 120), "the backup didn't stop after Cancel Backup")
            XCTAssertEqual(text("status.lastBackup"), before, "the backup ended before it was cancelled")
            XCTAssertNotEqual(text("status.headline"), "Last backup failed")
        }
        try step("Remove the file and back up again") {
            try FileManager.default.removeItem(at: big)
            backUp()
        }
        closeMenu()
    }

    /// A row of the folders to back up, found by a part of what it says.
    private func folderRow(_ text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier == 'settings.removeFolder' AND label CONTAINS %@", text)).firstMatch
    }

    // MARK: Backups

    /// Waits for a backup that is running by itself (the schedule's) to end.
    private func waitForNoBackup() {
        openMenu()
        wait("the running backup to end", timeout: 600, every: 2) { self.element("menu.backUpNow", .button).exists }
    }

    /// Presses Back Up Now, waits for the run to end and checks that the menu calls it a success.
    /// A small backup is over in a second or two, so the run counts as started when Cancel
    /// Backup was seen or when the last-backup line changed.
    private func backUp() {
        waitForNoBackup()
        let before = text("status.lastBackup")
        press("menu.backUpNow", timeout: 30)
        TestFolder.expect("success")
        let running = element("menu.cancelBackup", .button), idle = element("menu.backUpNow", .button)
        wait("the backup to start", timeout: 90, every: 0.1) { running.exists || self.text("status.lastBackup") != before }
        wait("the backup to end", timeout: 600, every: 1) { idle.exists }
        wait("the menu to show how the backup ended", timeout: 30) {
            self.text("status.lastBackup") != before || self.text("status.headline") != "Backups are up to date"
        }
        XCTAssertEqual(text("status.headline"), "Backups are up to date", "the app says: \(text("status.detail"))")
        XCTAssertNotEqual(text("status.lastBackup"), before, "the menu shows no new backup")
        XCTAssertTrue(text("status.lastBackup").hasPrefix("Last backup:"), text("status.lastBackup"))
    }
}

/// The folder the tests back up, in the home folder itself: macOS doesn't guard that the way
/// it guards Documents or Desktop, so the test runner reads and writes it without a prompt.
enum TestFolder {
    static let home = URL(fileURLWithPath: NSHomeDirectoryForUser(NSUserName()) ?? NSHomeDirectory())
    static let folder = home.appendingPathComponent("MackupUITest")
    /// Where the recovery file goes: outside the folder that is backed up.
    static let recovery = home.appendingPathComponent("MackupUITest-recovery")
    /// One line per backup a test started: what the host's log check should find.
    static let expectedRuns = home.appendingPathComponent("MackupUITest-expected-runs.txt")

    /// The file journey 3 changes and restores.
    static let restored = "notes.txt"
    private static let notes = Data("These are the notes as they were backed up.\n".utf8)
    static let seededHash = hash(of: notes)

    static func seed() throws {
        let files = FileManager.default
        try? files.removeItem(at: folder)
        try files.createDirectory(at: folder.appendingPathComponent("Letters"), withIntermediateDirectories: true)
        try notes.write(to: folder.appendingPathComponent(restored))
        // macOS marks most documents as tracked (UF_TRACKED). The file restored in journey 3,
        // and the check after each backup, must cope with one.
        try setTracked(folder.appendingPathComponent(restored))
        try Data("Dear reader,\nthis is a test.\n".utf8).write(to: folder.appendingPathComponent("Letters/letter.txt"))
        try Data("a,b\n1,2\n".utf8).write(to: folder.appendingPathComponent("table.csv"))
        try writeRandom(to: folder.appendingPathComponent("data.bin"), megabytes: 1)
        try? files.removeItem(at: expectedRuns)
    }

    static func setTracked(_ url: URL) throws {
        guard chflags(url.path, UInt32(UF_TRACKED)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_flags & UInt32(UF_TRACKED) != 0 else {
            throw POSIXError(.EPERM, userInfo: [NSLocalizedDescriptionKey: "\(url.lastPathComponent) didn't take UF_TRACKED"])
        }
    }

    static func writeRandom(to url: URL, megabytes: Int) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url), random = try FileHandle(forReadingFrom: URL(fileURLWithPath: "/dev/urandom"))
        defer { try? out.close(); try? random.close() }
        for _ in 0..<megabytes {
            guard let chunk = try random.read(upToCount: 1 << 20) else { break }
            try out.write(contentsOf: chunk)
        }
    }

    /// A file of the given length whose content is one hole: it reads as zeros.
    static func writeSparse(to url: URL, gigabytes: UInt64) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let out = try FileHandle(forWritingTo: url)
        defer { try? out.close() }
        try out.truncate(atOffset: gigabytes << 30)
    }

    static func hash(of data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func hash(of url: URL) throws -> String { hash(of: try Data(contentsOf: url)) }

    static func expect(_ outcome: String) {
        let line = Data("\(outcome)\n".utf8)
        if let file = try? FileHandle(forWritingTo: expectedRuns) {
            defer { try? file.close() }
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: line)
        } else {
            try? line.write(to: expectedRuns)
        }
    }
}
