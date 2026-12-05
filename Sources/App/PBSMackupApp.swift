import AppKit
import PBSMackupKit
import ServiceManagement
import SwiftUI
import UserNotifications

@main
enum Main {
    @MainActor static func main() {
        #if DEBUG
        if let at = CommandLine.arguments.firstIndex(of: "--render") {
            Render.run(Array(CommandLine.arguments[(at + 1)...]))
        }
        #endif
        PBSMackupApp.main()
    }
}

struct PBSMackupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = StatusModel()

    var body: some Scene {
        MenuBarExtra {
            StatusMenu(model: model)
        } label: {
            MenuBarLabel(symbol: model.symbol)
        }
        .menuBarExtraStyle(.window)
        // Without this the panel grows but never shrinks: after a backup it kept the taller
        // running-state height with the shorter menu centered in it.
        .windowResizability(.contentSize)

        Window(TimelineView.title, id: "timeline") {
            TimelineView()
        }

        Window("Backup Settings", id: "settings") {
            SettingsView()
        }
        .windowResizability(.contentMinSize)

        Window(RestoreModel.title, id: "restore") {
            RestoreView()
        }
        .windowResizability(.contentSize)

        WindowGroup(LoginItemsView.title, id: "login-items", for: LoginItemsRequest.self) { $request in
            if let request { LoginItemsView(request: request) }
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Sparkle installs a downloaded update when the app quits. If a backup is running then,
    /// the quit waits for it (see `Activity.defersQuit`), unless macOS is logging out, restarting
    /// or shutting down.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Updater.shared.defersQuit(bySystem: AppDelegate.quitIsBySystem(NSAppleEventManager.shared().currentAppleEvent)) ? .terminateCancel : .terminateNow
    }

    /// Whether a quit event comes from a logout, restart or shutdown. macOS says why it asks an
    /// app to quit; a quit from the menu or the Dock has no reason.
    static func quitIsBySystem(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let reason = event?.attributeDescriptor(forKeyword: kAEQuitReason)?.enumCodeValue else { return false }
        return [kAELogOut, kAEReallyLogOut, kAEShowRestartDialog, kAERestart, kAEShowShutdownDialog, kAEShutDown].contains(reason)
    }
}

private struct MenuBarLabel: View {
    let symbol: String
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        #if DEBUG
        Image(systemName: symbol).onAppear { Shot.take(openWindow) }
        #else
        Image(systemName: symbol).task { await openUnfinishedRestore() }
        #endif
    }

    /// After the post-restore login (or a failed restore), opens the restore window so the user
    /// can finish and the restore helper is removed. On success, re-stores the token and key
    /// first: the window reports the result and the login items step needs them.
    private func openUnfinishedRestore() async {
        guard RestoreModel.daemon.status == .enabled, let state = try? await RestoreDaemon.status(),
              state.phase == .done || state.phase == .failed else { return }
        if state.phase == .done { await RestoreModel.storeSecretsAgain() }
        openWindow(id: "restore")
        NSApp.activate(ignoringOtherApps: true)
        if state.phase == .done { await offerLoginItems(of: state.snapshot) }
    }

    /// Offers the restored snapshot's login items once, if Mac Settings (beta) is on in the
    /// restored config and the snapshot has them.
    /// Keyed by snapshot name, not a bool: UserDefaults are restored with the home folder, so a
    /// flag would carry over from an earlier restore.
    private func offerLoginItems(of snapshot: String) async {
        let key = "loginItemsOffered"
        guard (try? Config.load())?.macSettingsOn == true, UserDefaults.standard.string(forKey: key) != snapshot,
              let snapshots = try? await RunTool.decode([Client.Snapshot].self, ["snapshots"]) else { return }
        UserDefaults.standard.set(snapshot, forKey: key)
        guard snapshots.first(where: { $0.name == snapshot })?.hasSettings == true else { return }
        openWindow(id: "login-items", value: LoginItemsRequest(snapshot: snapshot, hasSettings: true))
    }
}

/// Watches the state file and backs the menu's actions.
@MainActor
final class StatusModel: ObservableObject {
    enum Status { case notSetUp, idle, running, waiting, paused, failing }

