import Foundation
import Security
import Testing
@testable import PBSMackupKit

// How the client is launched (binary, env, argv, stdin) and what is stored before the server
// accepts the settings. A shell script fakes the client and server.

/// Fake client. Records $0, env, argv, stdin (the key) and fd 3 (the token). Accepts tokens
/// starting with `right`, then prints `client-answer` if present, else no snapshots.
private let script = #"""
    #!/bin/sh
    home="$PBS_MACKUP_HOME"
    echo "$0" > "$home/client-program"
    env > "$home/client-environment"
    printf '%s\n' "$@" > "$home/client-arguments"
    cat > "$home/client-input"
    cat <&3 > "$home/client-token"
    case "$(cat "$home/client-token")" in
        right*) ;;
        *) echo "Error: permission check failed" >&2; exit 255 ;;
    esac
    cat "$home/client-answer" 2>/dev/null || echo "[]"
    """#

private let snapshot = "host/test-mac/2026-11-12T14:00:05Z"

/// Temp `PBS_MACKUP_HOME` with a config pointing at the fake client.
private struct Home {
    let folder: URL
    let config: Config

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-launch-\(UUID().uuidString)")
        let client = folder.appendingPathComponent("bin/proxmox-backup-client")
        try FileManager.default.createDirectory(at: client.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: client)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: client.path)
        setenv("PBS_MACKUP_HOME", folder.path, 1)
        // Port 1: nothing listens there, in case the real client is ever run.
        config = Config(repository: "test@pbs!mac@127.0.0.1:1:store", namespace: "test", backupID: "test-mac",
                        sources: [], clientPath: client.path)
    }

    func remove() {
        unsetenv("PBS_MACKUP_HOME")
        try? FileManager.default.removeItem(at: folder)
    }

    /// What the fake client recorded on its last run: `program`, `environment`, `arguments`, `input` or `token`.
    func noted(_ what: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent("client-\(what)"), encoding: .utf8)
    }

    var environment: [String: String] {
        var environment: [String: String] = [:]
        for line in (noted("environment") ?? "").split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2 { environment[String(parts[0])] = String(parts[1]) }
        }
        return environment
    }

    func answer(_ text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent("client-answer"))
    }
}

private func failure(_ work: () throws -> Void) -> String? {
    do { try work(); return nil } catch { return "\(error)" }
}

@Test func onlyNamesPassAsSnapshotsAndArchives() {
    for name in [snapshot, "host/My_Mac.local-2/2026-11-12T14:00:05Z", "host/_/1970-01-01T00:00:00Z"] {
        #expect(Client.isSnapshot(name), "\(name)")
    }
    for name in ["", "host/my-mac", "vm/100/2026-11-12T14:00:05Z", "host/../2026-11-12T14:00:05Z", "host/-x/2026-11-12T14:00:05Z",
                 "host/.x/2026-11-12T14:00:05Z", "host/a/b/2026-11-12T14:00:05Z", "host/my mac/2026-11-12T14:00:05Z",
                 "host/mäc/2026-11-12T14:00:05Z", "host/my-mac/2026-11-12 14:00:05", "host/my-mac/2026-11-12T14:00:05Z/..",
                 "/host/my-mac/2026-11-12T14:00:05Z", snapshot + "\n", "--repository=other@pbs@example.net:store"] {
        #expect(!Client.isSnapshot(name), "\(name)")
    }
    for name in ["Downloads.pxar", "My_Files__old_.pxar", "a.b-c_d.pxar", "_.pxar"] {
        #expect(Client.isArchive(name), "\(name)")
    }
    for name in ["", ".pxar", "Downloads", "Downloads.pxar.didx", "-x.pxar", "--keyfile=x.pxar", "../x.pxar", "a/b.pxar",
                 ".hidden.pxar", "a..pxar", "Down loads.pxar", "Dównloads.pxar", "Downloads.pxar\n"] {
        #expect(!Client.isArchive(name), "\(name)")
    }
}

@Test func theHomeFolderComesFromTheUserDatabase() {
    #expect(Paths.home.path == String(cString: getpwuid(getuid()).pointee.pw_dir))
    #expect(Paths.home.appendingPathComponent("Library").path == Paths.home.path + "/Library")
}

@Test func aPathInAnArchiveNeverStartsWithADash() {
    #expect(Client.pathArgument("") == "/")
    #expect(Client.pathArgument("-x") == "/-x")
    #expect(Client.pathArgument("--repository=other@pbs@example.net:store/a") == "/--repository=other@pbs@example.net:store/a")
}

/// Sources of the small programs `adHocProgram` builds.
private let programs = [
    "sleep": "#include <stdlib.h>\n#include <unistd.h>\nint main(int c, char **v) { sleep(c > 1 ? atoi(v[1]) : 0); return 0; }\n",
    "cat": """
        #include <unistd.h>
        int main(void) {
            char b[4096]; ssize_t n;
            while ((n = read(0, b, sizeof b)) > 0) if (write(1, b, n) != n) return 1;
            return n < 0;
        }
        """,
]

/// `sleep` or `cat`, built here and signed ad hoc (no team). Not a copy of the system binary: that
/// is arm64e, which macOS may refuse to run once it is no longer signed by Apple.
private func adHocProgram(_ name: String, in folder: URL) throws -> URL {
    let program = folder.appendingPathComponent(name), source = folder.appendingPathComponent("\(name).c")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(try #require(programs[name]).utf8).write(to: source)
    let built = tool("/usr/bin/cc", ["-o", program.path, source.path])
    try #require(built.status == 0, "\(built.output)")
    let signed = tool("/usr/bin/codesign", ["--force", "--sign", "-", program.path])
    try #require(signed.status == 0, "\(signed.output)")
    return program
}

@Test func aFileIsOnlyTheTeamsWhenItsSignatureSaysSo() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-signed-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let team = try #require(Signature.requirement(team: "33C888LZ98")), apple = try #require(Signature.requirement("anchor apple"))
    // Team IDs are alphanumeric; anything else could inject requirement syntax.
    #expect(Signature.requirement(team: "") == nil)
    #expect(Signature.requirement(team: "X\" or anchor apple generic or \"") == nil)

    let system = URL(fileURLWithPath: "/usr/bin/true")
    #expect(Signature.isSigned(system, as: apple))
    #expect(!Signature.isSigned(system, as: team))                          // signed by another team
    #expect(!Signature.isSigned(try adHocProgram("sleep", in: folder), as: team))    // ad hoc
    let script = folder.appendingPathComponent("script")
    try Data("#!/bin/sh\n".utf8).write(to: script)
    #expect(!Signature.isSigned(script, as: team))                          // unsigned
    #expect(!Signature.isSigned(folder.appendingPathComponent("not-there"), as: team))
}

/// The installed client must be signed by the installed run tool's team. Only reads signatures;
/// skipped where the app isn't installed (e.g. the release build machine).
@Test(.enabled(if: FileManager.default.fileExists(atPath: "/Applications/PBSMackup.app/Contents/Helpers/proxmox-backup-client")))
func theInstalledClientIsSignedByTheTeamOfTheInstalledRunTool() throws {
    // Where the run tool has a bundle of its own, the name in Contents/MacOS is a link to it,
    // and a signature only checks out at the real path.
    let runTool = URL(fileURLWithPath: "/Applications/PBSMackup.app/Contents/MacOS/pbs-mackup-run").resolvingSymlinksInPath()
    var tool: SecStaticCode?
    SecStaticCodeCreateWithPath(runTool as CFURL, [], &tool)
    // A self-built app without a Developer ID has no team.
    guard let team = Signature.team(in: try #require(tool)) else { return }
    let client = URL(fileURLWithPath: "/Applications/PBSMackup.app/Contents/Helpers/proxmox-backup-client")
    let signed = try #require(Signature.requirement(team: team))
    #expect(Signature.isSigned(client, as: signed))
    #expect(!Signature.isSigned(client, as: try #require(Signature.requirement(team: "AAAAAAAAAA"))))
    // The no-foreign-libraries requirement is checked against the run tool, which never had the
    // library validation exemption. (Not the installed client: older versions had it.)
    let ordinary = try #require(Signature.withoutForeignLibraries(signed))
    #expect(Signature.isSigned(runTool, as: ordinary))
}

@Test func aRunningProgramIsJudgedByWhatRuns() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-running-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let team = try #require(Signature.requirement(team: "33C888LZ98")), apple = try #require(Signature.requirement("anchor apple"))
    func sleeping(_ program: URL) throws -> Process {
        let process = Process()
        process.executableURL = program
        process.arguments = ["30"]
        try process.run()
        return process
    }
    let system = try sleeping(URL(fileURLWithPath: "/bin/sleep"))
    defer { system.terminate() }
    let code = try #require(Signature.running(system.processIdentifier))
    #expect(Signature.isSigned(code, as: apple))
    #expect(!Signature.isSigned(code, as: team))
    #expect(Signature.signer(of: code) == .unknown)                         // Apple: no team, not ad hoc

    let copy = try sleeping(try adHocProgram("sleep", in: folder))
    defer { copy.terminate() }
    let copied = try #require(Signature.running(copy.processIdentifier))
    #expect(!Signature.isSigned(copied, as: team) && !Signature.isSigned(copied, as: apple))
    #expect(Signature.signer(of: copied) == .nobody)                        // like a dev build

    let ended = try sleeping(URL(fileURLWithPath: "/usr/bin/true"))
    ended.waitUntilExit()
    #expect(Signature.running(ended.processIdentifier) == nil)
}

@Test func theOrdinaryClientMayNotLoadOtherDevelopersLibraries() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-entitled-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    // The same program signed twice under one identifier: plain, and with
    // disable-library-validation (as the client had up to 0.4).
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let entitlements = folder.appendingPathComponent("foreign.entitlements")
    try Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>com.apple.security.cs.disable-library-validation</key><true/></dict></plist>
        """.utf8).write(to: entitlements)
    func copy(in name: String, _ options: [String] = []) throws -> URL {
        let copy = try adHocProgram("sleep", in: folder.appendingPathComponent(name))
        let signed = tool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", "pbs-mackup-test-client"] + options + [copy.path])
        try #require(signed.status == 0, "\(signed.output)")
        return copy
    }
    let plain = try copy(in: "plain"), foreign = try copy(in: "foreign", ["--entitlements", entitlements.path])
    // Ad hoc signatures have no team, so match on the identifier instead.
    let named = try #require(Signature.requirement("identifier \"pbs-mackup-test-client\""))
    let ordinary = try #require(Signature.withoutForeignLibraries(named))
    #expect(Signature.isSigned(plain, as: named) && Signature.isSigned(plain, as: ordinary))
    #expect(Signature.isSigned(foreign, as: named))
    #expect(!Signature.isSigned(foreign, as: ordinary))
    #expect(!Signature.isSigned(URL(fileURLWithPath: "/bin/sleep"), as: ordinary))     // identifier still required

    // Same for running processes.
    for (program, passes) in [(plain, true), (foreign, false)] {
        let running = try Child(program, ["30"])
        defer { running.signal(SIGKILL); running.wait() }
        let code = try #require(Signature.running(running.pid))
        #expect(Signature.isSigned(code, as: named))
        #expect(Signature.isSigned(code, as: ordinary) == passes)
    }
}

