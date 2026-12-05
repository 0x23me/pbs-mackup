import AppKit
import Foundation
import Testing
@testable import App

// In-app updates: which builds have them, when an install may start, what the menu says, and
// when the launchd jobs are registered again. Sparkle itself isn't started here; `just
// update-test` runs a real update.

// MARK: - Which builds update themselves

private let key = Data(repeating: 7, count: 32).base64EncodedString()

@Test func onlyABuildWithAFeedAndAKeyHasUpdates() throws {
    // A development build: nothing is started, nobody is contacted.
    #expect(try UpdateConfiguration.read([:]) == nil)
    #expect(try UpdateConfiguration.read(["SUPublicEDKey": key]) == nil)
    #expect(try UpdateConfiguration.read(["SUFeedURL": ""]) == nil)

    let feed = "https://github.com/0x23me/pbs-mackup/releases/latest/download/appcast.xml"
    #expect(try UpdateConfiguration.read(["SUFeedURL": feed, "SUPublicEDKey": key]) == UpdateConfiguration(feed: URL(string: feed)!, publicKey: key))
    // A feed served by this Mac, for testing an update between two builds.
    #expect(try UpdateConfiguration.read(["SUFeedURL": "http://127.0.0.1:8123/appcast.xml", "SUPublicEDKey": key]) != nil)
    #expect(try UpdateConfiguration.read(["SUFeedURL": "http://localhost:8123/appcast.xml", "SUPublicEDKey": key]) != nil)

    for wrong in ["http://example.org/appcast.xml", "https://user:secret@example.org/appcast.xml", "ftp://example.org/a", "appcast.xml",
                  "https:///appcast.xml", "file:///tmp/appcast.xml", "http://127.0.0.1.example.org/appcast.xml"] {
        #expect(throws: UpdateConfiguration.Problem.self, "\(wrong)") { try UpdateConfiguration.read(["SUFeedURL": wrong, "SUPublicEDKey": key]) }
    }
    for wrong in ["", "not base64", Data(repeating: 7, count: 31).base64EncodedString(), Data(repeating: 7, count: 64).base64EncodedString()] {
        #expect(throws: UpdateConfiguration.Problem.self, "\(wrong)") { try UpdateConfiguration.read(["SUFeedURL": feed, "SUPublicEDKey": wrong]) }
    }
    #expect(throws: UpdateConfiguration.Problem.self) { try UpdateConfiguration.read(["SUFeedURL": feed]) }
}

@MainActor @Test func anUpdaterWithoutAFeedStaysOff() {
    let updater = Updater()
    updater.start(info: [:])
    #expect(!updater.enabled && updater.problem == nil && updater.row == nil && !updater.sessionInProgress)
    // A feed that can't be used is said in the Updates tab, and Sparkle is not started with it.
    let broken = Updater()
    broken.start(info: ["SUFeedURL": "http://example.org/appcast.xml", "SUPublicEDKey": key])
    #expect(!broken.enabled && broken.problem != nil)
}

/// Sparkle takes a feed address from the app's saved settings before Info.plist, and any
/// program of the user can write those. Asked first, the updater names the build's own feed.
@MainActor @Test func theFeedIsTheOneBuiltIntoTheApp() {
    let feed = "https://github.com/0x23me/pbs-mackup/releases/latest/download/appcast.xml"
    let updater = Updater()
    #expect(updater.feed == nil)
    #expect(updater.configure(["SUFeedURL": feed, "SUPublicEDKey": key]))
    #expect(updater.feed == feed && updater.problem == nil)

    let without = Updater()
    #expect(!without.configure([:]))
    #expect(without.feed == nil && without.problem == nil)
    let broken = Updater()
    #expect(!broken.configure(["SUFeedURL": "http://example.org/appcast.xml", "SUPublicEDKey": key]))
    #expect(broken.feed == nil && broken.problem != nil)
}

/// Sparkle calls its delegates by these Objective-C names and skips what isn't there, so a
/// method renamed here or by a newer Sparkle would silently stop being asked.
@MainActor @Test func theUpdaterAnswersWhatSparkleAsks() {
    let updater = Updater()
    for name in [
        "feedURLStringForUpdater:",
        "updater:mayPerformUpdateCheck:error:",
        "updaterShouldPromptForPermissionToCheckForUpdates:",
        "updater:didFindValidUpdate:",
        "updaterDidNotFindUpdate:error:",
        "updater:didDownloadUpdate:",
        "updater:shouldPostponeRelaunchForUpdate:untilInvokingBlock:",
        "updater:willInstallUpdateOnQuit:immediateInstallationBlock:",
        "updater:didAbortWithError:",
        "updater:didFinishUpdateCycleForUpdateCheck:error:",
        "supportsGentleScheduledUpdateReminders",
        "standardUserDriverShouldHandleShowingScheduledUpdate:andInImmediateFocus:",
        "standardUserDriverWillHandleShowingUpdate:forUpdate:state:",
        "standardUserDriverWillFinishUpdateSession",
    ] {
        #expect(updater.responds(to: NSSelectorFromString(name)), "\(name)")
    }
}

