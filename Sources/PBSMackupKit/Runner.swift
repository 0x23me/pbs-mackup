import CryptoKit
import Darwin
import Foundation
import IOKit.ps

/// One backup run: skip checks, frozen snapshot, client, cleanup, record.
public final class Runner {
    public enum Exit: Int32 { case done = 0, failed = 1, notConfigured = 2, alreadyRunning = 3 }

    private let config: Config
    private let trigger: Trigger
    /// Read every folder instead of only those the change log names.
    private let readEverything: Bool
    private var state: State
    private let start = Date()
    private var logHandle: FileHandle?
    private var logURL: URL?
    private let lock = NSLock()
    private var cancelled = false
    private var child: Child?

    public init(config: Config, trigger: Trigger, readEverything: Bool = false) {
        self.config = config
        self.trigger = trigger
        self.readEverything = readEverything
        self.state = State.load()
    }

    /// Asks the run to stop. Safe to call from a signal handler queue.
    public func cancel() {
        lock.lock()
        cancelled = true
        let client = child
        lock.unlock()
        client?.interrupt()
    }

    private var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    public func run() -> Exit {
        do { try Paths.createFolders() } catch { print("cannot create folders: \(error)"); return .failed }

        // One run at a time.
        let lockFD = open(Paths.lock.path, O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            print("a backup is already running")
            return .alreadyRunning
        }
        defer { close(lockFD) }

        // Before loading state: it may still be in the support folder.
        Paths.takeOverFromSupport()
        state = State.load()
        stopOrphanedClient()
        removeLeftovers()
        if Pause.isOn && trigger == .scheduled {
            print("automatic backups are paused")
            return .done
        }
        // launchd starts us every few minutes; only proceed when a backup is due.
        if trigger == .scheduled, !Runner.isDue(state, intervalMinutes: config.interval, now: start) {
            print("the next backup is not due yet")
            return .done
        }

        // An unsealed config could point at another server or folders, so don't even probe its
        // server. The failure goes into the run record, which the menu shows.
        guard Seal.holds(config) else {
            _ = finish(.failed, reason: Seal.configChanged, step: .setup, frozen: false, output: ClientOutput())
            return .notConfigured
        }
        if let reason = skipReason() {
            // Skipped runs retry every five minutes. While the reason is unchanged, keep the
            // first record and don't rewrite the state file.
            if trigger == .scheduled, state.last?.outcome == .skipped, state.last?.reason == reason {
                print("skipped: \(reason)")
                return .done
            }
            return finish(.skipped, reason: reason, step: nil, frozen: false, output: ClientOutput())
        }
        let client: Client
        do { client = try Client(config: config) } catch {
            _ = finish(.failed, reason: "\(error)", step: .setup, frozen: false, output: ClientOutput())
            return .notConfigured
        }

        openLog()
        state.running = Running(pid: getpid(), start: start, trigger: trigger,
                                progress: Progress(step: .preparing, updated: Date()))
        save()
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .background], reason: "Backup to Proxmox Backup Server")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        // Take the change log position before the snapshot, so anything not yet logged at this
        // point is logged after it and picked up by the next run.
        let position = config.sources.first.flatMap { ChangeLog.position(of: realPath($0)) }

        // Snapshot, record its date (for cleanup), then mount.
        freeAtStart = LocalSnapshot.freeSpace()
        var root = ""
        var frozen = false
        do {
            let date = try LocalSnapshot.create()
            state.localSnapshot = date
            save()
            log("local snapshot \(date)" + (freeAtStart.map { "; \(LocalSnapshot.gigabytes($0)) free on the disk" } ?? ""))
            do {
                try LocalSnapshot.mount(date, at: Paths.mount)
                root = Paths.mount.path
                frozen = true
            } catch {
                LocalSnapshot.delete(date)
                state.localSnapshot = nil
                save()
                guard config.frozenSnapshot == .whenPermitted else { throw error }
                log("snapshot could not be mounted (\(error)); reading the live folders instead")
            }
        } catch {
            return finish(.failed, reason: "\(error)", step: .snapshot, frozen: false, output: ClientOutput())
        }
        defer { removeLeftovers() }

        let settings = settingsDigest(client: client)
        let plan = changedFolders(root: root, settings: settings)
        log(plan.note)
        defer { try? FileManager.default.removeItem(at: Paths.changedFolders) }

        let manifest = config.macSettingsOn ? writeSettingsManifest() : nil
        defer { try? FileManager.default.removeItem(at: Paths.settingsManifest) }

        var output = ClientOutput()
        let size = ChangedSize(config.sources.map { source in
            let path = realPath(source)
            return .init(folder: root + path, since: state.previousBackup(of: Config.archiveName(for: path)))
        }, changes: plan.changes, prefix: root, excludes: config.excludes)
        let status = backup(root: root, client: client, changed: plan.base, size: size, manifest: manifest, output: &output)
        if let estimate = size.bytes { log("new and changed files: about \(estimate) bytes, \(output.progress?.bytesRead ?? 0) read at the last report") }
        size.stop()
        changes = output.result.changeList.flatMap { $0.hasPrefix("ignored") ? "everything read: the client \($0)" : nil } ?? plan.note
        if isCancelled {
            return finish(.cancelled, reason: nil, step: nil, frozen: frozen, output: output)
        }
        // On failure keep the previous change base; the client verifies it builds on that backup.
        guard status == 0 else {
            // The client's own error names only the file it happened to be at.
            if frozen, let removed = removedSnapshot(during: .backup) {
                return finish(.failed, reason: removed, step: .backup, frozen: frozen, output: output, snapshotRemoved: true)
            }
            var reason = output.result.error ?? "The client exited with status \(status)."
            // The client aborts on a file that changes mid-read, which only happens without a
            // frozen snapshot.
            if !frozen, reason.contains("while being archived") || reason.contains("changed during capture") {
                reason += " The folders were read as they are, where a file can change while it is read. "
                    + "With Full Disk Access a backup reads from a frozen snapshot instead."
            }
            return finish(.failed, reason: reason, step: .backup, frozen: frozen, output: output)
        }

        state.running?.progress = Progress(step: .checking, updated: Date())
        save()
        let check = checkSample(client: client, snapshot: output.snapshot, root: root)
        state.running?.progress = Progress(step: .cleaningUp, updated: Date())
        save()
        // Without the snapshot there is nothing to compare with: files then "differ" or none is
        // found to check, and neither says anything about the backup.
        if frozen, !check.mismatches.isEmpty || !check.unrestored.isEmpty || (check.checked == 0 && (config.sampleFiles ?? 20) > 0),
           let removed = removedSnapshot(during: .check) {
            state.changeBase = nil
            return finish(.failed, reason: removed, step: .verify, frozen: frozen, output: output, snapshotRemoved: true)
        }
        guard check.mismatches.isEmpty else {
            // Don't build on a backup that failed verification: next run reads everything.
            state.changeBase = nil
            var reason = "\(check.mismatches.count) of \(check.checked) files restored as a check differ from what was backed up: \(Runner.named(check.mismatches))"
            if !check.unrestored.isEmpty {
                reason += ". \(check.unrestored.count) could not be restored: \(Runner.named(check.unrestored))"
            }
            return finish(.failed, reason: reason, step: .verify, frozen: frozen, output: output, check: check)
        }
        // The position matches this run's snapshot, so it's only a valid base paired with this
        // backup, and only once the check passed. With no position, drop the old base too: it's
        // no longer the newest backup.
        state.changeBase = position.flatMap { position in
            output.snapshot.map { ChangeBase(position: position, snapshot: $0, settings: settings) }
        }
        // Reading everything (no change list, or the client ignored it) counts as a full read.
        if plan.base == nil || output.result.changeList?.hasPrefix("ignored") == true {
            state.lastFullRead = start
        }
        // Files that could not be restored say nothing about what was backed up: no file was
        // found to differ, so the backup stays the base for the next one. But a backup that
        // can't be restored from is a failure all the same.
        guard check.unrestored.isEmpty else {
            let compared = check.checked - check.unrestored.count
            var reason = "\(check.unrestored.count) of \(check.checked) files could not be restored from the new backup to check them: \(Runner.named(check.unrestored))"
            if compared == 1 { reason += ". The other file was restored and is identical." }
            if compared > 1 { reason += ". The other \(compared) were restored and are identical." }
            return finish(.failed, reason: reason, step: .verify, frozen: frozen, output: output, check: check)
        }
        return finish(.success, reason: nil, step: nil, frozen: frozen, output: output, check: check)
    }

    /// The first five of `items`, for a reason.
    private static func named(_ items: [String]) -> String {
        items.prefix(5).joined(separator: "; ") + (items.count > 5 ? "; …" : "")
    }

    /// What the check after a backup found. `checked` counts every file it tried to restore.
    struct SampleResult {
        var checked = 0
        /// Files whose contents or metadata differ, and files the backup lost.
        var mismatches: [String] = []
        /// Files that could not be restored for another reason, such as a client error or an
        /// unreachable server; nothing was compared for them.
        var unrestored: [String] = []
    }

    /// Restores a few files from the new snapshot and compares each with what was backed up.
    private func checkSample(client: Client, snapshot: String?, root: String) -> SampleResult {
        var result = SampleResult()
        let count = config.sampleFiles ?? 20
        guard let snapshot, count > 0, !config.sources.isEmpty else { return result }
        // Restored files are plaintext copies of arbitrary home files, so restore into a
        // private folder that gets cleaned up later if this run doesn't (`Scratch`).
        let scratch: Scratch
        do { scratch = try Scratch(.check) } catch {
            result.unrestored = ["no folder to restore into: \(error)"]
            return result
        }
        let staging = scratch.folder
        defer { scratch.remove() }
        let share = max(1, count / config.sources.count)
        // The picker skips excluded files, but only for exclude patterns it can evaluate.
        let judged = config.excludes.allSatisfy(SampleCheck.canJudge)
        for source in config.sources {
            let path = realPath(source)
            let folder = URL(fileURLWithPath: root + path)
            for relative in SampleCheck.pick(in: folder, count: share, maxBytes: 200_000_000 / Int64(config.sources.count),
                                             excludes: config.excludes) {
                if isCancelled { return result }
                let original = folder.appendingPathComponent(relative)
                // Live folders: a file modified since the run started can't be compared.
                if root.isEmpty, let modified = try? original.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   modified >= start { continue }
                let target = staging.appendingPathComponent("\(result.checked)")
                do {
                    try SampleCheck.restore(relative, in: folder, into: target) { item, into in
                        _ = try client.capture(["catalog", "extract", snapshot, Config.archiveName(for: path), Client.pathArgument(item), into.path])
                    }
                } catch {
                    // A missing file is only OK if the picker couldn't judge the excludes or
                    // `mayBeAbsent` allows it; otherwise the backup lost it.
                    if Client.isMissingPath(error) {
                        if !judged || SampleCheck.mayBeAbsent(relative, in: folder, liveSince: root.isEmpty ? start : nil) { continue }
                        result.checked += 1
                        result.mismatches.append("\(relative) (cannot be restored: \(error))")
                    } else {
                        result.checked += 1
                        result.unrestored.append("\(relative) (\(error))")
                    }
                    log("could not restore \(relative) to check it: \(error)")
                    continue
                }
                result.checked += 1
                let differences = SampleCheck.differences(original: original, restored: target.appendingPathComponent(original.lastPathComponent))
                if !differences.isEmpty { result.mismatches.append("\(relative) (\(differences.joined(separator: ", ")))") }
                log("checked \(relative): \(differences.isEmpty ? "identical" : differences.joined(separator: ", "))")
            }
        }
        return result
    }

    private func realPath(_ source: String) -> String { Config.realPath(source) }

    // MARK: - Changes

    /// How this run chose what to read, for the run record.
    private var changes: String?

    static func isDue(_ state: State, intervalMinutes: Int, now: Date) -> Bool {
        // 30 s slack: launchd's timer isn't exact.
        now.timeIntervalSince(state.nextRun(intervalMinutes: intervalMinutes)) >= -30
    }

    /// The change log is advisory, so force a full read every 7 days. Returns the reason, or nil.
    static func fullReadOverdue(_ state: State, now: Date) -> String? {
        guard let last = state.lastFullRead else { return "no full read on record" }
        return now.timeIntervalSince(last) > 7 * 24 * 3600 ? "the last full read is more than seven days old" : nil
    }

    /// Digest of everything besides file contents that affects a backup (sources, excludes,
    /// client binary). If it changes, folders reused from the previous backup could be wrong.
    private func settingsDigest(client: Client) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: client.executable.path)
        let size = "\(attributes?[.size] ?? 0)", modified = "\(attributes?[.modificationDate] ?? 0)"
        // In steps: as one expression it can take the type checker longer than it allows.
        var parts: [String] = config.sources.map(realPath)
        parts.append("--")
        parts += Config.defaultExcludes
        parts += config.excludes
        parts += ["--", client.executable.path, size, modified]
        return SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8)).hex()
    }

    /// Writes the folders changed since the last good run for the client to read. `base` is
    /// the backup time the list is relative to; nil means read everything, with `note` saying why.
    private func changedFolders(root: String, settings: String) -> (base: String?, changes: ChangeLog.Changes?, note: String) {
        if readEverything { return (nil, nil, "everything read: asked to") }
        guard let base = state.changeBase else { return (nil, nil, "everything read: no earlier backup to build on") }
        if let overdue = Runner.fullReadOverdue(state, now: start) { return (nil, nil, "everything read: \(overdue)") }
        guard base.settings == settings else { return (nil, nil, "everything read: folders, exclusions or the client changed") }
        guard let time = base.snapshot.split(separator: "/").last else { return (nil, nil, "everything read: no earlier backup to build on") }
        let roots = config.sources.map(realPath)
        switch ChangeLog.changes(below: roots, since: base.position, marker: Paths.changeMarker) {
        case .unusable(let reason):
            return (nil, nil, "everything read: \(reason)")
        case .changes(let found):
            do {
                try FileManager.default.createDirectory(at: Paths.guarded, withIntermediateDirectories: true)
                try found.records(prefix: root).write(to: Paths.changedFolders, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.changedFolders.path)
            } catch {
                return (nil, nil, "everything read: \(error.localizedDescription)")
            }
            return (String(time), found, "\(found.folders.union(found.subtrees).count) changed folders read, the rest taken over from \(base.snapshot)")
        }
    }

    // MARK: - Steps

    private func skipReason() -> String? {
        guard let server = config.server else { return nil }
        if !Reachability.canConnect(host: server.host, port: server.port, timeout: 5) {
            return "The server \(server.host) is not reachable."
        }
        return Runner.batterySkip(trigger: trigger, battery: Power.battery(),
                                  lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// Scheduled runs skip on battery below 20 % or in Low Power Mode; manual runs never do.
    /// The reason omits the exact charge so it stays identical across retries (see `run`).
    static func batterySkip(trigger: Trigger, battery: (percent: Int, onAC: Bool)?, lowPowerMode: Bool) -> String? {
        guard trigger == .scheduled, let battery, !battery.onAC, battery.percent < 20 || lowPowerMode else { return nil }
        return battery.percent < 20 ? "On battery below 20 %." : "On battery in Low Power Mode."
    }

    /// Writes the manifest of settings outside the backed-up folders for the client to upload.
    /// Returns nil on failure; the backup continues without it.
    private func writeSettingsManifest() -> URL? {
        let manifest = SettingsManifest.capture()
        log("login items: " + (manifest.loginItems.reason ?? "\(manifest.loginItems.items.count) recorded"))
        do {
            try FileManager.default.createDirectory(at: Paths.guarded, withIntermediateDirectories: true)
            try manifest.encoded().write(to: Paths.settingsManifest, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.settingsManifest.path)
            return Paths.settingsManifest
        } catch {
            log("the settings manifest could not be written: \(error)")
            return nil
        }
    }

    /// With Mac Settings (beta) on, the manifest is uploaded as a separate encrypted blob
    /// (`settings.conf`), which `Client.archives(in:)` skips.
    static func backupArguments(config: Config, root: String, changed base: String?, manifest: URL?) -> [String] {
        var arguments = ["backup"]
        for source in config.sources {
            let path = Config.realPath(source)
            arguments.append("\(Config.archiveName(for: path)):\(root)\(path)")
        }
        if config.macSettingsOn, let manifest { arguments.append("\(Client.settingsBlob):\(manifest.path)") }
        arguments += ["--backup-id", config.backupID, "--change-detection-mode=metadata", "--crypt-mode", "encrypt",
                      "--progress-json", "true", "--skip-placeholders", "true", "--skip-tm-excluded", "true"]
        // Use `--exclude=`: a separate pattern starting with `-` would be parsed as an option.
        for pattern in Config.defaultExcludes + config.excludes { arguments.append("--exclude=\(pattern)") }
        if let base { arguments += ["--changed-dirs", Paths.changedFolders.path, "--changed-dirs-base", base] }
        return arguments
    }

    private func backup(root: String, client: Client, changed base: String?, size: ChangedSize, manifest: URL?, output: inout ClientOutput) -> Int32 {
        let arguments = Runner.backupArguments(config: config, root: root, changed: base, manifest: manifest)
        log("client: \(client.executable.path) \(arguments.joined(separator: " "))")

        let child: Child
        do { child = try client.start(arguments, mergingErrors: true) } catch {
            output.read("Error: cannot start the client: \(error.localizedDescription)")
            return -1
        }
        lock.lock(); self.child = child; lock.unlock()
        if isCancelled { child.interrupt() }
        state.running?.clientPID = child.pid
        state.running?.progress = Progress(step: .backingUp, updated: Date())
        save()
        var pending = Data()
        var upload = UploadSpeed()
        var ended = false
        while !ended {
            let chunk = child.output.availableData
            // EOF terminates the last line, which may lack a newline.
            ended = chunk.isEmpty
            pending.append(ended && !pending.isEmpty ? Data([0x0A]) : chunk)
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self)
                pending.removeSubrange(pending.startIndex...newline)
                // Progress records arrive every second; they go to the state file, not the log.
                guard output.read(line) else { log(line); continue }
                if let progress = output.progress {
                    let seconds = Int(progress.elapsed)
                    // Bytes on the wire; older clients only report bytes uploaded.
                    let speed = upload.add(bytes: progress.bytesSent ?? progress.bytesUploaded, at: progress.elapsed)
                    // A chunk moves from read to on its way at once, which could take the bar back.
                    let done = progress.bytesDone.map { max($0, state.running?.progress.bytesDone ?? 0) }
                    state.running?.progress = Progress(
                        step: .backingUp, processed: Progress.text(progress.bytesProcessed), uploaded: Progress.text(progress.bytesUploaded),
                        elapsed: seconds < 90 ? "\(seconds) s" : "\(seconds / 60) min", entries: progress.entries,
                        bytesProcessed: progress.bytesProcessed, bytesUploaded: progress.bytesUploaded,
                        speed: speed.flatMap(UploadSpeed.text), bitsPerSecond: speed,
                        bytesDone: done, bytesToRead: size.bytes, path: progress.path, updated: Date())
                    save()
                }
            }
        }
        let status = child.wait()
        lock.lock(); self.child = nil; lock.unlock()
        return status
    }

    /// Kills a client left behind by a run tool that died; it would keep the backup group locked
    /// on the server and the snapshot mounted.
    private func stopOrphanedClient() {
        guard let stale = state.running else { return }
        // Pids are reused, so check it's still that client: it must have started before its run
        // last wrote progress.
        if let pid = stale.clientPID, pid != getpid(),
           Running.isProcess(pid, program: "proxmox-backup-client", startedBy: stale.progress.updated.addingTimeInterval(1)) {
            kill(pid, SIGTERM)
            for _ in 0..<50 where kill(pid, 0) == 0 { usleep(100_000) }
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
        state.running = nil
        save()
    }

    /// Free space when the run began, for the reason given when macOS removes the snapshot.
    private var freeAtStart: Int64?

    /// The reason to give if macOS removed this run's snapshot; nil while it is still there.
    private func removedSnapshot(during use: LocalSnapshot.Use) -> String? {
        guard let date = state.localSnapshot, LocalSnapshot.wasRemoved(date, mountedAt: Paths.mount) else { return nil }
        log("the local snapshot \(date) is gone: macOS removed it"
            + (LocalSnapshot.freeSpace().map { "; \(LocalSnapshot.gigabytes($0)) free on the disk now" } ?? ""))
        return LocalSnapshot.removedReason(during: use, freeAtStart: freeAtStart)
    }

    /// Unmounts and deletes our snapshot (this run's or an interrupted one's) and removes
    /// scratch folders left by commands that were killed.
    private func removeLeftovers() {
        Scratch.removeLeftovers()
        LocalSnapshot.unmount(Paths.mount)
        Paths.removeNamesFromCache()
        if let date = state.localSnapshot {
            LocalSnapshot.delete(date)
            state.localSnapshot = nil
            save()
        }
    }

    private func finish(_ outcome: Outcome, reason: String?, step: Step?, frozen: Bool, output: ClientOutput,
                        check: SampleResult? = nil, snapshotRemoved: Bool = false) -> Exit {
        // A run that fails verification still created a snapshot; record it.
        let record = RunRecord(start: start, end: Date(), trigger: trigger, outcome: outcome, reason: reason, step: step,
                               snapshot: outcome == .success || step == .verify ? output.snapshot : nil, frozen: frozen,
                               result: output.result, checkedFiles: check?.checked,
                               mismatches: check.flatMap { $0.mismatches.isEmpty ? nil : $0.mismatches },
                               unrestored: check.flatMap { $0.unrestored.isEmpty ? nil : $0.unrestored },
                               changes: changes, log: logURL?.path, snapshotRemoved: snapshotRemoved ? true : nil)
        log("run \(outcome.rawValue)\(reason.map { ": " + $0 } ?? "")")
        state.finish(record)
        save()
        print("\(outcome.rawValue)\(reason.map { ": " + $0 } ?? "")\(record.snapshot.map { " " + $0 } ?? "")")
        try? logHandle?.close()
        Runner.removeOldLogs()
        return outcome == .failed ? .failed : .done
    }

    // MARK: - Log and state

    private func save() {
        do { try state.save() } catch { log("cannot write the state file: \(error)") }
    }

    private func openLog() {
        guard let (url, handle) = Runner.createLog(in: Paths.logs, startedAt: start) else { return }
        logHandle = handle
        logURL = url
    }

    /// Creates and opens a new mode-0600 log file. Logs contain file names, so we never open an
    /// existing file or follow a symlink (file or folder): a planted link could expose the log
    /// or make us overwrite an arbitrary file. Same-second logs get a numeric suffix.
    static func createLog(in folder: URL, startedAt start: Date) -> (URL, FileHandle)? {
        try? Paths.createLogs(folder)
        let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HHmmss"
        let stem = formatter.string(from: start)
        for number in 1...20 {
            let name = number == 1 ? "\(stem).log" : "\(stem)-\(number).log"
            let file = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if file >= 0 { return (folder.appendingPathComponent(name), FileHandle(fileDescriptor: file, closeOnDealloc: true)) }
            guard errno == EEXIST else { return nil }
        }
        return nil
    }

    private func log(_ line: String) {
        logHandle?.write(Data((line + "\n").utf8))
    }

    /// Logs are kept for 30 days.
    static func removeOldLogs(in folder: URL = Paths.logs, now: Date = Date()) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in files {
            if let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               now.timeIntervalSince(modified) > 30 * 86400 {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

enum Reachability {
    /// True when a TCP connection to `host:port` opens within `timeout` seconds.
    static func canConnect(host: String, port: Int, timeout: Int) -> Bool {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else { return false }
        defer { freeaddrinfo(list) }
        var entry: UnsafeMutablePointer<addrinfo>? = first
        while let info = entry {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                defer { close(fd) }
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
                let result = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if result == 0 { return true }
                if errno == EINPROGRESS {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&descriptor, 1, Int32(timeout * 1000)) == 1 {
                        var failure: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        getsockopt(fd, SOL_SOCKET, SO_ERROR, &failure, &length)
                        if failure == 0 { return true }
                    }
                }
            }
            entry = info.pointee.ai_next
        }
        return false
    }
}

enum Power {
    /// Charge and power source of the built-in battery; nil on a Mac without one.
    static func battery() -> (percent: Int, onAC: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let charge = description[kIOPSCurrentCapacityKey] as? Int,
                  let full = description[kIOPSMaxCapacityKey] as? Int, full > 0 else { continue }
            return (charge * 100 / full, description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue)
        }
        return nil
    }
}