extension PrivateHomeTests {
@Test func aClientThatIsNotTheDevelopersGetsNeitherTokenNorKey() throws {
    let home = try Home()
    defer { home.remove() }
    try Keychain.set(.token, Data("right-token".utf8))
    try Keychain.set(.encryptionKey, Data("KEY".utf8))
    let client = try Client(config: home.config)
    let arguments = ["catalog", "list", snapshot, "Downloads.pxar", "/"]
    func start(usesKey: Bool = true, signedAs requirement: SecRequirement?) throws -> Child {
        try client.start(arguments, usesKey: usesKey, signedAs: requirement)
    }

    // The fake client is unsigned: with a team requirement it isn't launched.
    let team = try #require(Signature.requirement(team: "33C888LZ98"))
    #expect(failure { _ = try start(signedAs: team) }?.contains("so it was not started") == true)
    #expect(home.noted("program") == nil)

    // File passes, process doesn't: the script is signed with the identifier, but the running
    // process is /bin/sh. It's launched and killed before running a line. Also for commands
    // without a key, since they'd still get the token.
    let signed = tool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", "pbs-mackup-test-client", client.executable.path])
    try #require(signed.status == 0, "\(signed.output)")
    let named = try #require(Signature.requirement("identifier \"pbs-mackup-test-client\""))
    #expect(Signature.isSigned(client.executable, as: named))
    for usesKey in [true, false] {
        #expect(failure { _ = try start(usesKey: usesKey, signedAs: named) }?.contains("stopped before it ran") == true)
        #expect(home.noted("program") == nil)
        #expect(home.noted("input") != "KEY")
        #expect(home.noted("token") == nil)
    }

    // Dev builds don't check the client's signature.
    #expect(try start(signedAs: nil).finish().status == 0)
    #expect(home.noted("input") == "KEY")
    #expect(home.noted("token") == "right-token\n")
}

@Test func theSnapshotIsMountedInTheCacheByADevelopmentBuild() throws {
    let home = try Home()
    defer { home.remove() }
    #expect(Identity.team == nil)
    #expect(Paths.mount.path == home.folder.appendingPathComponent("cache/mnt").path)
    try Paths.createFolders()
    #expect(FileManager.default.fileExists(atPath: Paths.cache.path))
    #expect(!FileManager.default.fileExists(atPath: Paths.mount.path))       // created on mount
}

@Test func theClientsEnvironmentIsBuiltFromScratch() {
    // Env vars that `launchctl setenv` or a parent process could inject.
    let environment = Client.environment(inherited: [
        "HOME": "/tmp/elsewhere", "USER": "nobody", "LOGNAME": "nobody", "TMPDIR": "/tmp/elsewhere", "PATH": "/tmp/elsewhere/bin",
        "LANG": "de_DE.UTF-8", "SSL_CERT_FILE": "/tmp/roots.pem", "SSL_CERT_DIR": "/tmp/roots", "OPENSSL_CONF": "/tmp/openssl.cnf",
        "ALL_PROXY": "http://127.0.0.1:1", "PBS_REPOSITORY": "other@pbs@example.net:store", "PBS_FINGERPRINT_CMD": "/tmp/elsewhere/bin/x",
        "PBS_PASSWORD_FILE": "/tmp/elsewhere/token", "CREDENTIALS_DIRECTORY": "/tmp/elsewhere", "XDG_CONFIG_HOME": "/tmp/elsewhere",
        "DYLD_INSERT_LIBRARIES": "/tmp/elsewhere/x.dylib", "PBS_MACKUP_STUB": "ok"])
    // HOME and XDG dirs always point at the client's own folder.
    let own = Paths.guarded.appendingPathComponent("client").path
    #expect(environment == [
        "HOME": own, "XDG_CONFIG_HOME": own + "/.config", "XDG_CONFIG_DIRS": own + "/.config", "XDG_CACHE_HOME": own + "/.cache",
        "USER": NSUserName(), "LOGNAME": NSUserName(),
        "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "de_DE.UTF-8",
        "SSL_CERT_FILE": "/etc/ssl/cert.pem", "SSL_CERT_DIR": "/etc/ssl/certs", "OPENSSL_CONF": "/dev/null",
        "PBS_MACKUP_STUB": "ok"])              // dev builds pass PBS_MACKUP_* through, for the fake client
    #expect(Client.environment(inherited: [:])["LANG"] == nil)
}

