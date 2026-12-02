import Foundation
import Testing
@testable import PBSMackupKit

// Defences against other processes of the same user: a run only uses a config and key that the
// app or run tool stored, and restore leftovers are removed whatever their permissions.
// A shell script fakes the client and server.

/// Fake client. `snapshot list` prints the file `snapshots`; `catalog list` succeeds only for the
/// 14:00 snapshot and otherwise fails with the text in `list-error`; `--recursive` prints `names`.
/// `catalog extract` creates the file with the uchg flag set (as Finder's lock does).
private let script = #"""
    #!/bin/sh
    home="$PBS_MACKUP_HOME"
    cat > /dev/null
    echo "$@" >> "$home/client-calls"
    ulimit -Hn > "$home/open-files"
    case "$1 $2" in
        "snapshot list") cat "$home/snapshots" 2>/dev/null || echo "[]" ;;
        "catalog list")
            case "$*" in
                *--recursive*) cat "$home/names" ;;
                *T14:00:05Z*) echo '[{"name":"a.txt","type":"file","mtime":10,"size":1}]' ;;
                *) echo "Error: $(cat "$home/list-error")" >&2; exit 255 ;;
            esac ;;
        "catalog extract")
            /bin/mkdir -p "$6"
            item="$6/$(/usr/bin/basename "$5")"
            printf 'from the backup' > "$item"
            /usr/bin/chflags uchg "$item" ;;
    esac
    """#

private let snapshot = "host/test-mac/2026-11-12T14:00:05Z"

/// Temp home with the fake client, a saved config, a token and a key.
private struct Home {
    let folder: URL
    let config: Config

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-hardening-\(UUID().uuidString)")
        let client = folder.appendingPathComponent("bin/proxmox-backup-client")
        try FileManager.default.createDirectory(at: client.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: client)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: client.path)
        setenv("PBS_MACKUP_HOME", folder.path, 1)
        config = Config(repository: "test@pbs!mac@127.0.0.1:1:store", namespace: "test", backupID: "test-mac",
                        sources: [], clientPath: client.path)
        try config.save()
        try Keychain.set(.token, Data("right-token".utf8))
        try Keychain.set(.encryptionKey, Data("KEY".utf8))
    }

    func remove() {
        unsetenv("PBS_MACKUP_HOME")
        tool("/usr/bin/chflags", ["-R", "nouchg", folder.path])
        try? FileManager.default.removeItem(at: folder)
    }

    func write(_ text: String, to name: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name))
    }

    /// Runs the debug build's pbs-mackup-run in this home. `who` sets the caller and the confirm
    /// answer (see `asTheApp`); `input` is fed on stdin via a file.
    func runTool(_ arguments: [String], _ who: [String: String] = [:], input: Data? = nil) throws -> (status: Int32, output: String, errors: String) {
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/pbs-mackup-run")
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["PBS_MACKUP_HOME": folder.path]) { $1 }.merging(who) { $1 }
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        if let input {
            try input.write(to: folder.appendingPathComponent("input"))
            process.standardInput = try FileHandle(forReadingFrom: folder.appendingPathComponent("input"))
        }
        try process.run()
        let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let complaints = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, printed, complaints)
    }
}

private func failure(_ work: () throws -> Void) -> String? {
    do { try work(); return nil } catch { return "\(error)" }
}

/// Caller identity as a debug build reads it instead of the helper connection: the app verified by
/// macOS, or an unverified caller of an unsigned build's helper. Neither means a terminal launch.
private let asTheApp = ["PBS_MACKUP_APP": "1"], unchecked = ["PBS_MACKUP_APP": "unchecked"]
/// Answers no to every Touch ID prompt; the error then contains the prompt text.
private let saysNo = ["PBS_MACKUP_CONFIRM": "refuse"]

/// This test process's name as the run tool's question shows it: a long one, as a test runner
/// outside an app has, is shortened in the middle.
func callersName() -> String {
    let name = Asker.name(of: getpid()) ?? ""
    return name.count > 60 ? name.prefix(29) + "…" + name.suffix(30) : name
}

/// Prompt text for a caller that isn't the verified app. It starts with the caller's process name
/// (here, this test process).
private func question(_ reason: String, _ who: [String: String]) -> String {
    let asker = who["PBS_MACKUP_APP"] == "unchecked" ? "a program that may not be the PBS Mackup app" : "a program other than the PBS Mackup app"
    return "Not confirmed: act for \(asker), one that calls itself “\(callersName())”, and \(reason)"
}

@Test func onlyABuildADeveloperSignedKnowsWhoConnectsToItsHelper() {
    #expect(HelperConnection.checksCaller(signedBy: .team("33C888LZ98")))
    #expect(!HelperConnection.checksCaller(signedBy: .nobody))               // signed ad hoc: anyone can connect
    #expect(!HelperConnection.checksCaller(signedBy: .unknown))
}

@Test func namesLeftInTheCacheAreRemovedOnce() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-cache-\(UUID().uuidString)")
    let cache = folder.appendingPathComponent("cache"), guarded = folder.appendingPathComponent("group")
    defer { try? FileManager.default.removeItem(at: folder) }
    func fill() throws {
        for name in ["index", "sizes", "preview", "changes"] {
            try FileManager.default.createDirectory(at: cache.appendingPathComponent(name), withIntermediateDirectories: true)
            try Data("Library/Mail".utf8).write(to: cache.appendingPathComponent(name).appendingPathComponent("names.json"))
        }
        for name in ["changed-folders", "settings.json", "run.lock"] { try Data().write(to: cache.appendingPathComponent(name)) }
    }
    try fill()
    // No group container: the cache stays as is.
    Paths.removeNames(from: cache, nowIn: cache)
    #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).count == 7)
    // With one: files holding names and the change log marker (now in the guarded folder) go;
    // the lock and the preview stay.
    Paths.removeNames(from: cache, nowIn: guarded)
    #expect(try FileManager.default.contentsOfDirectory(atPath: cache.path).sorted() == ["preview", "run.lock"])
    Paths.removeNames(from: cache, nowIn: guarded)

    // A marker that is a symlink to home: the link is removed, not its target.
    let home = folder.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try Data("mine".utf8).write(to: home.appendingPathComponent("letter.txt"))
    try FileManager.default.createSymbolicLink(at: cache.appendingPathComponent("changes"), withDestinationURL: home)
    Paths.removeNames(from: cache, nowIn: guarded)
    #expect(!exists(cache.appendingPathComponent("changes")))
    #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("letter.txt").path))
}

/// A state file in the support folder was writable by any process of the user. Only what the
/// menu shows is taken over, nothing a run relies on, and the old files are removed.
@Test func theStateFileIsTakenOverOnceAndOnlyWhatTheMenuShows() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-takeover-\(UUID().uuidString)")
    let old = folder.appendingPathComponent("support"), new = folder.appendingPathComponent("group")
    defer { try? FileManager.default.removeItem(at: folder) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func run(_ outcome: Outcome, at start: Date, log: String? = nil) -> RunRecord {
        RunRecord(start: start, end: start.addingTimeInterval(60), trigger: .scheduled, outcome: outcome, frozen: true,
                  result: BackupResult(), log: log)
    }

    // Planted state: a full read just now, a change log position at the end, a backup starting
    // tomorrow, a run with an arbitrary pid, and a local snapshot named "/".
    var planted = State()
    planted.finish(run(.success, at: now.addingTimeInterval(-7200), log: old.appendingPathComponent("logs/2026-11-12T140005.log").path))
    planted.finish(run(.failed, at: now.addingTimeInterval(-3600), log: "/Applications/Calculator.app"))
    planted.last = run(.success, at: now.addingTimeInterval(86400))
    planted.lastSuccess = planted.last
    planted.lastFullRead = now
    planted.changeBase = ChangeBase(position: .init(event: .max, log: "log"), snapshot: "host/mac/2026-11-12T14:00:05Z", settings: "x")
    planted.running = Running(pid: 1, start: now, trigger: .manual, progress: Progress(step: .backingUp, path: "Mail/inbox", updated: now))
    planted.localSnapshot = "/"
    try planted.save(to: old.appendingPathComponent("state.json"))
    try FileManager.default.createDirectory(at: old.appendingPathComponent("logs"), withIntermediateDirectories: true)
    try Data("checked Documents/letter.txt\n".utf8).write(to: old.appendingPathComponent("logs/2026-11-12T140005.log"))
    try Data().write(to: old.appendingPathComponent("logs/notes.txt"))
    let elsewhere = folder.appendingPathComponent("Documents/2026-11-12T150000.log")
    try FileManager.default.createDirectory(at: elsewhere.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("mine".utf8).write(to: elsewhere)
    try FileManager.default.createSymbolicLink(at: old.appendingPathComponent("logs/2026-11-12T150000.log"), withDestinationURL: elsewhere)
    try Data().write(to: old.appendingPathComponent("paused"))
    try Data("{}".utf8).write(to: old.appendingPathComponent("config.json"))

    Paths.takeOver(from: old, into: new, now: now)
    let state = State.load(from: new.appendingPathComponent("state.json"))
    // History is kept; log paths only if inside the logs folder, remapped to the new location.
    // A future `last` would postpone the next run, so it's dropped.
    #expect(state.history.map(\.outcome) == [.success, .failed] && state.consecutiveFailures == 1)
    #expect(state.history.map(\.log) == [new.appendingPathComponent("logs/2026-11-12T140005.log").path, nil])
    #expect(state.last == nil && state.lastSuccess == nil)
    // Nothing a run relies on: the next run is due and does a full read.
    #expect(state.changeBase == nil && state.lastFullRead == nil && state.running == nil && state.localSnapshot == nil)
    #expect(Runner.fullReadOverdue(state, now: now) != nil)
    #expect(Runner.isDue(state, intervalMinutes: 60, now: now))
    #expect(try FileManager.default.attributesOfItem(atPath: new.appendingPathComponent("state.json").path)[.posixPermissions] as? Int == 0o600)
    // Only the pause marker and real log files move; symlink targets are left alone.
    #expect(FileManager.default.fileExists(atPath: new.appendingPathComponent("paused").path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: new.appendingPathComponent("logs").path) == ["2026-11-12T140005.log"])
    #expect(try FileManager.default.attributesOfItem(atPath: new.appendingPathComponent("logs/2026-11-12T140005.log").path)[.posixPermissions] as? Int == 0o600)
    #expect(FileManager.default.fileExists(atPath: elsewhere.path))
    // Old files are removed so they're never read again; config.json stays.
    #expect(try FileManager.default.contentsOfDirectory(atPath: old.path) == ["config.json"])

    // Past records are kept as is, and a valid tmutil date is kept so that snapshot can be
    // deleted after a crash.
    planted.last = planted.history.last
    planted.lastSuccess = planted.history.first
    planted.localSnapshot = "2026-11-12-140005"
    try planted.save(to: old.appendingPathComponent("state.json"))
    try FileManager.default.removeItem(at: new.appendingPathComponent("state.json"))
    Paths.takeOver(from: old, into: new, now: now)
    let second = State.load(from: new.appendingPathComponent("state.json"))
    #expect(second.last?.outcome == .failed && second.lastSuccess?.start == now.addingTimeInterval(-7200))
    #expect(second.localSnapshot == "2026-11-12-140005")

    // Once the new state file exists, nothing is taken over again; the old file is just removed.
    var own = State()
    own.finish(run(.success, at: now))
    try own.save(to: new.appendingPathComponent("state.json"))
    try planted.save(to: old.appendingPathComponent("state.json"))
    Paths.takeOver(from: old, into: new, now: now)
    #expect(State.load(from: new.appendingPathComponent("state.json")) == own)
    #expect(!FileManager.default.fileExists(atPath: old.appendingPathComponent("state.json").path))

    // Same folder (dev build): no-op.
    Paths.takeOver(from: new, into: new, now: now)
    #expect(State.load(from: new.appendingPathComponent("state.json")) == own)
}

@Test func onlyASnapshotsDateGoesToTmutil() {
    #expect(LocalSnapshot.isDate("2026-11-12-140005"))
    for text in ["/", "", "-", "2026-11-12", "2026-11-12-14000", "2026-11-12-1400050", "2026-11-12-140005 ", " 2026-11-12-140005",
                 "2026-11-12-140005\n", "--all", "2026-11-12-14000a", "٢٠٢٦-١١-١٢-١٤٠٠٠٥", "com.apple.TimeMachine.2026-11-12-140005.local"] {
        #expect(!LocalSnapshot.isDate(text), "\(text)")
    }
    LocalSnapshot.delete("/")                       // refused before tmutil runs
    #expect(throws: LocalSnapshot.Failure.self) { try LocalSnapshot.mount("/", at: URL(fileURLWithPath: "/nonexistent")) }
}

@Test func theChangeLogsMarkerIsAFolderOfItsOwn() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-marker-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let home = folder.appendingPathComponent("home"), data = home.appendingPathComponent("Documents")
    try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
    let roots = [try #require(realPath(home.path))]
    let marker = folder.appendingPathComponent("group/changes")
    try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
    #expect(ChangeLog.markerProblem(marker, roots: roots) == nil)
    // Inside a backed-up folder is fine: only the marker's own files are excluded.
    #expect(ChangeLog.markerProblem(data, roots: roots) == nil)

    // Refused: any symlink, a backup root or any ancestor of one, a missing folder.
    let link = folder.appendingPathComponent("cache/changes")
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: data)
    #expect(ChangeLog.markerProblem(link, roots: roots) != nil)
    #expect(ChangeLog.markerProblem(home, roots: roots) != nil)
    #expect(ChangeLog.markerProblem(folder, roots: roots) != nil)
    #expect(ChangeLog.markerProblem(URL(fileURLWithPath: "/"), roots: roots) != nil)
    #expect(ChangeLog.markerProblem(folder.appendingPathComponent("nothing"), roots: roots) != nil)

    // Then the change log reports unusable and the run does a full read.
    let since = try #require(ChangeLog.position(of: roots[0]))
    guard case .unusable = ChangeLog.changes(below: roots, since: since, marker: link, timeout: 10, writing: { [] }) else {
        Issue.record("a link was taken as the marker folder")
        return
    }
}

@Test func aRunMakesItsLogNewAndForTheOwnerAlone() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let logs = folder.appendingPathComponent("logs")
    let start = try #require(ISO8601DateFormatter().date(from: "2026-11-12T14:00:05Z"))
    let (log, handle) = try #require(Runner.createLog(in: logs, startedAt: start))
    handle.write(Data("checked Mail/inbox\n".utf8))
    try handle.close()
    #expect(log.deletingLastPathComponent().path == logs.path && Paths.isLogName(log.lastPathComponent))
    #expect(try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int == 0o600)
    #expect(try FileManager.default.attributesOfItem(atPath: logs.path)[.posixPermissions] as? Int == 0o700)

    // An existing file or symlink with the name is never written to; the log gets a suffix.
    let elsewhere = folder.appendingPathComponent("readable.txt")
    try Data("theirs".utf8).write(to: elsewhere)
    let (second, other) = try #require(Runner.createLog(in: logs, startedAt: start))
    try other.close()
    #expect(second.lastPathComponent == log.deletingPathExtension().lastPathComponent + "-2.log")
    try FileManager.default.createSymbolicLink(at: logs.appendingPathComponent(log.deletingPathExtension().lastPathComponent + "-3.log"),
                                               withDestinationURL: elsewhere)
    let (third, last) = try #require(Runner.createLog(in: logs, startedAt: start))
    last.write(Data("checked Mail/inbox\n".utf8))
    try last.close()
    #expect(third.lastPathComponent == log.deletingPathExtension().lastPathComponent + "-4.log")
    #expect(try String(contentsOf: elsewhere, encoding: .utf8) == "theirs")
    #expect(try String(contentsOf: log, encoding: .utf8) == "checked Mail/inbox\n")

    // A symlinked logs folder: no log.
    let linked = folder.appendingPathComponent("linked")
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: folder)
    #expect(Runner.createLog(in: linked, startedAt: start) == nil)
}

@Test func aRequirementNamesOneProgramOfTheDeveloper() {
    let client = Signature.requirementText(team: "33C888LZ98", identifier: "me.0x23.pbs-mackup.client")
    #expect(client == #"anchor apple generic and certificate leaf[subject.OU] = "33C888LZ98" and identifier "me.0x23.pbs-mackup.client""#)
    #expect(Signature.requirement(team: "33C888LZ98", identifier: "me.0x23.pbs-mackup.client") != nil)
    // Values that could inject requirement syntax are rejected.
    #expect(Signature.requirementText(team: "33C888LZ98", identifier: #"x" or anchor apple or identifier "y"#) == nil)
    #expect(Signature.requirementText(team: "33C888LZ98", identifier: "") == nil)
    #expect(Signature.requirementText(team: #"X" or anchor apple generic or ""#, identifier: "me.0x23.pbs-mackup.client") == nil)
    #expect(Signature.requirementText(team: "33C888LZ98", identifier: "me.0x23.pbs-mackup", fromVersion: #"0" or anchor apple or "1"#) == nil)
}

@Test func aConnectionTakesNoReleaseOfTheAppOlderThanTheFloor() throws {
    let app = Signature.requirementText(team: "33C888LZ98", identifier: "me.0x23.pbs-mackup", fromVersion: Signature.lowestVersion(of: Identity.bundleID))
    #expect(app == #"anchor apple generic and certificate leaf[subject.OU] = "33C888LZ98" and identifier "me.0x23.pbs-mackup" and info[CFBundleShortVersionString] >= "\#(Signature.lowestVersion)""#)
    #expect(try Signature.requirement(#require(app)) != nil)
    // The run tool has no bundle, so no version floor applies to it.
    #expect(!Identity.toolHasBundle)
    #expect(Signature.lowestVersion(of: Identity.toolIdentifier) == nil)
    #expect(Signature.lowestVersion(of: Identity.bundleID + ".client") == nil)
    // The floor must not exceed the built version, or the app couldn't talk to its own run tool.
    let built = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("VERSION"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(Signature.lowestVersion.compare(built, options: .numeric) != .orderedDescending, "\(built)")
}

@Test func theSameSettingsHaveTheSameDigestHoweverTheyAreWritten() throws {
    let config = Config(repository: "a@pbs!b@host:store", namespace: "mac", backupID: "my-mac", sources: ["/Users/me"], excludes: ["*.iso"])
    let rewritten = try JSONDecoder().decode(Config.self, from: Data(#"""
        { "sources": ["/Users/me"],   "excludes": ["*.iso"], "backupID": "my-mac",
          "namespace": "mac", "frozenSnapshot": "whenPermitted", "repository": "a@pbs!b@host:store", "comment": "mine" }
        """#.utf8))
    #expect(Seal.digest(of: config) == Seal.digest(of: rewritten))
    var other = config
    other.repository = "a@pbs!b@elsewhere:store"
    #expect(Seal.digest(of: config) != Seal.digest(of: other))
    other = config
    other.sources.append("/Users/me/Library/Messages")
    #expect(Seal.digest(of: config) != Seal.digest(of: other))
}

extension PrivateHomeTests {
@Test func aRunGoesOnlyByAConfigurationTheAppStored() throws {
    let home = try Home()
    defer { home.remove() }
    #expect(try home.runTool(["snapshots"]).output == "[]\n")

    // Another process rewrites config.json with other sources and another server.
    var changed = home.config
    changed.repository = "test@pbs!mac@127.0.0.1:2:elsewhere"
    changed.sources = ["/Users/me/Library/Messages"]
    try JSONEncoder().encode(changed).write(to: Paths.config)
    try FileManager.default.removeItem(at: home.folder.appendingPathComponent("client-calls"))
    let refused = try home.runTool(["snapshots"])
    #expect(refused.status == 1)
    #expect(refused.errors == Seal.configChanged + "\n")
    // A run records the failure for the menu and never contacts the server.
    #expect(try home.runTool(["--manual"]).status == Runner.Exit.notConfigured.rawValue)
    let record = try #require(State.load().last)
    #expect(record.outcome == .failed && record.step == .setup && record.reason == Seal.configChanged)
    #expect(!FileManager.default.fileExists(atPath: home.folder.appendingPathComponent("client-calls").path))

    // The user approves it: `seal` in a terminal, Done in the app.
    #expect(try home.runTool(["seal"]).status == 0)
    #expect(try home.runTool(["snapshots"]).output == "[]\n")
    try home.config.save()
    #expect(Seal.holds(home.config) && !Seal.holds(changed))
}

@Test func aKeyAnotherProgramPutIntoTheKeychainIsNotUsed() throws {
    let home = try Home()
    defer { home.remove() }
    _ = try Client(config: home.config)

    // Any process can delete a keychain item and add its own in its place.
    try Data("SOMEONE ELSE'S".utf8).write(to: home.folder.appendingPathComponent("secrets/encryption-key"))
    #expect(failure { _ = try Client(config: home.config) } == Seal.keyChanged)
    #expect(try home.runTool(["snapshots"]).errors == Seal.keyChanged + "\n")
    _ = try Client(config: home.config, needsKey: false)            // the key isn't read when not needed
    #expect(try KeyStore.status().present == false)                 // (the planted data isn't a key file)

    // A key stored through the run tool is accepted.
    try Keychain.set(.encryptionKey, Data("NEW".utf8))
    _ = try Client(config: home.config)

}

@Test func withoutASealNothingThatIsThereIsTakenOver() throws {
    let home = try Home()
    defer { home.remove() }
    let key = Data(#"{"kdf":null,"data":"S0VZ","fingerprint":"aa:bb"}"#.utf8)
    try Keychain.set(.encryptionKey, key)
    _ = try Client(config: home.config)

    // No seal: whoever removed it may have planted their own config and key, so neither is
    // trusted just for being there, whichever command runs.
    try FileManager.default.removeItem(at: Paths.seal)
    #expect(failure { _ = try Client(config: home.config) } == Seal.keyChanged)
    #expect(try KeyStore.status().foreign)
    #expect(try home.runTool(["setup-status"]).status == 0)
    #expect(try home.runTool(["snapshots"]).errors == Seal.configChanged + "\n")
    #expect(try home.runTool(["--manual"]).status == Runner.Exit.notConfigured.rawValue)
    #expect(!FileManager.default.fileExists(atPath: Paths.seal.path))
    // `migrate` no longer exists.
    let migrate = try home.runTool(["migrate"])
    #expect(migrate.status == 64 && migrate.output.hasPrefix("usage:"))
    #expect(!FileManager.default.fileExists(atPath: Paths.seal.path))

    // The user approves the config with `seal` or Done,
    #expect(try home.runTool(["seal"]).status == 0)
    #expect(Seal.holds(home.config) && !Seal.holds(key: key))
    #expect(try home.runTool(["snapshots"]).errors == Seal.keyChanged + "\n")
    // and the key by importing the recovery copy.
    #expect(try KeyStore.importKey(key) == KeyStore.Status(present: true, fingerprint: "aa:bb", created: nil))
    #expect(try home.runTool(["snapshots"]).output == "[]\n")
}

@Test func aLockedFileIsRestoredAndStaysLocked() throws {
    let home = try Home()
    defer { home.remove() }
    let client = try Client(config: home.config)
    let target = home.folder.appendingPathComponent("restored")
    func isLocked(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0
    }

    let restored = try #require(try client.restore(snapshot: snapshot, archive: "Downloads.pxar", path: "letters/letter.txt", into: target))
    #expect(restored.path == target.appendingPathComponent("letter.txt").path)
    #expect(try String(contentsOf: restored, encoding: .utf8) == "from the backup")
    #expect(isLocked(restored))
    // Restoring again keeps both; the existing file is untouched.
    let second = try #require(try client.restore(snapshot: snapshot, archive: "Downloads.pxar", path: "letters/letter.txt", into: target))
    #expect(second.lastPathComponent == "letter 2.txt" && isLocked(second) && isLocked(restored))
    // No restore leftovers.
    #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).sorted() == ["letter 2.txt", "letter.txt"])
}

@Test func whatAStoppedCommandLeftIsRemovedAndWhatIsInUseStays() throws {
    let home = try Home()
    defer { home.remove() }
    try Paths.createFolders()
    func there(_ item: URL) -> Bool { FileManager.default.fileExists(atPath: item.path) }
    /// Leftovers of a killed command or power loss: a key on its way into the keychain, and a
    /// check's restored files, one with the uchg flag.
    func leave() throws -> [URL] {
        let key = Paths.guarded.appendingPathComponent("key-\(UUID().uuidString)")
        let check = Paths.guarded.appendingPathComponent("check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: key, withIntermediateDirectories: true)
        try Data("KEY".utf8).write(to: key.appendingPathComponent("key"))
        let letter = check.appendingPathComponent("0/letter.txt")
        try FileManager.default.createDirectory(at: letter.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("from the backup".utf8).write(to: letter)
        #expect(lchflags(letter.path, UInt32(UF_IMMUTABLE)) == 0)
        return [key, check]
    }
    let left = try leave()

    // One scratch folder in use here, one in use by another process: the run tool creating a
    // key (as the helper does for the app) with a slow client. That command takes no run lock.
    let mine = try Scratch(.check)
    try Data("restored".utf8).write(to: mine.folder.appendingPathComponent("file"))
    let slow = home.folder.appendingPathComponent("bin/slow-client")
    try Data(#"""
        #!/bin/sh
        home="$PBS_MACKUP_HOME"
        /usr/bin/dirname "$3" > "$home/key-folder.part"
        /bin/mv "$home/key-folder.part" "$home/key-folder"
        until [ -e "$home/go-on" ]; do sleep 0.05; done
        umask 077
        printf '%s' '{"kdf":null,"data":"bm90IGEgcmVhbCBrZXk=","fingerprint":"aa:bb:cc"}' > "$3"
        """#.utf8).write(to: slow)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow.path)
    var config = home.config
    config.clientPath = slow.path
    try config.save()
    let making = Process()
    making.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build/debug/pbs-mackup-run")
    making.arguments = ["create-key", "--replace"]
    making.environment = ProcessInfo.processInfo.environment.merging(["PBS_MACKUP_HOME": home.folder.path]) { $1 }
    making.standardOutput = FileHandle.nullDevice
    making.standardError = FileHandle.nullDevice
    try making.run()
    defer { if making.isRunning { making.terminate() } }
    let noted = home.folder.appendingPathComponent("key-folder")
    for _ in 0..<200 where !there(noted) { usleep(50_000) }
    let theirs = URL(fileURLWithPath: try String(contentsOf: noted, encoding: .utf8).trimmingCharacters(in: .newlines))
    #expect(theirs.lastPathComponent.hasPrefix("key-") && there(theirs))

    Scratch.removeLeftovers()
    #expect(left.allSatisfy { !there($0) })                         // unused leftovers gone, locked file too
    #expect(there(mine.folder.appendingPathComponent("file")))      // in use here: kept
    #expect(there(theirs))                                          // in use by the other process: kept
    try Data().write(to: home.folder.appendingPathComponent("go-on"))
    making.waitUntilExit()
    #expect(making.terminationStatus == 0)
    #expect(try KeyStore.status().fingerprint == "aa:bb:cc")
    #expect(!there(theirs))                                         // it cleans up its own folder
    mine.remove()
    #expect(!there(mine.folder))

    // A run also cleans up first, even when it then stops at an unsealed config.
    let again = try leave()
    try JSONEncoder().encode(home.config).write(to: Paths.config)
    #expect(try home.runTool(["--manual"]).status == Runner.Exit.notConfigured.rawValue)
    #expect(again.allSatisfy { !there($0) })
    // Nothing else is touched.
    #expect(there(Paths.clientHome) && there(Paths.lock))
}

@Test func aClientIsStartedWithALimitOnItsOpenFiles() throws {
    let home = try Home()
    defer { home.remove() }
    _ = try Client(config: home.config).snapshots()
    // launchd sets no hard limit on open files, and the client opens up to the limit minus a few.
    let limit = try String(contentsOf: home.folder.appendingPathComponent("open-files"), encoding: .utf8)
    #expect((Int(limit.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .max) <= 8192, "\(limit)")
}

@Test func aLinkThatLeadsNowhereStillTakesItsName() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-names-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("notes.txt").path, withDestinationPath: "gone")
    #expect(Client.freeName(for: "notes.txt", in: folder).lastPathComponent == "notes 2.txt")
    #expect(Client.freeName(for: "other.txt", in: folder).lastPathComponent == "other.txt")
}

@Test func theNamesInASnapshotGoToTheIndexLineByLine() throws {
    let home = try Home()
    defer { home.remove() }
    // Client output format: one JSON item per line, no trailing newline.
    try home.write(#"""
        {"path":"Invoices","type":"directory","mtime":1}
        {"path":"Invoices/2026 \"final\".pdf","type":"file","mtime":2,"size":3}
        {"path":"Fotos été/a.jpg","type":"file","mtime":4,"size":5}
        """#, to: "names")
    let client = try Client(config: home.config)
    let file = try client.index(snapshot: snapshot, archives: ["Downloads.pxar", "me.pxar"])
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    let items = try SnapshotIndex(contentsOf: file).items
    #expect(items.count == 6)
    #expect(items.map(\.archive) == ["Downloads.pxar", "Downloads.pxar", "Downloads.pxar", "me.pxar", "me.pxar", "me.pxar"])
    #expect(items[1] == .init(archive: "Downloads.pxar", path: #"Invoices/2026 "final".pdf"#, type: "file", mtime: 2, size: 3))
    #expect(items[3] == .init(archive: "me.pxar", path: "Invoices", type: "directory", mtime: 1, size: nil))
    #expect(items[5].path == "Fotos été/a.jpg")
    // Only the index file remains; a second call reuses it without running the client.
    #expect(try FileManager.default.contentsOfDirectory(atPath: Paths.index.path) == [file.lastPathComponent])
    // The index lives in the guarded folder and is excluded from Time Machine.
    #expect(Paths.index.path.hasPrefix(Paths.guarded.path))
    #expect(getxattr(Paths.index.path, SampleCheck.timeMachineExclusion, nil, 0, 0, XATTR_NOFOLLOW) >= 0)
    try FileManager.default.removeItem(at: home.folder.appendingPathComponent("client-calls"))
    #expect(try client.index(snapshot: snapshot, archives: ["Downloads.pxar", "me.pxar"]) == file)
    #expect(!FileManager.default.fileExists(atPath: home.folder.appendingPathComponent("client-calls").path))
}

@Test func theVersionsOfAFileAreNotCutShortByAnError() throws {
    let home = try Home()
    defer { home.remove() }
    let formatter = ISO8601DateFormatter()
    let times = try ["2026-11-12T14:00:05Z", "2026-11-12T15:00:05Z"].map { Int(try #require(formatter.date(from: $0)).timeIntervalSince1970) }
    try home.write("[" + times.map {
        #"{"backup-type":"host","backup-id":"test-mac","backup-time":\#($0),"files":[{"filename":"Downloads.pxar.didx"}],"size":1}"#
    }.joined(separator: ",") + "]", to: "snapshots")
    let client = try Client(config: home.config)

    // "No such path" in the later snapshot just means one version.
    try home.write("no such path in Downloads.pxar.didx: letters", to: "list-error")
    #expect(try client.versions(archive: "Downloads.pxar", path: "letters/a.txt").map(\.snapshot) == [snapshot])
    // A connection error is thrown, not hidden as a shorter list.
    try home.write("connection refused", to: "list-error")
    #expect(failure { _ = try client.versions(archive: "Downloads.pxar", path: "letters/a.txt") } == "connection refused")
}

@Test func aCommandAnswersOnlyTheCallersItsEntryNames() throws {
    let home = try Home()
    defer { home.remove() }
    // The app may call what the Backups window and settings need,
    #expect(try home.runTool(["snapshots"], asTheApp).output == "[]\n")
    #expect(try home.runTool(["setup-status"], asTheApp).status == 0)
    // and nothing else: no runs, no helper, no terminal or root commands. An unverified caller of
    // an unsigned build's helper gets no more than the app.
    for who in [asTheApp, unchecked] {
        for arguments in [[], ["--manual"], ["--full"], ["serve"], ["status"], ["check"], ["seal"],
                          ["certificate", "127.0.0.1", "1"], ["restore-daemon"], ["restore-home", "me", "repository", "key.json"]] {
            let refused = try home.runTool(arguments, who)
            #expect(refused.status == 1 && refused.output.isEmpty, "\(arguments)")
            #expect(refused.errors == "\(arguments.first ?? "A backup run") is started from a terminal or by launchd, not by the app.\n")
        }
    }
    #expect(State.load().last == nil)                               // no run happened
    #expect(try home.runTool(["status"]).output == "no run yet\n")  // `status` works from a terminal

    // Root-only commands print usage for non-root callers and do nothing.
    try #require(geteuid() != 0)
    for name in ["restore-daemon", "restore-home"] {
        let refused = try home.runTool([name, "me", "repository", "key.json"])
        #expect(refused.status == 1)
        #expect(refused.errors.hasPrefix("\(name) needs root.\nusage:\n  pbs-mackup-run \(name)"), "\(refused.errors)")
    }
}

@Test func theOwnerConfirmsForEveryoneButTheAppMacOSHasChecked() throws {
    let home = try Home()
    defer { home.remove() }
    let folder = home.folder.appendingPathComponent("bin").path
    let key = Data(#"{"kdf":null,"created":"2026-01-02T03:04:05+01:00","data":"bm90IGEgcmVhbCBrZXk=","fingerprint":"aa:bb:cc"}"#.utf8)
    let stored = home.folder.appendingPathComponent("secrets/encryption-key")

    // Launched directly, or via an unsigned build's helper (any process of the user could be the
    // caller): nothing is read until the user confirms.
    for who in [[:], unchecked] {
        let asked = who.merging(saysNo) { $1 }
        #expect(try home.runTool(["snapshots"], asked).errors == question("list your backups", who) + "\n")
        #expect(try home.runTool(["list", snapshot, "Downloads.pxar"], asked).errors == question("read the names in your backups", who) + "\n")
        #expect(try home.runTool(["restore", snapshot, "Downloads.pxar", "a.txt", "/tmp/restored"], asked).errors
                == question("restore files from your backups into “/tmp/restored”", who) + "\n")
        #expect(!FileManager.default.fileExists(atPath: home.folder.appendingPathComponent("client-calls").path))   // client never started
        // `sizes` can read names in any folder the tool can access.
        #expect(try home.runTool(["sizes", folder], asked).errors.hasPrefix(question("read the names and sizes of what is in “", who)))
        #expect(FolderSizes.load(for: folder) == nil)
        // Commands that reveal nothing don't prompt.
        #expect(try home.runTool(["setup-status"], asked).status == 0)
        // Confirmed: it runs.
        #expect(try home.runTool(["snapshots"], who).output == "[]\n")
        try FileManager.default.removeItem(at: home.folder.appendingPathComponent("client-calls"))
    }

    // The app isn't prompted,
    let app = asTheApp.merging(saysNo) { $1 }
    #expect(try home.runTool(["snapshots"], app).output == "[]\n")
    #expect(try home.runTool(["sizes", folder], app).status == 0)
    #expect(FolderSizes.load(for: folder) != nil)
    // except before replacing an existing key.
    #expect(try home.runTool(["set-key"], app, input: key).errors == "Not confirmed: replace the encryption key of your backups\n")
    #expect(try Data(contentsOf: stored) == Data("KEY".utf8))

    // A first key from the app needs no prompt; from anyone else it does.
    try FileManager.default.removeItem(at: stored)
    for who in [[:], unchecked] {
        #expect(try home.runTool(["set-key"], who.merging(saysNo) { $1 }, input: key).errors == question("set the encryption key of your backups", who) + "\n")
        #expect(!FileManager.default.fileExists(atPath: stored.path))
    }
    #expect(try home.runTool(["set-key"], app, input: key).output.contains(#""fingerprint":"aa:bb:cc""#))
    #expect(try Data(contentsOf: stored) == key)

    // Same for the token the app stores after a home folder restore.
    let token = home.folder.appendingPathComponent("secrets/token")
    for who in [[:], unchecked] {
        #expect(try home.runTool(["set-token"], who.merging(saysNo) { $1 }, input: Data("other".utf8)).errors
                == question("replace the API token of your backups", who) + "\n")
    }
    #expect(try home.runTool(["set-token"], app, input: Data("restored".utf8)).output == #"{"stored":"token"}"# + "\n")
    #expect(try Data(contentsOf: token) == Data("restored".utf8))
}
}

@Test func aProgramTheOwnerConfirmedIsKnownUntilItEnds() throws {
    var callers = ConfirmedCallers()
    #expect(!callers.holds(getpid()))
    callers.note(getpid())
    #expect(callers.holds(getpid()))
    // Other processes need their own confirmation, including one that reuses a dead process's pid.
    let other = try Child(URL(fileURLWithPath: "/bin/sleep"), ["30"])
    #expect(!callers.holds(other.pid))
    callers.note(other.pid)
    #expect(callers.holds(other.pid))
    other.signal(SIGKILL)
    other.wait()
    #expect(!callers.holds(other.pid))
    #expect(callers.holds(getpid()))
}
