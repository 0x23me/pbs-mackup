import Foundation
import Testing
@testable import PBSMackupKit

// Scheduling, full reads, the sample check, liveness of a recorded run, and the pause.

private func record(_ outcome: Outcome, at start: Date, took seconds: Double = 60, trigger: Trigger = .scheduled,
                    reason: String? = nil) -> RunRecord {
    RunRecord(start: start, end: start.addingTimeInterval(seconds), trigger: trigger, outcome: outcome, reason: reason,
              step: nil, snapshot: nil, frozen: true, result: BackupResult(), log: nil)
}

private func minutes(_ count: Double) -> TimeInterval { count * 60 }

// MARK: - When the next run is due

@Test func theIntervalCountsFromTheLastBackupNotFromTheLastTry() {
    let day = 24 * 60, start = Date(timeIntervalSince1970: 1_800_000_000)
    var state = State()
    #expect(state.nextRun(intervalMinutes: day) == .distantPast)           // no history: due now
    state.finish(record(.success, at: start))
    #expect(state.nextRun(intervalMinutes: day) == start.addingTimeInterval(minutes(Double(day))))

    // A day later the server is unreachable. Counting from that skip would wait another day.
    let turn = start.addingTimeInterval(minutes(Double(day)))
    state.finish(record(.skipped, at: turn, took: 5, reason: "The server pbs is not reachable."))
    #expect(state.nextRun(intervalMinutes: day) == turn)
    #expect(Runner.isDue(state, intervalMinutes: day, now: turn.addingTimeInterval(minutes(5))))     // next tick retries

    // A skipped manual run doesn't move the next scheduled run earlier.
    state.finish(record(.success, at: turn.addingTimeInterval(minutes(10))))
    state.finish(record(.skipped, at: turn.addingTimeInterval(minutes(20)), took: 5, trigger: .manual))
    #expect(!Runner.isDue(state, intervalMinutes: day, now: turn.addingTimeInterval(minutes(25))))
}

@Test func aFailedRunIsTriedAgainSoonAndThenLessAndLessOften() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    func waits(intervalMinutes: Int, failures: Int) -> [Double] {
        var state = State(), waits: [Double] = []
        state.finish(record(.success, at: start.addingTimeInterval(-minutes(Double(intervalMinutes)))))
        for _ in 0..<failures {
            let failed = record(.failed, at: start, took: 120)
            state.finish(failed)
            waits.append(state.nextRun(intervalMinutes: intervalMinutes).timeIntervalSince(failed.end) / 60)
        }
        return waits
    }
    // Backoff: 15 min after the failure, doubling each time, capped at the interval.
    #expect(waits(intervalMinutes: 24 * 60, failures: 9) == [15, 30, 60, 120, 240, 480, 960, 1440, 1440])
    #expect(waits(intervalMinutes: 60, failures: 4) == [15, 30, 60, 60])
    #expect(waits(intervalMinutes: 5, failures: 2) == [5, 5])

    // A failure never moves the next run earlier, e.g. a manual run failing 10 min after a backup.
    var state = State()
    state.finish(record(.success, at: start))
    state.finish(record(.failed, at: start.addingTimeInterval(minutes(10)), trigger: .manual))
    #expect(state.nextRun(intervalMinutes: 60) == start.addingTimeInterval(minutes(60)))
    // A skip after a failure is retried on the next tick, like any skip.
    state.finish(record(.skipped, at: start.addingTimeInterval(minutes(60))))
    #expect(Runner.isDue(state, intervalMinutes: 60, now: start.addingTimeInterval(minutes(65))))
}

@Test func aCancelledRunIsFollowedByAWholeInterval() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var state = State()
    state.finish(record(.success, at: start))
    let cancelled = start.addingTimeInterval(minutes(60))
    state.finish(record(.cancelled, at: cancelled))
    #expect(!Runner.isDue(state, intervalMinutes: 60, now: cancelled.addingTimeInterval(minutes(5))))
    #expect(state.nextRun(intervalMinutes: 60) == cancelled.addingTimeInterval(minutes(60)))
}