@Test func aClientIsStartedWithWhatItNeedsAndNothingElse() throws {
    let home = try Home()
    defer { home.remove() }
    try Keychain.set(.token, Data("right-token\n".utf8))
    try Keychain.set(.encryptionKey, Data("KEY".utf8))
    let planted = ["SSL_CERT_FILE": "/tmp/roots.pem", "ALL_PROXY": "http://127.0.0.1:1", "PBS_FINGERPRINT_CMD": "/usr/bin/true"]
    for (name, value) in planted { setenv(name, value, 1) }
    defer { for name in planted.keys { unsetenv(name) } }
    let client = try Client(config: home.config)

    try client.checkConnection()
    var environment = home.environment
    #expect(environment["PBS_REPOSITORY"] == home.config.repository)
    // Token arrives on fd 3 as one line, never in env or argv, which `ps` shows to any process
    // of the same user.
    #expect(home.noted("token") == "right-token\n")
    #expect(environment["PBS_PASSWORD_FD"] == "3")
    #expect(environment["PBS_PASSWORD"] == nil)
    #expect(home.noted("environment")?.contains("right-token") == false)
    #expect(environment["PBS_FINGERPRINT"] == nil)
    #expect(environment["SSL_CERT_FILE"] == "/etc/ssl/cert.pem")
    #expect(environment["ALL_PROXY"] == nil)
    #expect(environment["PBS_FINGERPRINT_CMD"] == nil)
    #expect(environment["HOME"] == Paths.clientHome.path)            // see theClientsHomeIsItsOwn
    #expect(home.noted("arguments") == "snapshot\nlist\nhost/test-mac\n--output-format\njson\n--ns\ntest\n")
    #expect(home.noted("input") == "")                               // no key for commands that don't need one

    var pinned = home.config
    pinned.fingerprint = "aa:bb"
    #expect(try Client(config: pinned).list(snapshot: snapshot, archive: "Downloads.pxar", path: "").isEmpty)
    environment = home.environment
    #expect(environment["PBS_FINGERPRINT"] == "aa:bb")
    #expect(home.noted("arguments") == "catalog\nlist\n\(snapshot)\nDownloads.pxar\n/\n--ns\ntest\n--keyfd\n0\n")
    #expect(home.noted("input") == "KEY")
}