    @Published var state = State.load()
    /// Whether the state file's running process is still alive, as of the last `reload`.
    @Published var live = false
    @Published var paused = Pause.isOn
    @Published var configured = FileManager.default.fileExists(atPath: Paths.config.path)
    /// Backup interval in minutes; re-read when the config file changes.
    @Published var interval = 60
    private var configWritten: Date?
    @Published var agent = ""
    @Published var fullDiskAccess = FullDiskAccess.granted
    /// A full restore is under way (see `FullRestore.underWay`), as of the last look.
    @Published var restoring = false
    private var restoreAsked = Date.distantPast
    private var watchers: [FolderWatcher] = []
    private var timer: Timer?

    init() {
        // The state and pause files may still be in the support folder.
        Paths.takeOverFromSupport()
        // Delete preview files left by a previous launch (e.g. after a crash), and ours on quit.
        Paths.emptyPreview()
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            Paths.emptyPreview()
        }
        #if DEBUG
        let launched = Shot.request == nil
        #else
        let launched = true
        #endif
        if launched {
            registerJobs()
            startUpdater()
        }
        // Config lives in the support folder; state and pause files in the guarded folder (the
        // same folder in debug builds). Watching both triggers reloads. The timer catches what
        // causes no folder event: Full Disk Access toggled, three days without a backup, a run
        // tool that died with its record still in the state file, a config edited in place.
        for folder in Set([Paths.support.path, Paths.guardedSupport.path]) {
            watchers.append(FolderWatcher(URL(fileURLWithPath: folder)) { [weak self] in self?.reload() })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.reload() } }
        timer?.tolerance = 10
        reload()
    }

    func reload() {
        let fresh = State.load()
        if fresh != state { state = fresh }
        let going = fresh.running?.isLive == true
        if going != live { live = going }
        let pause = Pause.isOn
        if pause != paused { paused = pause }
        let hasConfig = FileManager.default.fileExists(atPath: Paths.config.path)
        if hasConfig != configured { configured = hasConfig }
        // Re-read the interval only when the config's mtime changes.
        let file = Paths.config.resolvingSymlinksInPath().path
        let written = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
        if written != configWritten {
            configWritten = written
            let minutes = (try? Config.load())?.interval ?? 60
            if minutes != interval { interval = minutes }
        }
        let access = FullDiskAccess.granted
        if access != fullDiskAccess { fullDiskAccess = access }
        // Asked of launchd, so not with every step of a backup's progress. The menu reloads
        // when it opens; what decides about an update asks afresh.
        if Updater.shared.enabled, Date().timeIntervalSince(restoreAsked) > 10 {
            restoreAsked = Date()
            let restore = FullRestore.underWay
            if restore != restoring { restoring = restore }
        }
        // A run that ended lets jobs be registered that waited for it, and an update be installed.
        if jobsWait && !going { registerJobs() }
        Updater.shared.activityChanged()
        notify()
    }

    /// Starts Sparkle (in a release build) and tells it how to find out what the app is doing.
    private func startUpdater() {
        let updater = Updater.shared
        updater.activity = {
            Activity(backup: State.load().running?.isLive == true, restore: FullRestore.underWay, helperCalls: RunTool.inFlight,
                     windows: NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel) })
        }
        // A closed window may be what an automatic install waited for. Asked a moment later,
        // when the window is gone from the list.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
            DispatchQueue.main.async { updater.activityChanged() }
        }
        updater.start()
    }

    /// Notifies when backups keep failing or none succeeded in three days. Sent notices are
    /// tracked in UserDefaults so each is shown once.
    private func notify() {
        let defaults = UserDefaults.standard
        var notices = defaults.data(forKey: "notices").flatMap { try? JSONDecoder().decode(Notices.self, from: $0) } ?? Notices()
        guard let notice = notices.check(state) else { return }
        defaults.set(try? JSONEncoder().encode(notices), forKey: "notices")
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = notice.title
            content.body = notice.body
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    var status: Status {
        if !configured { return .notSetUp }
        if live { return .running }
        if state.last?.outcome == .failed { return .failing }
        if paused { return .paused }
        if state.last?.outcome == .skipped { return .waiting }
        return .idle
    }

    var symbol: String {
        switch status {
        case .notSetUp: "externaldrive.badge.questionmark"
        case .idle: "externaldrive.badge.timemachine"
        case .running: "arrow.triangle.2.circlepath"
        case .waiting: "externaldrive.badge.minus"
        case .paused: "pause.circle"
        case .failing: "externaldrive.badge.exclamationmark"
        }
    }

    /// When the next backup is due, by the run tool's rule. launchd checks every 5 minutes, so it
    /// starts within 5 minutes of this.
    var nextRun: Date { max(Date(), state.nextRun(intervalMinutes: interval)) }

    // MARK: Actions

    /// A job that carries backup runs still has to be registered again, once the run that is
    /// in progress has ended; `reload` tries again.
    private var jobsWait = false

    /// Registers the bundled launchd jobs (`Identity.jobs`): scheduled backups, manual backups,
    /// and the XPC helper.
    func registerJobs() {
        // launchd keeps running the run tool from where the app was at registration. Re-register
        // when the app moved (e.g. build folder -> /Applications) or was replaced by another build.
        let plists = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents")
        let built = Bundle.main.executableURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
        let defaults = UserDefaults.standard
        // One record for all jobs is what the app kept before; each job has its own now.
        defaults.removeObject(forKey: "registeredJob")
        let running = State.load().running?.isLive == true
        jobsWait = false
        for job in Identity.jobs {
            let plist = (try? String(contentsOf: plists.appendingPathComponent("\(job).plist"), encoding: .utf8)) ?? ""
            let current = Bundle.main.bundlePath + "\n" + "\(built?.timeIntervalSince1970 ?? 0)" + "\n" + plist
            let key = "registeredJob.\(job)"
            let service = SMAppService.agent(plistName: "\(job).plist")
            let step = JobRegistration.step(recorded: defaults.string(forKey: key), current: current, enabled: service.status == .enabled,
                                            carriesRuns: job != Identity.helperLabel, running: running)
            switch step {
            case .leave:
                break
            case .wait:
                jobsWait = true
            case .register, .replace:
                if step == .replace { try? service.unregister() }
                // Ignore the error if the job ends up enabled anyway.
                do { try service.register() } catch {
                    if service.status != .enabled { agent = "The backup job could not be registered: \(error.localizedDescription)" }
                }
                // Recorded only now: a record written before would make the next launch think
                // a job is registered that an interruption kept from being registered.
                if service.status == .enabled { defaults.set(current, forKey: key) }
            }
            if service.status == .requiresApproval { agent = "Allow PBS Mackup under Login Items in System Settings." }
        }
    }

    /// Kickstarts the manual-backup job. It isn't a background job, so launchd doesn't throttle it.
    func backUpNow() {
        tool("/bin/launchctl", ["kickstart", "gui/\(getuid())/\(Identity.manualLabel)"])
    }

    /// Only signals a live run: a stale record's pid may have been reused by another process.
    func cancel() {
        if let running = state.running, running.isLive { kill(running.pid, SIGTERM) }
    }

    /// Pause is its own file (see `Pause`); only the run tool writes the state file.
    func togglePause() {
        try? Pause.set(!Pause.isOn)
        reload()
    }

    var log: URL? { Paths.logToOpen(state.last?.log) }

    /// Opens a copy of the last log from the preview cache: the original is in a folder where
    /// macOS would prompt before letting the viewer app read it (see `Paths.copyToLookAt`).
    func openLog() {
        guard let log, let copy = try? Paths.copyToLookAt(log) else { return }
        NSWorkspace.shared.open(copy)
    }

    static func openFullDiskAccess() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
    }

    static func openAutomation() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
    }
}