/// Simulates launchd's 5-minute ticks over `span` minutes where every due run fails.
/// Returns the minutes of each run and of the first notice.
private func failing(intervalMinutes: Int, forMinutes span: Int) -> (runs: [Int], notice: Int?) {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var state = State(), notices = Notices(), runs: [Int] = [], notice: Int?
    state.finish(record(.success, at: start.addingTimeInterval(-minutes(Double(intervalMinutes)))))
    for tick in stride(from: 0, through: span, by: 5) {
        let now = start.addingTimeInterval(minutes(Double(tick)))
        if Runner.isDue(state, intervalMinutes: intervalMinutes, now: now) {
            state.finish(record(.failed, at: now, reason: "The datastore is full."))
            runs.append(tick)
        }
        if notices.check(state, now: now.addingTimeInterval(61)) != nil, notice == nil { notice = tick }
    }
    return (runs, notice)
}

@Test func threeFailuresInARowAreMostOfAnHourOfFailing() {
    // With a daily interval, the retry must not wait a whole day (nor the notice two days).
    let daily = failing(intervalMinutes: 24 * 60, forMinutes: 24 * 60)
    #expect(daily.runs == [0, 20, 55, 120, 245, 490, 975])       // 7 tries a day, not 1 and not 96
    #expect(daily.notice == 55)
    let hourly = failing(intervalMinutes: 60, forMinutes: 240)
    #expect(hourly.runs == [0, 20, 55, 120, 185])
    #expect(hourly.notice == 55)
}

// MARK: - When a run reads everything

@Test func aRunReadsEverythingOnceTheLastFullReadIsMoreThanAWeekOld() {
    let start = Date(timeIntervalSince1970: 1_800_000_000), day: TimeInterval = 24 * 3600
    var state = State()
    #expect(Runner.fullReadOverdue(state, now: start) != nil)                                  // never done
    state.lastFullRead = start
    #expect(Runner.fullReadOverdue(state, now: start.addingTimeInterval(6 * day)) == nil)
    #expect(Runner.fullReadOverdue(state, now: start.addingTimeInterval(7 * day)) == nil)      // exactly a week: not yet
    #expect(Runner.fullReadOverdue(state, now: start.addingTimeInterval(7 * day + 1)) != nil)
}

@Test func aStateFileFromBeforeFullReadsWereNotedHasNoneOnRecord() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-state-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    var old = State()
    old.finish(record(.success, at: Date(timeIntervalSince1970: 1_800_000_000)))
    try old.save(to: file)
    #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("lastFullRead"))
    let state = State.load(from: file)
    #expect(state.last == old.last)                 // decoded, not replaced by an empty state
    #expect(state.lastFullRead == nil)
    #expect(Runner.fullReadOverdue(state, now: Date()) != nil)
}

// MARK: - Whether a recorded run is still going