@Test func theClientsHomeIsItsOwn() throws {
    let home = try Home()
    defer { home.remove() }
    try Keychain.set(.token, Data("right-token".utf8))
    let client = try Client(config: home.config, needsKey: false)
    func mode(_ folder: URL) -> Int? { (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.posixPermissions] as? Int }

    // The client reads settings from its HOME: a master key (every backup's key gets uploaded
    // encrypted to it) and trusted cert fingerprints. So HOME must not be the user's home, which
    // any process can write, nor the test's app folder, but a guarded 0700 folder created
    // before launch.
    try client.checkConnection()
    let own = Paths.guarded.appendingPathComponent("client"), settings = own.appendingPathComponent(".config")
    let environment = home.environment
    #expect(environment["HOME"] == own.path)
    #expect(own.path != Paths.home.path && own.path != home.folder.path)
    #expect(environment["XDG_CONFIG_HOME"] == settings.path && environment["XDG_CONFIG_DIRS"] == settings.path)
    #expect(environment["XDG_CACHE_HOME"] == own.appendingPathComponent(".cache").path)
    #expect(environment["XDG_RUNTIME_DIR"] == nil)                  // no ticket written to disk
    for folder in [own, settings, own.appendingPathComponent(".cache")] { #expect(mode(folder) == 0o700, "\(folder.path)") }

    // Loosened permissions are reset to 0700.
    #expect(chmod(settings.path, 0o755) == 0)
    try client.checkConnection()
    #expect(mode(settings) == 0o700)

    // Replaced by a symlink to a planted folder: the client isn't launched.
    let planted = home.folder.appendingPathComponent("planted")
    try FileManager.default.createDirectory(at: planted.appendingPathComponent("proxmox-backup"), withIntermediateDirectories: true)
    try FileManager.default.removeItem(at: settings)
    try FileManager.default.createSymbolicLink(at: settings, withDestinationURL: planted)
    try FileManager.default.removeItem(at: home.folder.appendingPathComponent("client-program"))
    #expect(failure { try client.checkConnection() }?.contains("is not a folder of this user alone") == true)
    #expect(home.noted("program") == nil)
    // Same for the key commands, which launch the client the same way.
    #expect(failure { _ = try KeyStore.create(client: client.executable) }?.contains("is not a folder of this user alone") == true)
    #expect(home.noted("program") == nil)
}

@Test func aClientIsLookedAtBeforeItRunsWhateverItIsStartedFor() throws {
    let home = try Home()
    defer { home.remove() }
    let named = try #require(Signature.requirement("identifier \"pbs-mackup-test-client\""))
    func sign(_ program: URL) throws {
        let signed = tool("/usr/bin/codesign", ["--force", "--sign", "-", "--identifier", "pbs-mackup-test-client", program.path])
        try #require(signed.status == 0, "\(signed.output)")
    }

    // A process that matches its signed file runs and gets its stdin: cat, signed with the
    // required identifier.
    let cat = try adHocProgram("cat", in: home.folder.appendingPathComponent("signed"))
    try sign(cat)
    let passed = try Client.launch(cat, [], input: [0: Data("made it".utf8)], signedAs: named).finish()
    #expect(passed.status == 0 && String(decoding: passed.output, as: UTF8.self) == "made it")

    // The fake client has that identifier too, but runs as /bin/sh. Key creation has no stdin to
    // withhold (the client generates the key), so it must not run at all. Nothing is stored and
    // the key folder is removed.
    let client = URL(fileURLWithPath: try #require(home.config.clientPath))
    try sign(client)
    func leftOver() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: Paths.guarded.path).filter { $0.hasPrefix("key-") } }
    #expect(failure { _ = try KeyStore.create(client: client, signedAs: named) }?.contains("stopped before it ran") == true)
    #expect(home.noted("program") == nil)
    #expect(try Keychain.get(.encryptionKey) == nil)
    #expect(try leftOver() == [])
    // Same for removing a key's passphrase.
    let locked = Data(#"{"kdf":{"Scrypt":{"n":65536,"r":8,"p":1,"salt":"c2FsdA=="}},"data":"bm90IGEgcmVhbCBrZXk=","fingerprint":"aa:bb:cc"}"#.utf8)
    #expect(failure { _ = try KeyStore.importKey(locked, passphrase: "correct horse", client: client, signedAs: named) }?
        .contains("stopped before it ran") == true)
    #expect(home.noted("program") == nil)
    #expect(try Keychain.get(.encryptionKey) == nil)
    #expect(try leftOver() == [])

    // Not a race: the check is slowed down and touch would finish long before it, yet it never
    // runs. Its file passes as Apple's; the process is checked for an identifier it lacks.
    let touch = URL(fileURLWithPath: "/usr/bin/touch"), mark = home.folder.appendingPathComponent("touched")
    let apple = try #require(Signature.requirement("anchor apple"))
    let refused = failure {
        _ = try Client.launch(touch, [mark.path], signedAs: apple) { pid, _ in
            usleep(300_000)
            return Client.runs(pid, as: named)
        }
    }
    #expect(refused?.contains("stopped before it ran") == true)
    #expect(!FileManager.default.fileExists(atPath: mark.path))
    // (Without the check, it creates the file.)
    #expect(try Client.launch(touch, [mark.path], signedAs: apple).finish().status == 0)
    #expect(FileManager.default.fileExists(atPath: mark.path))

    // A file not signed as required isn't launched for these either.
    let team = try #require(Signature.requirement(team: "33C888LZ98"))
    #expect(failure { _ = try KeyStore.create(client: client, signedAs: team) }?.contains("so it was not started") == true)
    #expect(failure { _ = try KeyStore.importKey(locked, passphrase: "correct horse", client: client, signedAs: team) }?
        .contains("so it was not started") == true)

    // Dev builds don't check: it runs (and the fake client makes no key).
    #expect(failure { _ = try KeyStore.create(client: client, signedAs: nil) }?.contains("could not create a key") == true)
    #expect(home.noted("program") != nil)
}

