import AppKit
import PBSMackupKit
import ServiceManagement
import Sparkle

/// Where this build gets updates from, as `bundle.sh` wrote it into Info.plist. Only release
/// builds have it; without it the app starts no updater and contacts nobody.
struct UpdateConfiguration: Equatable {
    let feed: URL
    let publicKey: String

    struct Problem: Error, Equatable, CustomStringConvertible { let description: String }

    /// Nil if the build has no feed. Throws if it has one that Sparkle shouldn't be started
    /// with: Sparkle would report it in a window of its own at every launch.
    static func read(_ info: [String: Any]) throws -> UpdateConfiguration? {
        guard let text = info["SUFeedURL"] as? String, !text.isEmpty else { return nil }
        // Plain HTTP only from this Mac itself, for testing an update between two builds.
        guard let feed = URL(string: text), let host = feed.host, !host.isEmpty,
              feed.scheme == "https" || feed.scheme == "http" && ["127.0.0.1", "localhost"].contains(host),
              feed.user == nil, feed.password == nil else {
            throw Problem(description: "The update feed of this build is not an HTTPS address.")
        }
        guard let key = info["SUPublicEDKey"] as? String, Data(base64Encoded: key)?.count == 32 else {
            throw Problem(description: "This build has no key to check updates with.")
        }
        return UpdateConfiguration(feed: feed, publicKey: key)
    }
}

/// What the app is doing that an install must not cut short.
struct Activity: Equatable {
    /// A backup run is in progress.
    var backup = false
    /// A full restore is under way: from the restore helper being allowed until Finish.
    var restore = false
    /// Calls to the run tool's helper in flight, such as restoring files from a backup.
    var helperCalls = 0
    /// One of the app's own windows is open.
    var windows = false

    enum Hold: Equatable {
        case backup, restore, work, window

        /// For the menu, after "Update X".
        var text: String {
            switch self {
            case .backup: "installs after the backup"
            case .restore: "installs after the restore"
            case .work: "installs when the app is done"
            case .window: "installs when the app's windows are closed"
            }
        }
    }

    /// What holds back an install: `automatic` for one nobody is waiting for, which also
    /// doesn't close a window under the owner.
    func hold(automatic: Bool) -> Hold? {
        if backup { return .backup }
        if restore { return .restore }
        if helperCalls > 0 { return .work }
        if automatic && windows { return .window }
        return nil
    }

    /// Sparkle installs a downloaded update when the app quits, so a quit the owner asks for
    /// waits for the run. Logout, restart and shutdown go through: macOS stops the run anyway.
    static func defersQuit(bySystem: Bool, backup: Bool, downloaded: Bool) -> Bool {
        !bySystem && backup && downloaded
    }

    /// A full restore ends with a logout, the logout quits the app, and an update waiting then
    /// would be installed under the restore helper. So while an update session is in progress
    /// (checking, found and waiting, downloading or downloaded), a restore doesn't begin.
    static func restoreMayBegin(updateSession: Bool) -> Bool { !updateSession }
}

/// A full restore of the home folder, as the whole app sees it.
enum FullRestore {
    /// Under way while the restore helper is registered: from Allow Helper in the restore window
    /// until Finish removes it. That includes the time after the home folder was swapped in,
    /// when the helper still holds the token and key for finishing. Asking launchd's database
    /// needs no connection to the helper, which would count as a call to it.
    static var underWay: Bool { SMAppService.daemon(plistName: "\(Identity.restoreLabel).plist").status == .enabled }
}

/// The update row of the menu.
struct UpdateRow: Equatable {
    var title: String
    var trailing: String

    /// Nil if there is nothing to show.
    static func make(found: String?, hold: Activity.Hold?, quitDeferred: Bool) -> UpdateRow? {
        if quitDeferred { return UpdateRow(title: "Quits after the backup", trailing: found.map { "to install \($0)" } ?? "") }
        guard let found else { return nil }
        if let hold { return UpdateRow(title: "Update \(found)", trailing: hold.text) }
        return UpdateRow(title: "Update available: \(found)", trailing: "")
    }
}

/// What the restore window says when an update keeps a restore from beginning (see
/// `Activity.restoreMayBegin`), and the way on it offers.
struct UpdateBeforeRestore: Equatable {
    enum Offer: Equatable {
        /// Sparkle's window for the update, with Install Update and Remind Me Later.
        case show
        /// The install that waits for the app's windows, now.
        case install
    }

    var text: String
    /// Nil if there is nothing to do but wait.
    var offer: Offer?