/// Whether and how to register one launchd job again. Registering a job again stops what it
/// runs, so the two jobs that carry backup runs wait for a run in progress. That matters after
/// an update that replaced the app under a run. The helper doesn't wait: nothing of the new app
/// works without it, and the app starts no update while a call to it is in flight.
enum JobRegistration {
    enum Step: Equatable { case leave, register, replace, wait }

    /// `recorded` is what the app noted when it last registered the job, `current` the same for
    /// this build: where the app is, when it was built, and the job's definition.
    static func step(recorded: String?, current: String, enabled: Bool, carriesRuns: Bool, running: Bool) -> Step {
        if recorded == current { return enabled ? .leave : .register }
        if !enabled { return .register }
        return carriesRuns && running ? .wait : .replace
    }
}

struct StatusMenu: View {
    @ObservedObject var model: StatusModel
    @ObservedObject var updater = Updater.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(headline).font(.title3.bold()).accessibilityIdentifier("status.headline")
                ForEach(details, id: \.text) { line in
                    Text(line.text).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(line.oneLine ? 1 : nil).truncationMode(.middle).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier(line.id)
                }
                if model.status == .running {
                    // Determinate if a previous backup gives the expected size; indeterminate otherwise.
                    if let progress = model.state.running?.progress, let done = progress.bytesProcessed,
                       let expected = progress.expectedBytes, expected > 0 {
                        ProgressView(value: min(Double(done), Double(expected)), total: Double(expected)).padding(.top, 4)
                    } else {
                        ProgressView().progressViewStyle(.linear).padding(.top, 4)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
            Divider().padding(.horizontal, 16)
            VStack(spacing: 0) {
                if !model.agent.isEmpty { MenuNote(text: model.agent) }
                if !model.fullDiskAccess {
                    MenuNote(text: "Full Disk Access is off, so backups read the folders as they are, not a frozen snapshot of them.")
                    MenuRow(id: "fullDiskAccess", title: "Open Full Disk Access Settings", symbol: "lock.open", opens: true) { StatusModel.openFullDiskAccess() }
                }
                if model.status == .running {
                    MenuRow(id: "cancelBackup", title: "Cancel Backup", symbol: "xmark", trailing: started) { model.cancel() }
                } else {
                    MenuRow(id: "backUpNow", title: "Back Up Now", symbol: "arrow.clockwise", trailing: nextBackup.map { "Next at \($0)" } ?? "") { model.backUpNow() }
                        .disabled(model.status == .notSetUp)
                }
                if model.paused {
                    MenuRow(id: "resume", title: "Resume Automatic Backups", symbol: "play.fill", trailing: "Paused") { model.togglePause() }
                } else {
                    MenuRow(id: "pause", title: "Pause Automatic Backups", symbol: "pause.fill") { model.togglePause() }
                }
                MenuRow(id: "browse", title: "Browse Backups…", symbol: "clock.arrow.circlepath", opens: true) {
                    openWindow(id: "timeline")
                    NSApp.activate(ignoringOtherApps: true)
                }.disabled(model.status == .notSetUp)
                MenuRow(id: "settings", title: model.status == .notSetUp ? "Set Up…" : "Settings…", symbol: "gearshape", opens: true) {
                    openWindow(id: "settings")
                    NSApp.activate(ignoringOtherApps: true)
                }
                MenuRow(id: "restore", title: "\(RestoreModel.title)…", symbol: "arrow.down.doc", opens: true) {
                    openWindow(id: "restore")
                    NSApp.activate(ignoringOtherApps: true)
                }
                MenuRow(id: "openLog", title: "Open Log", symbol: "doc.text", opens: true) { model.openLog() }.disabled(model.log == nil)
                if updater.enabled {
                    if let row = updater.row {
                        // Opens Sparkle's window for the update that waits. Nothing to choose
                        // while its install is held back or the app is about to quit for it.
                        MenuRow(id: "updateAvailable", title: row.title, symbol: "arrow.down.circle.fill", trailing: row.trailing, opens: updater.hold == nil && !updater.quitDeferred) {
                            updater.check()
                        }.disabled(updater.hold != nil || updater.quitDeferred)
                    }
                    MenuRow(id: "checkForUpdates", title: "Check for Updates…", symbol: "arrow.down.circle", opens: true) { updater.check() }
                        .disabled(!updater.canCheck || model.restoring || updater.hold != nil || updater.quitDeferred)
                }
                MenuRow(id: "quit", title: "Quit", symbol: "power") { NSApp.terminate(nil) }
            }
            .padding(6)
        }
        .frame(width: 310)
        // Also reload on open, not just on the 1-minute timer.
        .onAppear { model.reload() }
    }