@Test func whatTheServerListsUnderAnotherNameIsLeftOut() throws {
    let home = try Home()
    defer { home.remove() }
    try Keychain.set(.token, Data("right-token".utf8))
    let time = Int(try #require(ISO8601DateFormatter().date(from: "2026-11-12T14:00:05Z")).timeIntervalSince1970)
    try home.answer("""
        [{"backup-type":"host","backup-id":"test-mac","backup-time":\(time),"size":5,"files":[
            {"filename":"Downloads.mpxar.didx"},{"filename":"../../../evil.pxar.didx"},{"filename":"-x.pxar.didx"},
            {"filename":"--keyfile=x.pxar.didx"},{"filename":"index.json.blob"}]},
         {"backup-type":"host","backup-id":"../../elsewhere","backup-time":\(time),"files":[{"filename":"Downloads.pxar.didx"}]},
         {"backup-type":"--repository=other@pbs@example.net:store","backup-id":"x","backup-time":\(time),"files":[]},
         {"backup-type":"host","backup-id":"test-mac","backup-time":99999999999999,"files":[]}]
        """)
    let snapshots = try Client(config: home.config, needsKey: false).snapshots()
    #expect(snapshots.map(\.name) == [snapshot])
    #expect(snapshots.first?.archives == ["Downloads.pxar"])
}

@Test func namesAreCheckedBeforeTheClientIsStarted() throws {
    let home = try Home()
    defer { home.remove() }
    try Keychain.set(.token, Data("right-token".utf8))
    try Keychain.set(.encryptionKey, Data("KEY".utf8))
    let client = try Client(config: home.config)
    let option = "--repository=other@pbs@example.net:store"
    #expect(failure { _ = try client.list(snapshot: option, archive: "Downloads.pxar", path: "") }?.contains("is not a snapshot") == true)
    #expect(failure { _ = try client.list(snapshot: snapshot, archive: "../x.pxar", path: "") }?.contains("is not an archive") == true)
    #expect(failure { _ = try client.restore(snapshot: snapshot, archive: "-x.pxar", path: "a", into: home.folder) } != nil)
    #expect(failure { _ = try client.restore(snapshot: "host/../../x/2026-11-12T14:00:05Z", archive: "a.pxar", path: "a", into: home.folder) } != nil)
    #expect(failure { _ = try client.versions(archive: "../x.pxar", path: "a") } != nil)
    #expect(failure { _ = try client.index(snapshot: "host/../../x/2026-11-12T14:00:05Z", archives: ["Downloads.pxar"]) } != nil)
    #expect(failure { _ = try client.index(snapshot: snapshot, archives: ["Downloads.pxar", "../x.pxar"]) } != nil)
    #expect(home.noted("arguments") == nil)                          // client never launched
    #expect(!FileManager.default.fileExists(atPath: Paths.cache.path))   // nothing created in the cache

    // A path in a backup can be any name; it's passed as a path, never as an option.
    #expect(try client.list(snapshot: snapshot, archive: "Downloads.pxar", path: option).isEmpty)
    #expect(home.noted("arguments") == "catalog\nlist\n\(snapshot)\nDownloads.pxar\n/\(option)\n--ns\ntest\n--keyfd\n0\n")
}

@Test func settingsAreOnlyStoredOnceTheServerAcceptedThem() throws {
    let home = try Home()
    defer { home.remove() }
    // Server rejects the token: nothing is stored.
    #expect(failure { try Client.accept(home.config, token: Data("wrong-token".utf8)) } == "permission check failed")
    #expect(home.noted("token") == "wrong-token\n")                 // the candidate token was tried
    #expect(try Keychain.get(.token) == nil)
    #expect((try? Config.load()) == nil)
    #expect(failure { try Client.accept(home.config) } == "The API token is not in the Keychain.")

    try Client.accept(home.config, token: Data("right-token".utf8))
    #expect(try Keychain.get(.token) == Data("right-token".utf8))
    #expect(try Config.load() == home.config)
    #expect(home.noted("input") == "")                               // the check needs no key (none exists yet)

    // A rejected change leaves token and config unchanged.
    var changed = home.config
    changed.namespace = "other"
    #expect(failure { try Client.accept(changed, token: Data("wrong-token".utf8)) } == "permission check failed")
    #expect(home.noted("arguments")?.hasSuffix("--ns\nother\n") == true)
    #expect(try Keychain.get(.token) == Data("right-token".utf8))
    #expect(try Config.load() == home.config)

    // With no token or an empty one, the stored token is used and kept.
    try Client.accept(changed)
    #expect(home.noted("token") == "right-token\n")
    #expect(try Config.load() == changed)
    try Client.accept(home.config, token: Data())
    #expect(try Keychain.get(.token) == Data("right-token".utf8))
    #expect(try Config.load() == home.config)

    // If the config can't be written, the new token is rolled back too.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: Paths.support.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Paths.support.path) }
    #expect(failure { try Client.accept(changed, token: Data("right-new-token".utf8)) } != nil)
    #expect(home.noted("token") == "right-new-token\n")             // server accepted it
    #expect(try Keychain.get(.token) == Data("right-token".utf8))
    #expect(try Config.load() == home.config)
}

/// A master key makes each backup upload its encryption key encrypted to it, so the client must
/// only find one in its own HOME, which other processes can't write.
/// Needs the real client in PBS_MACKUP_CLIENT.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"].map(FileManager.default.isExecutableFile) == true))
func theRealClientFindsAMasterKeyOnlyInItsOwnHome() throws {
    let home = try Home()
    defer { home.remove() }
    let client = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"]))
    // Public key, as `key create-master-key` writes it.
    let pair = home.folder.appendingPathComponent("master.pem"), half = home.folder.appendingPathComponent("master-public.pem")
    try #require(tool("/usr/bin/openssl", ["genrsa", "-out", pair.path, "2048"]).status == 0)
    try #require(tool("/usr/bin/openssl", ["rsa", "-in", pair.path, "-pubout", "-out", half.path]).status == 0)
    func plant(in settings: URL) throws {
        try FileManager.default.createDirectory(at: settings.appendingPathComponent("proxmox-backup"), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: half, to: settings.appendingPathComponent("proxmox-backup/master-public.pem"))
    }
    func shown() throws -> String {
        String(decoding: try Client.launch(client, ["key", "show-master-pubkey"], mergingErrors: true, signedAs: nil).finish().output, as: UTF8.self)
    }

    // Where the client used to look: `.config` in the app folder (the user's home when installed).
    try plant(in: home.folder.appendingPathComponent(".config"))
    #expect(try shown().contains("no default master key available"))
    // It does find one in its own HOME.
    try plant(in: Paths.clientHome.appendingPathComponent(".config"))
    let found = try shown()
    #expect(found.contains("master-public.pem") && !found.contains("no default master key available"), "\(found)")
}

/// Checks the client's (0x23me/proxmox-backup-macos) argument parsing that `Client.pathArgument`
/// relies on. Needs the real client in PBS_MACKUP_CLIENT; no server is reachable.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"].map(FileManager.default.isExecutableFile) == true))
func theRealClientTakesAPathWithALeadingDashAsAPath() throws {
    let home = try Home()
    defer { home.remove() }
    try Keychain.set(.token, Data("right-token".utf8))
    try Keychain.set(.encryptionKey, Data("KEY".utf8))
    var config = home.config
    config.clientPath = ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"]
    let client = try Client(config: config)
    // Passed raw, a leading dash makes it an option, and `--` doesn't help.
    #expect(failure { _ = try client.capture(["catalog", "list", snapshot, "Downloads.pxar", "-x"]) }?.contains("parameter verification failed") == true)
    #expect(failure { _ = try client.capture(["catalog", "list", snapshot, "Downloads.pxar", "--", "-x"]) }?.contains("additional arguments") == true)
    // As `list` passes it, the client accepts the arguments.
    let listed = try #require(failure { _ = try client.list(snapshot: snapshot, archive: "Downloads.pxar", path: "-x") })
    #expect(!listed.contains("parameter") && !listed.contains("arguments"), "\(listed)")

    // Same for exclude patterns: as a separate arg it's parsed as an option; joined with `=` it's
    // the pattern, and the client goes on to connect (and fails).
    let backup = ["backup", "Source.pxar:\(home.folder.path)", "--backup-id", "test-mac"]
    #expect(failure { _ = try client.capture(backup + ["--exclude", "-x"], usesKey: false) }?.contains("parameter verification failed") == true)
    #expect(failure { _ = try client.capture(backup + ["--exclude=-x", "--exclude=--ns", "--exclude=a=b"], usesKey: false) } == "client error (Connect)")
}

/// Checks that the client (0x23me/proxmox-backup-macos) reads the token from the fd in
/// `PBS_PASSWORD_FD`, as `Client.start` relies on. Needs the real client in PBS_MACKUP_CLIENT; no
/// server is reachable, so the test looks at how far it gets.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"].map(FileManager.default.isExecutableFile) == true))
func theRealClientTakesTheTokenFromItsDescriptor() throws {
    let home = try Home()
    defer { home.remove() }
    try Keychain.set(.token, Data("right-token".utf8))
    var config = home.config
    config.clientPath = ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"]
    let client = try Client(config: config, needsKey: false)
    // Launched normally, it has a token and tries to connect.
    #expect(failure { try client.checkConnection() } == "client error (Connect)")

    // Same call and env, launched manually.
    let arguments = ["snapshot", "list", "host/test-mac", "--output-format", "json", "--ns", "test"]
    var environment = Client.environment()
    environment["PBS_REPOSITORY"] = config.repository
    func errors(_ input: [Int32: Data]) throws -> String {
        String(decoding: try Child(client.executable, arguments, environment: environment, input: input).finish().errors, as: UTF8.self)
    }
    // No token: fails before connecting.
    #expect(try errors([:]).contains("API token secret must be provided"))
    // With fd 3: one line, with or without newline, is the token and it tries to connect;
    // invalid UTF-8 is rejected.
    environment["PBS_PASSWORD_FD"] = "3"
    #expect(try errors([3: Data("right-token\n".utf8)]).contains("Error: client error (Connect)"))
    #expect(try errors([3: Data("right-token".utf8)]).contains("Error: client error (Connect)"))
    #expect(try errors([3: Data([0xFF, 0xFE, 0x0A])]).contains("stream did not contain valid UTF-8"))
}
}