    /// `hold` is what a downloaded update's install waits for; nil if none waits, and Sparkle
    /// is checking, downloading, or has a window for the owner. An install that is held back
    /// has no window: Sparkle shows nothing for one it downloaded by itself, and the window of
    /// one the owner chose is spent.
    static func make(hold: Activity.Hold?) -> UpdateBeforeRestore {
        let why = "A restore ends with a logout, and the update would be installed in the middle of it."
        switch hold {
        case nil:
            return UpdateBeforeRestore(text: "An update is waiting. Install it, or choose Remind Me Later in its window, and then allow the helper. \(why)", offer: .show)
        case .window:
            // This window is one of those the install waits for.
            return UpdateBeforeRestore(text: "An update is downloaded and waits until the app's windows are closed. Install it now, open this window again when the app is back, and then allow the helper. \(why)", offer: .install)
        case let hold?:
            return UpdateBeforeRestore(text: "An update is downloaded and \(hold.text). The app opens again then; allow the helper after that. \(why)", offer: nil)
        }
    }
}

/// In-app updates through Sparkle. One for the app, not per window. Sparkle owns its windows,
/// its schedule and the owner's two choices; this class decides when an install may start (see
/// `Activity`) and tells the menu and the Updates tab what Sparkle is up to.
final class Updater: NSObject, ObservableObject {
    static let shared = Updater()

    /// False in builds without a feed (anything but a release): no update UI at all.
    @Published private(set) var enabled = false
    /// Why updates are off although the build has a feed.
    @Published private(set) var problem: String?
    @Published private(set) var canCheck = false
    @Published private(set) var checksAutomatically = false
    @Published private(set) var installsAutomatically = false
    @Published private(set) var lastCheck: Date?
    /// Why the last check failed. Sparkle tells nobody when a scheduled check fails.
    @Published private(set) var lastError: String?
    /// Version of an update that was found and waits for the owner or for its install.
    @Published private(set) var found: String?
    /// The update is downloaded: from here on Sparkle installs it when the app quits.
    @Published private(set) var downloaded = false
    /// What a chosen or automatic install waits for.
    @Published private(set) var hold: Activity.Hold?
    /// The owner chose Quit while a backup runs and an update is downloaded.
    @Published private(set) var quitDeferred = false

    /// Reads what the app is doing; set by the app at launch.
    var activity: () -> Activity = { Activity() }
    /// The lock a backup run holds; another file in the tests.
    var lockFile = Paths.lock
    /// Quits the app; replaced in the tests.
    var quit: () -> Void = { NSApp.terminate(nil) }

    /// The feed of this build, as Info.plist names it; nil in a build without updates. Sparkle is
    /// given this one (`feedURLString(for:)`): by itself it would take an address from the app's
    /// saved settings first, which any program of the user can write.
    private(set) var feed: String?

    private var controller: SPUStandardUpdaterController?
    private var observations: [NSKeyValueObservation] = []
    /// Sparkle's block that installs and relaunches, kept while the install is held back.
    private var install: (() -> Void)?
    private var installIsAutomatic = false
    /// The run lock, held from the decision to install until the app exits, so no run starts
    /// in between.
    private var runLock: Int32 = -1

    var row: UpdateRow? { UpdateRow.make(found: found, hold: hold, quitDeferred: quitDeferred) }
    var sessionInProgress: Bool { controller?.updater.sessionInProgress ?? false }