    private var headline: String {
        switch model.status {
        case .notSetUp: "Not set up"
        case .idle: "Backups are up to date"
        case .running: "Backing up"
        case .waiting: "Waiting"
        case .paused: "Automatic backups are paused"
        case .failing: "Last backup failed"
        }
    }

    /// Secondary lines under the headline. All wrap except the current file name, which changes
    /// every second and would make the panel jump in height. The id is the line's accessibility
    /// identifier, for the UI tests.
    private var details: [(text: String, oneLine: Bool, id: String)] {
        var lines: [String] = []
        var file: Int?
        var lastBackup: Int?
        var next: Int?
        let state = model.state
        switch model.status {
        case .notSetUp:
            lines.append("No configuration at \(Paths.config.path).")
        case .running:
            if let progress = state.running?.progress {
                if let processed = progress.processed, let uploaded = progress.uploaded {
                    lines.append("\(processed) processed, \(uploaded) uploaded" + (progress.elapsed.map { " in \($0)" } ?? ""))
                    if let speed = progress.speed { lines.append("Uploading at \(speed)") }
                    if let path = progress.path, !path.isEmpty {
                        file = lines.count
                        lines.append((path as NSString).lastPathComponent)
                    }
                } else {
                    lines.append(progress.step.rawValue.prefix(1).uppercased() + progress.step.rawValue.dropFirst() + "…")
                }
            }
        case .waiting, .failing:
            if let reason = state.last?.reason { lines.append(reason) }
        case .idle, .paused:
            break
        }
        if let unreadable = state.last?.result.warnings?.count, unreadable > 0, model.status != .running {
            lines.append("\(unreadable) item\(unreadable == 1 ? "" : "s") could not be read and \(unreadable == 1 ? "was" : "were") left out. The log names \(unreadable == 1 ? "it" : "them").")
        }
        if let success = state.lastSuccess {
            lastBackup = lines.count
            lines.append("Last backup: \(success.end.formatted(date: .abbreviated, time: .shortened))" + summary(success))
        } else if model.status != .notSetUp {
            lastBackup = lines.count
            lines.append("No backup yet.")
        }
        if let nextBackup {
            next = lines.count
            lines.append("Next backup: \(nextBackup)")
        }
        return lines.enumerated().map { index, text in
            (text, index == file, index == lastBackup ? "status.lastBackup" : index == next ? "status.nextBackup" : "status.detail")
        }
    }