@Test func aRecordedRunIsOnlyLiveWhileItsOwnProcessIs() throws {
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
    sleeper.arguments = ["30"]
    try sleeper.run()
    defer { sleeper.terminate() }
    let pid = sleeper.processIdentifier
    #expect(Running.isProcess(pid, program: "sleep", startedBy: Date()))
    #expect(!Running.isProcess(pid, program: "pbs-mackup-run", startedBy: Date()))                    // alive, but another program
    #expect(!Running.isProcess(pid, program: "sleep", startedBy: Date().addingTimeInterval(-3600)))   // started after the run: reused pid
    sleeper.terminate()
    sleeper.waitUntilExit()
    #expect(!Running.isProcess(pid, program: "sleep", startedBy: Date()))

    // An update replaces the app under a run and deletes the old bundle: the run tool keeps
    // running without a file, and must still count as live, or the updated app would stop it.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("gone-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let copy = folder.appendingPathComponent("pbs-mackup-run")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: copy)
    let orphan = Process()
    orphan.executableURL = copy
    orphan.arguments = ["30"]
    try orphan.run()
    defer { orphan.terminate() }
    #expect(Running.isProcess(orphan.processIdentifier, program: "pbs-mackup-run", startedBy: Date()))
    try FileManager.default.removeItem(at: copy)
    #expect(Running.isProcess(orphan.processIdentifier, program: "pbs-mackup-run", startedBy: Date()))
    #expect(!Running.isProcess(orphan.processIdentifier, program: "proxmox-backup-client", startedBy: Date()))
    #expect(!Running.isProcess(orphan.processIdentifier, program: "pbs-mackup-run", startedBy: Date().addingTimeInterval(-3600)))
    orphan.terminate()
    orphan.waitUntilExit()
    #expect(!Running.isProcess(orphan.processIdentifier, program: "pbs-mackup-run", startedBy: Date()))

    // `kill(pid, 0)` alone isn't enough: it succeeds for this test process too.
    let mine = Running(pid: getpid(), start: Date(), trigger: .manual, progress: Progress(step: .preparing, updated: Date()))
    #expect(kill(mine.pid, 0) == 0)
    #expect(!mine.isLive)
}

// MARK: - The sample check

@Test func theSampleLeavesOutWhatTheOwnersRulesLeaveOut() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-rules-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let files = ["keep.txt", "big.iso", "code/app/main.swift", "code/app/node_modules/lib/index.js", "Movies/Raw/clip.mov",
                 "Movies/cut.mov", ".pxarexclude-cli", "-rf"]
    for file in files {
        let url = root.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }
    func seen(_ rules: [String]) -> Set<String> {
        var seen = Set<String>()
        for _ in 0..<10 { seen.formUnion(SampleCheck.pick(in: root, count: 10, maxBytes: 1000, excludes: rules)) }
        return seen
    }
    // Without rules, every file can be picked except the client's own `.pxarexclude-cli` at the
    // root. `-rf` is fine: it's requested with a leading slash, so it's a path, not an option.
    #expect(seen([]) == Set(files).subtracting([".pxarexclude-cli"]))
    // A bare name matches anywhere, a glob, and an anchored path that also covers its subtree.
    #expect(seen(["*.iso", "node_modules", "/Movies/Raw"]) == ["keep.txt", "code/app/main.swift", "Movies/cut.mov", "-rf"])
    #expect(SampleCheck.pick(in: root.appendingPathComponent("not there"), count: 10, maxBytes: 1000).isEmpty)
}

@Test func theSampleTakesNamesAndRulesAsTheyAreWritten() throws {
    // Precomposed (NFC) and decomposed (NFD) ü. The filesystem keeps names as created, and the
    // client compares names and rules byte for byte.
    let whole = "\u{FC}", apart = "u\u{308}"
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-names-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    // Created with mkdir/open, which keep the bytes; Foundation would decompose them.
    let folders = ["Z\(whole)rich one", "Z\(apart)rich two", "\(apart)bung", "B\(whole)cher"]
    #expect(mkdir(root.path, 0o700) == 0)
    for folder in folders {
        #expect(mkdir(root.path + "/" + folder, 0o700) == 0)
        let file = open(root.path + "/" + folder + "/file.txt", O_CREAT | O_WRONLY, 0o600)
        #expect(file >= 0)
        close(file)
    }
    func seen(_ rules: [String]) -> Set<[UInt8]> {
        var seen = Set<[UInt8]>()
        for _ in 0..<10 { seen.formUnion(SampleCheck.pick(in: root, count: 10, maxBytes: 1000, excludes: rules).map { Array($0.utf8) }) }
        return seen
    }
    func files(_ folders: [String]) -> Set<[UInt8]> { Set(folders.map { Array("\($0)/file.txt".utf8) }) }
    // Either form is picked, under its on-disk name.
    #expect(seen([]) == files(folders))
    // A rule only excludes the name with the same normalization.
    #expect(seen(["\(whole)bung", "B\(whole)cher"]) == files(["Z\(whole)rich one", "Z\(apart)rich two", "\(apart)bung"]))
}