    /// Call once after launch. Starts Sparkle only in a build that has a feed and a key.
    func start(info: [String: Any] = Bundle.main.infoDictionary ?? [:]) {
        guard controller == nil, configure(info) else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller
        let updater = controller.updater
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in self?.canCheck = updater.canCheckForUpdates },
            updater.observe(\.automaticallyChecksForUpdates, options: [.initial, .new]) { [weak self] updater, _ in self?.checksAutomatically = updater.automaticallyChecksForUpdates },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.initial, .new]) { [weak self] updater, _ in self?.installsAutomatically = updater.automaticallyDownloadsUpdates },
            updater.observe(\.lastUpdateCheckDate, options: [.initial, .new]) { [weak self] updater, _ in self?.lastCheck = updater.lastUpdateCheckDate },
        ]
        enabled = true
        // Sparkle checks on its own schedule, and only once the owner has agreed.
        controller.startUpdater()
    }

    /// Takes the feed from Info.plist. False if the build has none, or one Sparkle shouldn't be
    /// started with, which the Updates tab then says.
    func configure(_ info: [String: Any]) -> Bool {
        do {
            guard let configuration = try UpdateConfiguration.read(info) else { return false }
            feed = configuration.feed.absoluteString
            return true
        } catch {
            problem = "\(error)"
            return false
        }
    }

    /// Check for Updates and Check Now; also brings a waiting update's window to the front.
    func check() {
        controller?.checkForUpdates(nil)
    }

    /// These write Sparkle's saved choices. Never called at launch: Sparkle's prompt asks first.
    func setChecksAutomatically(_ on: Bool) { controller?.updater.automaticallyChecksForUpdates = on }
    func setInstallsAutomatically(_ on: Bool) { controller?.updater.automaticallyDownloadsUpdates = on }

    /// Call whenever what the app is doing may have changed: a run started or ended, a helper
    /// call returned, a window closed. Starts a held-back install or a deferred quit if it may.
    func activityChanged() {
        // Called often, for instance with every step of a backup's progress: nothing to ask
        // about unless something waits.
        guard quitDeferred || install != nil else { return }
        let activity = activity()
        if quitDeferred && !activity.backup {
            quit()
            return
        }
        guard let install else { return }
        if let hold = activity.hold(automatic: installIsAutomatic) {
            if hold != self.hold { self.hold = hold }
            return
        }
        // A run that starts this instant has the lock: wait for it like for any other.
        guard takeRunLock() else {
            if hold != .backup { hold = .backup }
            return
        }
        self.install = nil
        hold = nil
        install()
    }

    /// Asked by the app delegate. True if the quit is put off until the backup has ended.
    func defersQuit(bySystem: Bool) -> Bool {
        guard Activity.defersQuit(bySystem: bySystem, backup: activity().backup, downloaded: downloaded) else { return false }
        quitDeferred = true
        return true
    }

    private func takeRunLock() -> Bool {
        if runLock >= 0 { return true }
        try? FileManager.default.createDirectory(at: lockFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Close-on-exec: a program the app starts, Sparkle's installer among them, must not
        // inherit the lock and keep runs out after the app has gone.
        let descriptor = open(lockFile.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        // Without the file nobody can hold the lock either.
        guard descriptor >= 0 else { return true }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return false
        }
        runLock = descriptor
        return true
    }

    private func releaseRunLock() {
        guard runLock >= 0 else { return }
        close(runLock)
        runLock = -1
    }

    /// The owner asks for the install that waits: from here on it is one they chose, which
    /// doesn't wait for the app's windows. It still waits for a backup or other work.
    func installHeldBack() {
        guard install != nil else { return }
        installIsAutomatic = false
        activityChanged()
    }

    private func keep(_ install: @escaping () -> Void, automatic: Bool) {
        self.install = install
        installIsAutomatic = automatic
        activityChanged()
    }

    // What the delegate methods below do, without Sparkle's types, so the tests can ask.

    /// Every check is refused during a full restore, also one the owner starts.
    func mayCheck() -> Bool { !activity().restore }

    /// The owner chose to install, or `activityChanged` started a held-back install. True if
    /// the install has to wait; `install` is then called once it may go on.
    func postpones(version: String, install: @escaping () -> Void) -> Bool {
        // Already decided and locked: this is the install `activityChanged` started.
        if runLock >= 0 { return false }
        if activity().hold(automatic: false) == nil && takeRunLock() { return false }
        found = version
        keep(install, automatic: false)
        return true
    }

    /// An update was downloaded without asking. Sparkle would install it when the app quits,
    /// which for a menu bar app may be never: install it once nothing is disturbed.
    func takeOver(version: String, install: @escaping () -> Void) {
        found = version
        downloaded = true
        keep(install, automatic: true)
    }

    func didDownload(version: String) {
        found = version
        downloaded = true
    }

    /// The session is over, whatever the outcome: nothing waits any more.
    func sessionEnded() {
        install = nil
        hold = nil
        downloaded = false
        found = nil
        releaseRunLock()
        // The quit only waited because of the update.
        if quitDeferred { quit() }
    }

    /// Sparkle's "Ready to Install" window has one button, Install and Relaunch, and it is spent
    /// once pressed. While the install waits, the menu says so instead.
    private func hideSpentInstallWindow() {
        for window in NSApp.windows where window.isVisible {
            guard let controller = window.windowController, String(describing: type(of: controller)) == "SUStatusController" else { continue }
            window.orderOut(nil)
        }
    }
}

extension Updater: SPUUpdaterDelegate {
    /// Asked before the saved settings and Info.plist, so the feed is always the build's own.
    func feedURLString(for updater: SPUUpdater) -> String? {
        feed
    }

    /// Asked for every check, also one the owner starts.
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if !mayCheck() {
            throw NSError(domain: "me.0x23.pbs-mackup.updates", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "PBS Mackup doesn't check for updates while a restore is under way.",
            ])
        }
    }

    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        mayCheck()
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        found = item.displayVersionString
        lastError = nil
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        found = nil
        lastError = nil
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        didDownload(version: item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard postpones(version: item.displayVersionString, install: installHandler) else { return false }
        hideSpentInstallWindow()
        return true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        takeOver(version: item.displayVersionString, install: immediateInstallHandler)
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let error = error as NSError
        // "You're up to date" and a check the app refused are not failures to report.
        if error.domain == SUSparkleErrorDomain && error.code == Int(SUError.noUpdateError.rawValue) { return }
        if error.domain == "me.0x23.pbs-mackup.updates" { return }
        lastError = error.localizedDescription
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        sessionEnded()
    }
}

extension Updater: SPUStandardUserDriverDelegate {
    /// For an app without a Dock icon, Sparkle would otherwise open the update window out of
    /// nowhere when a scheduled check finds something. The menu shows a row instead.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        found = update.displayVersionString
    }

    func standardUserDriverWillFinishUpdateSession() {
        if install == nil { found = nil }
    }
}