    private var nextBackup: String? {
        guard model.status != .running && model.status != .notSetUp && !model.paused else { return nil }
        let next = model.nextRun
        return next.timeIntervalSinceNow < 60 ? "within five minutes" : "about \(next.formatted(date: .omitted, time: .shortened))"
    }

    private var started: String {
        model.state.running.map { "Started \($0.start.formatted(date: .omitted, time: .shortened))" } ?? ""
    }

    private func summary(_ record: RunRecord) -> String {
        guard let data = record.result.archives.first(where: { $0.name.hasSuffix(".ppxar") }) ?? record.result.archives.first else { return "" }
        let checked = record.checkedFiles.map { $0 > 0 ? ", \($0) files checked" : "" } ?? ""
        return " (\(data.uploaded) of \(data.total) uploaded\(checked))"
    }
}

/// Round grey icon badge leading each row and note.
private struct MenuBadge: View {
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .medium))
            .frame(width: 26, height: 26)
            .background(Color.primary.opacity(0.1), in: Circle())
    }
}

/// Popover action row: badge, title, trailing text, and a chevron if it opens a window.
private struct MenuRow: View {
    /// Accessibility identifier, as `menu.<id>`; stays the same when the title changes with state.
    let id: String
    let title: String
    let symbol: String
    var trailing = ""
    var opens = false
    let action: () -> Void
    @Environment(\.isEnabled) private var enabled
    @SwiftUI.State private var hovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                MenuBadge(symbol: symbol)
                Text(title).lineLimit(1)
                Spacer(minLength: 8)
                Text(trailing).foregroundStyle(.secondary).lineLimit(1)
                if opens { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
            }
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background(Color.primary.opacity(hovered && enabled ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("menu.\(id)")
        .opacity(enabled ? 1 : 0.45)
        .onHover { hovered = $0 }
    }
}

/// Non-clickable warning between rows; text wraps.
private struct MenuNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            MenuBadge(symbol: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            // Aligns the first line with the badge's center.
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true).padding(.top, 5)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}