@Test func theSampleCheckOnlyGoesByRulesItJudgesAsTheClientDoes() {
    for rule in ["node_modules", "*.iso", "/Movies/Raw", "/code/*/target", "app/build", "build/", "file-??.txt", "!keep/**",
                 LeaveOut.rule(forPath: "code/what? [old]*")] {
        #expect(SampleCheck.canJudge(rule), "\(rule)")
    }
    for rule in ["**/cache", "/code/**", "[!ab].txt", "./build", "a//b", "code/../build"] {
        #expect(!SampleCheck.canJudge(rule), "\(rule)")
    }
    // Why: the client lets `/**/` match a single slash, treats `!` in a bracket class as a
    // literal, and reads `./build` as `build`.
    #expect(!LeaveOut.matches("/a/**/b", relative: "a/b"))
    #expect(!LeaveOut.matches("[!ab].txt", relative: "a.txt"))
    #expect(!LeaveOut.matches("./build", relative: "build"))
    // `?` matches one byte, as in the client.
    #expect(LeaveOut.matches("file-??.txt", relative: "file-é.txt"))
}

@Test func aFileMissingFromTheBackupIsOnlyForgivenWhereItMayRightlyBeMissing() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-absent-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    let root = base.appendingPathComponent("root")
    for file in ["root/a/b/file.txt", "root/other.txt", "elsewhere/moved/old.txt"] {
        let url = base.appendingPathComponent(file)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }
    usleep(50_000)
    let start = Date()          // run starts
    usleep(50_000)
    // While it reads live folders, a folder holding an old file is moved in.
    try FileManager.default.moveItem(at: base.appendingPathComponent("elsewhere/moved"), to: root.appendingPathComponent("a/moved"))
    #expect(SampleCheck.mayBeAbsent("a/moved/old.txt", in: root, liveSince: start))
    #expect(!SampleCheck.mayBeAbsent("a/b/file.txt", in: root, liveSince: start))     // there all along
    #expect(!SampleCheck.mayBeAbsent("other.txt", in: root, liveSince: start))
    #expect(SampleCheck.mayBeAbsent("a/gone.txt", in: root, liveSince: start))        // deleted after being picked
    // A frozen snapshot can't contain later changes.
    #expect(!SampleCheck.mayBeAbsent("a/moved/old.txt", in: root, liveSince: nil))

    // A `.pxarexclude` the client obeys but the picker doesn't read.
    try Data("*.txt\n".utf8).write(to: root.appendingPathComponent("a/.pxarexclude"))
    #expect(SampleCheck.mayBeAbsent("a/b/file.txt", in: root, liveSince: nil))
    #expect(!SampleCheck.mayBeAbsent("other.txt", in: root, liveSince: nil))
}

// MARK: - The pause, and runs that end before a snapshot is taken

/// Config with an unreachable server (port 0 fails immediately), so a run is skipped before
/// taking a snapshot or launching the client.
private func unreachable(home: URL) -> Config {
    Config(repository: "test@pbs!mac@127.0.0.1:0:store", namespace: "test", backupID: "test-mac",
           sources: [home.appendingPathComponent("Source").path], frozenSnapshot: .required)
}

extension PrivateHomeTests {
    @Test func thePauseIsAFileOfItsOwnAndStopsScheduledRuns() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-pause-\(UUID().uuidString)")
        setenv("PBS_MACKUP_HOME", home.path, 1)
        defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
        let config = unreachable(home: home)