// MARK: - What holds an install back

@Test func anInstallWaitsForWhatTheAppIsDoing() {
    #expect(Activity().hold(automatic: false) == nil)
    #expect(Activity().hold(automatic: true) == nil)
    #expect(Activity(backup: true).hold(automatic: false) == .backup)
    #expect(Activity(restore: true).hold(automatic: false) == .restore)
    #expect(Activity(helperCalls: 1).hold(automatic: false) == .work)
    // An open window holds back only an install nobody is waiting for.
    #expect(Activity(windows: true).hold(automatic: false) == nil)
    #expect(Activity(windows: true).hold(automatic: true) == .window)
    // The backup is named first: it is what the owner sees in the menu.
    #expect(Activity(backup: true, restore: true, helperCalls: 2, windows: true).hold(automatic: true) == .backup)
}

/// An updater with made-up surroundings: what the app is doing, a lock file of its own, and a
/// count of quits instead of quitting.
@MainActor
private final class Surroundings {
    var activity = Activity()
    var quits = 0
    let updater = Updater()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("updater-\(UUID().uuidString)")

    init() {
        updater.activity = { [unowned self] in activity }
        updater.lockFile = folder.appendingPathComponent("run.lock")
        updater.quit = { [unowned self] in quits += 1 }
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Takes the run lock the way a backup run does. Close the result to let go.
    func startRun() -> Int32 {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let descriptor = open(updater.lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        #expect(descriptor >= 0 && flock(descriptor, LOCK_EX | LOCK_NB) == 0)
        return descriptor
    }

    /// Whether a run could start now.
    var runCouldStart: Bool {
        let descriptor = open(updater.lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        defer { close(descriptor) }
        return descriptor >= 0 && flock(descriptor, LOCK_EX | LOCK_NB) == 0
    }

    /// Waits a moment for something that needs the lock to be free. Other tests start programs
    /// at the same time, and a program being started holds a copy of every open file for an
    /// instant, the lock among them.
    func soon(_ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > end { return false }
            usleep(10_000)
        }
        return true
    }
}

@MainActor @Test func anInstallTheOwnerChoseGoesAheadWhenNothingIsGoingOn() {
    let here = Surroundings()
    var installed = 0
    #expect(here.soon { !here.updater.postpones(version: "0.8.0") { installed += 1 } || installed > 0 })
    // Sparkle goes on by itself; the block is only for an install that waited.
    #expect(here.updater.hold == nil)
    // From the decision on no run can start, so none is caught by the swap.
    #expect(!here.runCouldStart)
    // If the install doesn't happen after all, runs may start again.
    here.updater.sessionEnded()
    #expect(here.soon { here.runCouldStart })
}

@MainActor @Test func anInstallTheOwnerChoseWaitsForTheBackup() {
    let here = Surroundings()
    here.activity.backup = true
    var installed = 0
    #expect(here.updater.postpones(version: "0.8.0") { installed += 1 })
    #expect(installed == 0 && here.updater.hold == .backup)
    #expect(here.updater.row == UpdateRow(title: "Update 0.8.0", trailing: "installs after the backup"))
    // Still running at the next look.
    here.updater.activityChanged()
    #expect(installed == 0)
    here.activity.backup = false
    #expect(here.soon { here.updater.activityChanged(); return installed == 1 })
    #expect(here.updater.hold == nil && !here.runCouldStart)
    // Sparkle asks once more on its way to installing; the answer is now "go on".
    #expect(!here.updater.postpones(version: "0.8.0") { installed += 1 })
    // Nothing is installed twice.
    here.updater.activityChanged()
    #expect(installed == 1)
}

@MainActor @Test func anInstallDoesNotStartUnderARunThatJustBegan() {
    let here = Surroundings()
    // The state file doesn't show the run yet, but it has the lock.
    let run = here.startRun()
    var installed = 0
    #expect(here.updater.postpones(version: "0.8.0") { installed += 1 })
    #expect(installed == 0 && here.updater.hold == .backup)
    here.updater.activityChanged()
    #expect(installed == 0)
    close(run)
    #expect(here.soon { here.updater.activityChanged(); return installed == 1 })
}

@MainActor @Test func anAutomaticInstallAlsoWaitsForTheAppsWindows() {
    let here = Surroundings()
    here.activity.windows = true
    var installed = 0
    here.updater.takeOver(version: "0.8.0") { installed += 1 }
    #expect(installed == 0 && here.updater.hold == .window && here.updater.downloaded)
    here.activity = Activity(helperCalls: 1)      // the window closed, files are still being restored
    here.updater.activityChanged()
    #expect(installed == 0 && here.updater.hold == .work)
    here.activity = Activity()
    #expect(here.soon { here.updater.activityChanged(); return installed == 1 })
    #expect(here.updater.hold == nil)
}

/// From the restore window, which is itself one of the windows the install waits for.
@MainActor @Test func anInstallThatWaitsForTheAppsWindowsGoesAheadWhenTheOwnerAsks() {
    let here = Surroundings()
    here.updater.installHeldBack()      // nothing waits: nothing happens
    #expect(here.updater.hold == nil && here.updater.row == nil)

    here.activity = Activity(backup: true, windows: true)
    var installed = 0
    here.updater.takeOver(version: "0.8.0") { installed += 1 }
    // Asking doesn't install under a backup.
    here.updater.installHeldBack()
    #expect(installed == 0 && here.updater.hold == .backup)
    // The window is still open when the backup has ended, and no longer in the way.
    here.activity.backup = false
    #expect(here.soon { here.updater.activityChanged(); return installed == 1 })
    #expect(here.updater.hold == nil && !here.runCouldStart)

    let other = Surroundings()
    other.activity.windows = true
    var installedThere = 0
    other.updater.takeOver(version: "0.8.0") { installedThere += 1 }
    #expect(installedThere == 0 && other.updater.hold == .window)
    #expect(other.soon { other.updater.installHeldBack(); return installedThere == 1 })
}

@MainActor @Test func anAutomaticInstallGoesAheadAtOnceWhenNothingIsGoingOn() {
    let here = Surroundings()
    var installed = 0
    here.updater.takeOver(version: "0.8.0") { installed += 1 }
    #expect(here.soon { here.updater.activityChanged(); return installed == 1 })
    #expect(!here.runCouldStart)
}

@MainActor @Test func nothingIsCheckedDuringAFullRestore() {
    let here = Surroundings()
    #expect(here.updater.mayCheck())
    here.activity.restore = true
    #expect(!here.updater.mayCheck())
    here.activity = Activity(backup: true, helperCalls: 1, windows: true)     // checking disturbs none of these
    #expect(here.updater.mayCheck())
}

@Test func aRestoreDoesNotBeginWhileAnUpdateWaits() {
    #expect(Activity.restoreMayBegin(updateSession: false))
    #expect(!Activity.restoreMayBegin(updateSession: true))
}

/// The restore window offers only what can be done: Sparkle has a window for an update the
/// owner hasn't decided about, and none for an install that is held back.
@Test func theRestoreWindowOffersAWayPastAnUpdate() {
    let waiting = UpdateBeforeRestore.make(hold: nil)
    #expect(waiting.offer == .show && waiting.text.contains("Remind Me Later"))
    let closed = UpdateBeforeRestore.make(hold: .window)
    #expect(closed.offer == .install && closed.text.contains("Install it now") && !closed.text.contains("Remind Me Later"))
    for hold in [Activity.Hold.backup, .work, .restore] {
        let held = UpdateBeforeRestore.make(hold: hold)
        #expect(held.offer == nil && held.text.contains(hold.text) && !held.text.contains("Remind Me Later"))
    }
    #expect(UpdateBeforeRestore.make(hold: .backup).text.hasPrefix("An update is downloaded and installs after the backup."))
}

// MARK: - Quitting with an update downloaded

@Test func onlyAQuitTheOwnerAskedForWaitsForTheBackup() {
    #expect(Activity.defersQuit(bySystem: false, backup: true, downloaded: true))
    #expect(!Activity.defersQuit(bySystem: true, backup: true, downloaded: true))      // logout: macOS stops the run anyway
    #expect(!Activity.defersQuit(bySystem: false, backup: false, downloaded: true))    // nothing to protect
    #expect(!Activity.defersQuit(bySystem: false, backup: true, downloaded: false))    // nothing is installed at quit
}

@MainActor @Test func aDeferredQuitHappensWhenTheBackupHasEnded() {
    let here = Surroundings()
    here.activity.backup = true
    #expect(!here.updater.defersQuit(bySystem: false))          // no update downloaded: quit now
    here.updater.didDownload(version: "0.8.0")
    #expect(!here.updater.defersQuit(bySystem: true))
    #expect(here.updater.defersQuit(bySystem: false))
    #expect(here.updater.quitDeferred && here.quits == 0)
    #expect(here.updater.row == UpdateRow(title: "Quits after the backup", trailing: "to install 0.8.0"))
    here.updater.activityChanged()
    #expect(here.quits == 0)
    here.activity.backup = false
    here.updater.activityChanged()
    #expect(here.quits == 1)
    // The quit that follows is not deferred again.
    #expect(!here.updater.defersQuit(bySystem: false))
}

@MainActor @Test func aDeferredQuitHappensWhenTheUpdateIsGone() {
    let here = Surroundings()
    here.activity.backup = true
    here.updater.didDownload(version: "0.8.0")
    #expect(here.updater.defersQuit(bySystem: false))
    here.updater.sessionEnded()
    #expect(here.quits == 1)
}

@Test func macOSSaysWhenAQuitIsALogout() {
    func quit(_ reason: OSType?) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEQuitApplication, targetDescriptor: nil,
                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let reason { event.setAttribute(NSAppleEventDescriptor(enumCode: reason), forKeyword: kAEQuitReason) }
        return event
    }
    #expect(!AppDelegate.quitIsBySystem(nil))
    #expect(!AppDelegate.quitIsBySystem(quit(nil)))
    for reason in [kAELogOut, kAEReallyLogOut, kAERestart, kAEShowRestartDialog, kAEShutDown, kAEShowShutdownDialog] {
        #expect(AppDelegate.quitIsBySystem(quit(reason)))
    }
}

// MARK: - The menu row

@Test func theMenuRowSaysWhatAnUpdateWaitsFor() {
    #expect(UpdateRow.make(found: nil, hold: nil, quitDeferred: false) == nil)
    #expect(UpdateRow.make(found: "0.8.0", hold: nil, quitDeferred: false) == UpdateRow(title: "Update available: 0.8.0", trailing: ""))
    #expect(UpdateRow.make(found: "0.8.0", hold: .backup, quitDeferred: false) == UpdateRow(title: "Update 0.8.0", trailing: "installs after the backup"))
    #expect(UpdateRow.make(found: "0.8.0", hold: .restore, quitDeferred: false)?.trailing == "installs after the restore")
    #expect(UpdateRow.make(found: "0.8.0", hold: .work, quitDeferred: false)?.trailing == "installs when the app is done")
    #expect(UpdateRow.make(found: "0.8.0", hold: .window, quitDeferred: false)?.trailing == "installs when the app's windows are closed")
    #expect(UpdateRow.make(found: "0.8.0", hold: .backup, quitDeferred: true)?.title == "Quits after the backup")
    #expect(UpdateRow.make(found: nil, hold: nil, quitDeferred: true) == UpdateRow(title: "Quits after the backup", trailing: ""))
}

@MainActor @Test func theUpdatesTabSaysWhenNothingWasCheckedYet() {
    #expect(UpdatesTab.lastCheck(nil) == "Never")
    #expect(UpdatesTab.lastCheck(Date(timeIntervalSince1970: 0)) != "Never")
    #expect(SettingsModel.Tab.updates != SettingsModel.Tab.beta)
}

// MARK: - Registering the launchd jobs again

@Test func aJobThatCarriesARunIsNotRegisteredAgainUnderIt() {
    func step(_ recorded: String?, enabled: Bool, carriesRuns: Bool, running: Bool) -> JobRegistration.Step {
        JobRegistration.step(recorded: recorded, current: "this build", enabled: enabled, carriesRuns: carriesRuns, running: running)
    }
    // Same build as last time.
    #expect(step("this build", enabled: true, carriesRuns: true, running: true) == .leave)
    #expect(step("this build", enabled: false, carriesRuns: true, running: false) == .register)
    // First launch ever: nothing recorded, nothing registered.
    #expect(step(nil, enabled: false, carriesRuns: true, running: false) == .register)
    // Another build took this one's place, as after an update.
    #expect(step("the build before", enabled: true, carriesRuns: true, running: false) == .replace)
    #expect(step("the build before", enabled: true, carriesRuns: true, running: true) == .wait)
    // The helper is registered again at once, run or not.
    #expect(step("the build before", enabled: true, carriesRuns: false, running: true) == .replace)
    #expect(step("the build before", enabled: true, carriesRuns: false, running: false) == .replace)
    // Not registered at all: registering stops nothing, so it doesn't wait.
    #expect(step("the build before", enabled: false, carriesRuns: true, running: true) == .register)
}