        #expect(!Pause.isOn)
        try Pause.set(true)                             // works before the support folder exists
        try Seal.set(config: config)                    // runs require a sealed config
        #expect(Pause.isOn)
        #expect(Paths.paused.deletingLastPathComponent().path == Paths.guardedSupport.path)      // next to state, seal and logs
        #expect(Paths.state.deletingLastPathComponent().path == Paths.guardedSupport.path && Paths.seal.deletingLastPathComponent().path == Paths.guardedSupport.path)
        // The run tool rewrites the state file freely, so the pause must not live there.
        var state = State()
        state.finish(record(.success, at: Date().addingTimeInterval(-7200)))
        try state.save()
        #expect(try FileManager.default.attributesOfItem(atPath: Paths.state.path)[.posixPermissions] as? Int == 0o600)
        state = State.load()
        #expect(Pause.isOn)

        // Due, but paused: a scheduled run does nothing.
        #expect(Runner(config: config, trigger: .scheduled).run() == .done)
        #expect(State.load() == state)
        // A manual run still runs (here up to the skip).
        #expect(Runner(config: config, trigger: .manual).run() == .done)
        #expect(State.load().last?.outcome == .skipped)
        #expect(State.load().last?.trigger == .manual)
        #expect(Pause.isOn)                             // and keeps the pause

        try Pause.set(false)
        try Pause.set(false)                            // idempotent
        #expect(!Pause.isOn)
    }

    @Test func aRowOfSkipsIsOneRecordAndEveryTickTriesAgain() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-skips-\(UUID().uuidString)")
        setenv("PBS_MACKUP_HOME", home.path, 1)
        defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
        var config = unreachable(home: home)
        config.intervalMinutes = 24 * 60
        try Seal.set(config: config)
        func fileNumber() throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: Paths.state.path)[.systemFileNumber] as? Int
        }

        #expect(Runner(config: config, trigger: .scheduled).run() == .done)
        var state = State.load()
        #expect(state.last?.outcome == .skipped)
        #expect(state.last?.reason == "The server 127.0.0.1 is not reachable.")
        #expect(state.history.count == 1)
        #expect(state.consecutiveFailures == 0)
        // The next tick retries, not a day later,
        #expect(Runner.isDue(state, intervalMinutes: config.interval, now: Date()))
        // and a skip with the same reason doesn't touch the record or rewrite the file.
        let written = try fileNumber()
        for _ in 0..<3 { #expect(Runner(config: config, trigger: .scheduled).run() == .done) }
        #expect(State.load() == state)
        #expect(try fileNumber() == written)

        // A manual run always adds a record.
        #expect(Runner(config: config, trigger: .manual).run() == .done)
        state = State.load()
        #expect(state.history.map(\.trigger) == [.scheduled, .manual])
        #expect(try fileNumber() != written)
    }

    /// Paths must reach the client byte for byte, app -> run tool -> client. Foundation's `Process`
    /// decomposed NFC names (as git, unzip or browsers write them), and the client, which compares
    /// bytes, then reported no such path.
    @Test func aNameReachesTheClientAsItWasGiven() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-arguments-\(UUID().uuidString)")
        setenv("PBS_MACKUP_HOME", home.path, 1)
        defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
        try Keychain.set(.token, Data("token".utf8))
        try Keychain.set(.encryptionKey, Data("key".utf8))
        // Fake client: reads the key from stdin, lists one snapshot, and for any other command
        // writes its argv one per line and returns nothing.
        let standIn = home.appendingPathComponent("client"), noted = home.appendingPathComponent("arguments")
        try Data(#"""
            #!/bin/sh
            cat > /dev/null
            case "$1" in
                snapshot) echo '[{"backup-type":"host","backup-id":"test-mac","backup-time":1,"files":[{"filename":"Downloads.pxar.didx"}]}]' ;;
                *) printf '%s\n' "$@" > "$PBS_MACKUP_HOME/arguments"; echo '[]' ;;
            esac
            """#.utf8).write(to: standIn)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: standIn.path)
        let config = Config(repository: "test@pbs!mac@127.0.0.1:0:store", namespace: "test", backupID: "test-mac",
                            sources: [], clientPath: standIn.path)
        try config.save()
        func arrived() throws -> [[UInt8]] { try Data(contentsOf: noted).split(separator: 0x0A).map { Array($0) } }

        // NFC ü. Swift treats NFC and NFD strings as equal; their bytes differ.
        let path = "Z\u{FC}rich/B\u{FC}cher", given = Array("/\(path)".utf8)
        #expect(Array(path.utf8) != Array(path.decomposedStringWithCanonicalMapping.utf8))
        let snapshot = "host/test-mac/1970-01-01T00:00:01Z"

        // Run tool -> client: list, restore, and versions.
        let client = try Client(config: config)
        #expect(try client.list(snapshot: snapshot, archive: "Downloads.pxar", path: path).isEmpty)
        #expect(try arrived().contains(given))
        try FileManager.default.removeItem(at: noted)
        #expect(throws: Client.Failure.self) { try client.restore(snapshot: snapshot, archive: "Downloads.pxar", path: path, into: home) }
        #expect(try arrived().contains(given))
        try FileManager.default.removeItem(at: noted)
        #expect(try client.versions(archive: "Downloads.pxar", path: path + "/x").isEmpty)
        #expect(try arrived().contains(given))

        // App -> run tool -> client, launched like `RunTool.call` does. Debug build only, since it
        // honours PBS_MACKUP_HOME.
        let tool = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/pbs-mackup-run")
        let environment = ProcessInfo.processInfo.environment.merging(["PBS_MACKUP_HOME": home.path]) { $1 }
        for command in [["list", snapshot, "Downloads.pxar", path], ["versions", "Downloads.pxar", path + "/x"]] {
            try FileManager.default.removeItem(at: noted)
            let result = try Child(tool, command, environment: environment).finish()
            #expect(result.status == 0, "\(String(decoding: result.errors, as: UTF8.self))")
            #expect(try arrived().contains(given), "\(command)")
        }
    }
}

// MARK: - The settings manifest

@Test func theSettingsManifestGoesUpWithTheFoldersAsABlobOfItsOwn() {
    var config = Config(repository: "test@pbs!mac@127.0.0.1:0:store", namespace: "test", backupID: "test-mac",
                        sources: ["/Users/me"])
    let manifest = URL(fileURLWithPath: "/cache/settings.json")
    // Mac Settings (beta) is off by default: only the folders are backed up.
    #expect(Runner.backupArguments(config: config, root: "/mnt", changed: nil, manifest: manifest).prefix(3)
            == ["backup", "me.pxar:/mnt/Users/me", "--backup-id"])
    config.macSettings = true
    let arguments = Runner.backupArguments(config: config, root: "/mnt", changed: nil, manifest: manifest)
    #expect(arguments.prefix(3) == ["backup", "me.pxar:/mnt/Users/me", "settings.conf:/cache/settings.json"])
    // No manifest: backup proceeds without it.
    #expect(!Runner.backupArguments(config: config, root: "/mnt", changed: nil, manifest: nil).contains { $0.hasPrefix("settings.conf") })
}

@Test func aCaptureThatFailsOrHangsIsRecordedAsUnavailable() {
    struct Refused: Error, CustomStringConvertible { var description: String { "not allowed" } }
    #expect(SettingsManifest.capture(loginItems: { throw Refused() }).loginItems == .unavailable("not allowed"))

    let started = Date()
    let slow = SettingsManifest.capture(timeout: 0.2, loginItems: { Thread.sleep(forTimeInterval: 2); return [] })
    #expect(Date().timeIntervalSince(started) < 1)
    #expect(slow.loginItems.status == .unavailable)
    #expect(slow.loginItems.reason?.contains("didn't answer") == true)

    let item = LoginItem(name: "Raycast", bundleID: "com.raycast.macos", path: "/Applications/Raycast.app")
    #expect(SettingsManifest.capture(loginItems: { [item] }).loginItems == .ok([item]))
}
