import Foundation
import LocalAuthentication
import os
import PBSMackupKit

// pbs-mackup-run: with no arguments, does one backup run and exits (how launchd starts it).
// Otherwise runs one command from `commands`, which also lists who may call each.
// The app calls over the helper job's XPC connection (`serve`), which only accepts the app.
// Anyone else runs the tool directly (a terminal, or any process of the user), so commands that
// read backups or change settings or secrets first require Touch ID or the password. The same
// applies to the helper of an unsigned build, which can't tell the app from other processes.
// Every call goes through `carryOut`.

setvbuf(stdout, nil, _IOLBF, 0)

enum Caller {
    /// Started directly as the user: a terminal, a launchd user job, or any other process.
    case terminal
    /// The app, over the helper's XPC connection.
    case app
    /// Started as root: sudo, or launchd for the daemon.
    case root
}

struct Call {
    /// argv, starting with the command name.
    let arguments: [String]
    /// stdin.
    let input: () -> Data
    let caller: Caller
    /// Whether to ask the user for `Command.confirm`. False only for the app when macOS has
    /// verified its signature (or the user already confirmed this process); true for direct
    /// runs and for the helper of an unsigned build, where the caller can't be identified.
    let confirms: Bool
    /// Whether macOS verified by signature that the caller is the app. A process confirmed once
    /// in an unsigned build isn't asked again (`confirms` is false) but is still not vouched
    /// for, so checks that apply to unvouched callers (e.g. setting a first key) still ask.
    let vouched: Bool
    /// The calling process (parent, or XPC peer), named in the prompt. Nil if unknown.
    let asker: pid_t?
    /// Called after the user confirms.
    var confirmed: () -> Void = {}
}

func json<T: Encodable>(_ value: T) throws -> Data { try JSONEncoder.iso8601.encode(value) }

/// Sanitizes caller-supplied text for the prompt: one line, no control/bidi format characters
/// or quotes that could reorder or break out of the quoting, truncated in the middle if long.
func shown(_ text: String, atMost most: Int = 60) -> String {
    var plain = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: plain.append(" ")
        default: plain.append("“”\"".unicodeScalars.contains(scalar) ? "'" : scalar)
        }
    }
    let line = String(plain)
    guard line.count > most else { return line }
    return line.prefix(most / 2 - 1) + "…" + line.suffix(most / 2)
}

/// A path argument for the prompt: standardized, with ~ for home, quoted.
func shown(file: String) -> String {
    "“" + shown((URL(fileURLWithPath: file).standardizedFileURL.path as NSString).abbreviatingWithTildeInPath) + "”"
}

/// Prompt text for `call`. The dialog reads "<run tool> is trying to <question>.", and the run
/// tool carries the app's name. So unless the caller is vouched for, prefix that it's another
/// program; otherwise a process could run the tool just when the user expects a prompt from the
/// app (e.g. Save Recovery File) and get an identical one. The self-reported name may be a lie;
/// "not the app" is not.
func question(_ reason: String, for call: Call) -> String {
    guard !call.vouched else { return reason }
    // A direct run is never the app (it uses the helper). Over an unsigned build's helper, it
    // may or may not be.
    var asker = call.caller == .app ? "a program that may not be the PBS Mackup app" : "a program other than the PBS Mackup app"
    if let name = call.asker.flatMap(Asker.name) { asker += ", one that calls itself “\(shown(name))”" }
    return "act for \(asker), and \(reason)"
}

/// Asks for Touch ID or the login password. The Keychain gives this tool the token and key
/// without prompting, and any process of the user can run it, so this prompt is what protects
/// them. `reason` completes "… is trying to". With no password set, proceeds without asking.
func confirmOwner(_ call: Call, to reason: String) throws {
    let asked = question(reason, for: call)
    #if DEBUG
    // Tests keep secrets in files under PBS_MACKUP_HOME and never prompt.
    // PBS_MACKUP_CONFIRM=refuse lets a test detect that a prompt would have been shown.
    let environment = ProcessInfo.processInfo.environment
    if environment["PBS_MACKUP_HOME"] != nil {
        guard environment["PBS_MACKUP_CONFIRM"] != "refuse" else {
            throw Failure(description: "Not confirmed: \(asked)")
        }
        return
    }
    #endif
    let context = LAContext()
    let answered = DispatchSemaphore(value: 0)
    let answer = OSAllocatedUnfairLock(initialState: Error?.none)
    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: asked) { confirmed, error in
        if !confirmed { answer.withLock { $0 = error ?? LAError(.authenticationFailed) } }
        answered.signal()
    }
    withExtendedLifetime(context) { answered.wait() }      // the prompt dies with its context
    if let refusal = answer.withLock({ $0 }), (refusal as? LAError)?.code != .passcodeNotSet {
        throw Failure(description: "Nothing was done, because macOS did not confirm that it is you: \(refusal.localizedDescription)")
    }
}

/// Call before storing a key. Replacing a key always asks, even for the app: an attacker's key
/// would let them read all later backups and make the user's recovery copy useless. A first key
/// asks unless the caller is vouched for, since any process can delete the existing item.
func confirmKeyChange(_ call: Call) throws {
    if try Keychain.get(.encryptionKey) != nil {
        try confirmOwner(call, to: "replace the encryption key of your backups")
    } else if !call.vouched {
        try confirmOwner(call, to: "set the encryption key of your backups")
    }
}

func backUp(_ config: Config, _ trigger: Trigger, readEverything: Bool = false) -> Never {
    let runner = Runner(config: config, trigger: trigger, readEverything: readEverything)
    var sources: [DispatchSourceSignal] = []
    for number in [SIGTERM, SIGINT] {
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
        source.setEventHandler { runner.cancel() }
        source.resume()
        sources.append(source)
    }
    withExtendedLifetime(sources) { exit(runner.run().rawValue) }
}

/// A command. Usage text and dispatch both come from `commands`, so adding a command is one
/// entry there.
struct Command: Sendable {
    /// argv[1]; nil for no arguments.
    let name: String?
    /// Argument synopsis for the usage text.
    var arguments = ""
    /// Allowed number of arguments after the name.
    var count = 0...Int.max
    let what: String
    /// Allowed callers; others are refused up front (see `carryOut`). Empty by default so every
    /// command must state it.
    var callers: Set<Caller> = []
    /// Prompt shown when `Call.confirms`. Nil for harmless commands and for those that prompt
    /// themselves.
    var confirm: Reason? = nil
    let run: Run

    /// Completes "… is trying to". May include call details (e.g. the restore target); the
    /// argument count has been checked by then.
    struct Reason: ExpressibleByStringLiteral {
        let text: @Sendable (Call) -> String
        init(stringLiteral text: String) { self.text = { _ in text } }
        init(_ text: @escaping @Sendable (Call) -> String) { self.text = text }
    }

    enum Run {
        /// Always its own process, started by launchd or by hand.
        case backup(Trigger, readEverything: Bool)
        /// The XPC helper, started by launchd.
        case serve
        case plain(@Sendable (Call) throws -> Data)
        /// Needs the config, and only a sealed one.
        case configured(@Sendable (Call, Config) throws -> Data)
    }
}

nonisolated let commands: [Command] = [
    // Backup runs and the helper are separate processes started by launchd, never via the helper.
    Command(name: nil, what: "one scheduled run (what launchd starts)", callers: [.terminal], run: .backup(.scheduled, readEverything: false)),
    Command(name: "--manual", what: "one run started by hand: ignores the battery condition and the interval",
            callers: [.terminal], run: .backup(.manual, readEverything: false)),
    Command(name: "--full", what: "the same, and reads every folder instead of only those that changed",
            callers: [.terminal], run: .backup(.manual, readEverything: true)),
    Command(name: "serve", what: "answer the app over its connection (what launchd starts for it)", callers: [.terminal], run: .serve),
    Command(name: "status", what: "print the state file", callers: [.terminal],
            run: .plain { _ in (try? Data(contentsOf: Paths.state)) ?? Data("no run yet".utf8) }),

    // The rest print JSON. Callers not verified as the app must confirm first.
    Command(name: "snapshots", what: "the snapshots, newest first", callers: [.app, .terminal], confirm: "list your backups",
            run: .configured { _, config in try json(Client(config: config).snapshots()) }),
    Command(name: "settings", arguments: "<snapshot>", count: 1...1, what: "the settings manifest of a snapshot",
            callers: [.app, .terminal], confirm: "read the settings recorded in your backups",
            run: .configured { call, config in try json(Client(config: config).settings(snapshot: call.arguments[1])) }),
    Command(name: "list", arguments: "<snapshot> <archive> [<path>]", count: 2...3, what: "one directory",
            callers: [.app, .terminal], confirm: "read the names in your backups",
            run: .configured { call, config in
                let arguments = call.arguments
                return try json(Client(config: config).list(snapshot: arguments[1], archive: arguments[2],
                                                            path: arguments.count > 3 ? arguments[3] : ""))
            }),
    Command(name: "restore", arguments: "<snapshot> <archive> <path> <folder> [keep-both|replace|skip]", count: 4...5,
            what: "restore one item into a folder; keep-both when not said",
            callers: [.app, .terminal], confirm: Command.Reason { call in "restore files from your backups into \(shown(file: call.arguments[4]))" },
            run: .configured { call, config in
                struct Restored: Encodable { let restored: String? }
                let arguments = call.arguments
                guard let conflict = Client.Conflict(rawValue: arguments.count == 6 ? arguments[5] : "keep-both") else {
                    throw Failure(description: "The last argument is keep-both, replace or skip.")
                }
                let restored = try Client(config: config).restore(snapshot: arguments[1], archive: arguments[2], path: arguments[3],
                                                                  into: URL(fileURLWithPath: arguments[4]), conflict: conflict)
                return try json(Restored(restored: restored?.path))
            }),
    Command(name: "versions", arguments: "<archive> <path>", count: 2...2, what: "the versions of one item, newest first",
            callers: [.app, .terminal], confirm: "read the names in your backups",
            run: .configured { call, config in
                try json(Client(config: config).versions(archive: call.arguments[1], path: call.arguments[2]))
            }),
    Command(name: "index", arguments: "<snapshot> <archive>...", count: 2...Int.max,
            what: "write the names in these archives into a file, for searching; prints the file",
            callers: [.app, .terminal], confirm: "read the names in your backups",
            run: .configured { call, config in
                try json(["index": Client(config: config).index(snapshot: call.arguments[1],
                                                                archives: Array(call.arguments.dropFirst(2))).path])
            }),
    // With Full Disk Access this can read any folder (Mail, Messages, ...) and the output lists
    // what's in it, so it needs confirmation too.
    Command(name: "sizes", arguments: "<folder>", count: 1...1,
            what: "measure a folder and what is in it, for choosing what to leave out; prints the file",
            callers: [.app, .terminal],
            confirm: Command.Reason { call in "read the names and sizes of what is in \(shown(file: call.arguments[1]))" },
            run: .plain { call in try json(["sizes": FolderSizes.measure(call.arguments[1]).save().path]) }),
    Command(name: "check", what: #"{"ok":true} when the server accepts repository, namespace and token"#,
            callers: [.terminal],
            run: .configured { _, config in
                try Client(config: config, needsKey: false).checkConnection()
                return try json(["ok": true])
            }),
    Command(name: "accept",
            what: #"store the settings on standard input, {"config":{…},"token":"…"}, once the server accepts them; without "token" the stored one is tried"#,
            callers: [.app, .terminal], confirm: "change where your backups go",
            run: .plain { call in
                /// `token` is only set when the user entered a new one.
                struct Candidate: Decodable { let config: Config, token: String? }
                guard let candidate = try? JSONDecoder().decode(Candidate.self, from: call.input()) else {
                    throw Failure(description: #"Standard input should be {"config":{…},"token":"…"}, with the configuration as in config.json."#)
                }
                try Client.accept(candidate.config, token: candidate.token.map { Data($0.utf8) })
                return try json(["ok": true])
            }),
    Command(name: "seal", what: "go by config.json as it is now, after it was edited by hand",
            callers: [.terminal], confirm: "change what is backed up and where to",
            run: .plain { _ in
                try Seal.set(config: Config.load())
                return try json(["ok": true])
            }),
    // The app only uses this after restoring a home folder, to store the token the restore
    // used. Settings uses `accept`.
    Command(name: "set-token", what: "store the API token secret from standard input in the Keychain",
            callers: [.app, .terminal], confirm: "replace the API token of your backups",
            run: .plain { call in
                let token = call.input()
                guard !token.isEmpty else { throw Failure(description: "Nothing on standard input.") }
                try Keychain.set(.token, token)
                return try json(["stored": "token"])
            }),
    Command(name: "set-key", what: "store the encryption key file from standard input in the Keychain",
            callers: [.app, .terminal],
            run: .plain { call in
                try confirmKeyChange(call)
                return try json(KeyStore.importKey(call.input()))
            }),
    Command(name: "unlock-key",
            what: #"store the key file that is locked with a passphrase, from standard input as {"key":"…","passphrase":"…"}, without the passphrase"#,
            callers: [.app, .terminal],
            run: .plain { call in
                /// `key` is the key file's text, or a paper key.
                struct Locked: Decodable { let key: String, passphrase: String }
                guard let locked = try? JSONDecoder().decode(Locked.self, from: call.input()) else {
                    throw Failure(description: #"Standard input should be {"key":"…","passphrase":"…"}, with the text of the key file."#)
                }
                try confirmKeyChange(call)
                return try json(KeyStore.importKey(Data(locked.key.utf8), passphrase: locked.passphrase,
                                                   client: Client.executable(clientPath: (try? Config.load())?.clientPath)))
            }),
    Command(name: "create-key", arguments: "[--replace]", count: 0...1,
            what: "make a new encryption key (refused when one exists, unless --replace)",
            callers: [.app, .terminal],
            run: .plain { call in
                let replacing = call.arguments.contains("--replace")
                guard try replacing || !KeyStore.status().present else { throw Failure(description: "There is an encryption key already.") }
                try confirmKeyChange(call)
                return try json(KeyStore.create(client: Client.executable(clientPath: (try? Config.load())?.clientPath),
                                                replacing: replacing))
            }),
    Command(name: "export-key", arguments: "<file>", count: 1...1,
            what: "write the recovery copy of the key, once the owner has confirmed with Touch ID or the password",
            callers: [.app, .terminal],
            run: .plain { call in
                try confirmOwner(call, to: "export the encryption key of your backups to \(shown(file: call.arguments[1]))")
                try KeyStore.export(to: URL(fileURLWithPath: call.arguments[1]))
                return try json(["exported": call.arguments[1]])
            }),
    Command(name: "paper-key", what: "the key as text to print, once the owner has confirmed with Touch ID or the password",
            callers: [.app, .terminal],
            run: .plain { call in
                try confirmOwner(call, to: "print the encryption key of your backups")
                return try json(["text": KeyStore.paperKey(subject: (try? Config.load())?.backupID ?? "this Mac")])
            }),
    Command(name: "setup-status", what: "which of configuration, token and key exist", callers: [.app, .terminal],
            run: .plain { _ in
                struct SetupStatus: Encodable { let configured: Bool, token: Bool, key: KeyStore.Status }
                return try json(SetupStatus(configured: (try? Config.load()) != nil, token: try Keychain.get(.token) != nil,
                                            key: try KeyStore.status()))
            }),
    Command(name: "restore-daemon", what: "restore a home folder for the app, as root (what launchd starts while the app restores this Mac)",
            callers: [.root],
            run: .plain { _ in
                RestoreService.serve()
            }),
    // Run via sudo, which already asked for the admin password; no extra prompt.
    Command(name: "restore-home", arguments: restoreHomeArguments,
            what: "with sudo, from another administrator: a user's whole home folder back from a backup, on a new Mac",
            callers: [.root],
            run: .plain { call in try restoreHome(call) }),
    Command(name: "certificate", arguments: "<host> <port>", count: 2...2,
            what: "the server certificate's fingerprint and whether the client takes it without one",
            callers: [.terminal],
            run: .plain { call in
                final class Found: @unchecked Sendable { var info: ServerCertificate.Info? }
                let found = Found(), done = DispatchSemaphore(value: 0)
                let host = call.arguments[1], port = Int(call.arguments[2]) ?? 8007
                Task {
                    found.info = await ServerCertificate.fetch(host: host, port: port)
                    done.signal()
                }
                done.wait()
                guard let info = found.info else { throw Failure(description: "\(host) is not reachable.") }
                return try json(info)
            }),
]

func usageText(_ shown: [Command]) -> String {
    var lines = ["usage:"]
    for command in shown {
        lines.append("  " + ["pbs-mackup-run", command.name ?? "", command.arguments].filter { !$0.isEmpty }.joined(separator: " "))
        lines.append("      " + command.what)
    }
    return lines.joined(separator: "\n")
}

func usage(_ shown: [Command]) -> Never {
    print(usageText(shown))
    exit(64)
}

/// Early exits that get their own exit status on the command line. The app just gets the
/// message, like any other error.
enum Stopped: Error, CustomStringConvertible {
    /// Wrong argument count; carries the usage text.
    case usage(String)
    case notConfigured(String)

    var description: String {
        switch self {
        case .usage(let text), .notConfigured(let text): return text
        }
    }
}

func refusal(_ command: Command, to caller: Caller) -> String {
    let name = command.name ?? "A backup run"
    switch caller {
    case .app:
        return "\(name) is started from a terminal or by launchd, not by the app."
    case .root:
        return "\(name) is not for root: start it as the user whose backups these are."
    case .terminal:
        return command.callers.contains(.root) ? "\(name) needs root.\n\(usageText([command]))" : "\(name) is only for the app."
    }
}

/// Single entry point for every command, from both the helper and the command line.
/// Checks in order: caller allowed, config present if needed (reported before anything else),
/// argument count, user confirmation, config sealed. Backup runs and `serve` never return.
func carryOut(_ command: Command, _ call: Call) throws -> Data {
    guard command.callers.contains(call.caller) else { throw Failure(description: refusal(command, to: call.caller)) }
    func configuration() throws -> Config {
        do { return try Config.load() } catch {
            throw Stopped.notConfigured("no usable configuration at \(Paths.config.path): \(error.localizedDescription)")
        }
    }
    func countArguments() throws {
        guard command.count.contains(call.arguments.dropFirst().count) else { throw Stopped.usage(usageText([command])) }
    }
    func confirm() throws {
        if call.confirms, let reason = command.confirm {
            try confirmOwner(call, to: reason.text(call))
            call.confirmed()
        }
    }
    switch command.run {
    case .serve:
        try countArguments()
        Helper.serve()
    case .backup(let trigger, let readEverything):
        let config = try configuration()
        try countArguments()
        // The run checks the seal itself and records the result.
        backUp(config, trigger, readEverything: readEverything)
    case .plain(let run):
        try countArguments()
        try confirm()
        return try run(call)
    case .configured(let run):
        let config = try configuration()
        try countArguments()
        try confirm()
        guard Seal.holds(config) else { throw Failure(description: Seal.configChanged) }
        return try run(call, config)
    }
}

/// XPC service for the app. In a signed build macOS verifies every peer against the app's
/// signature (`HelperConnection.restrict`), so nothing prompts except commands that always do.
/// In an ad-hoc signed build any process of the user can connect, so callers confirm as from a
/// terminal, once per running process (`ConfirmedCallers`) so the app doesn't prompt on every
/// click. Key changes and exports still prompt every time.
final class Helper: NSObject, NSXPCListenerDelegate, HelperProtocol {
    private let log = Logger(subsystem: Identity.bundleID, category: "helper")
    private var callers = ConfirmedCallers()
    private let lock = NSLock()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard HelperConnection.restrict(connection, to: Identity.bundleID) else { return false }
        connection.exportedInterface = NSXPCInterface(with: HelperProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func call(_ arguments: [String], input: Data?, reply: @escaping (Data?, String?) -> Void) {
        let command = commands.first { $0.name == arguments.first }
        let name = command?.name ?? "unknown command"
        do {
            guard let command else { throw Failure(description: "The app asked for something this version of the run tool does not know.") }
            let vouched = HelperConnection.checksCaller
            let pid = NSXPCConnection.current()?.processIdentifier
            let known = lock.withLock { pid.map(callers.holds) ?? false }
            var call = Call(arguments: arguments, input: { input ?? Data() }, caller: .app,
                            confirms: !vouched && !known, vouched: vouched, asker: pid)
            call.confirmed = { [self] in if let pid { lock.withLock { callers.note(pid) } } }
            let answer = try carryOut(command, call)
            log.notice("\(name, privacy: .public): done")
            reply(answer, nil)
        } catch {
            // Errors may contain file names, so keep them private; the command name is safe.
            log.error("\(name, privacy: .public): failed: \(String(describing: error))")
            reply(nil, "\(error)")
        }
    }

    static func serve() -> Never {
        // Clean up after calls killed midway (e.g. a key being imported).
        Scratch.removeLeftovers()
        let helper = Helper()
        let listener = NSXPCListener(machServiceName: Identity.helperLabel)
        listener.delegate = helper
        listener.resume()
        withExtendedLifetime(helper) { dispatchMain() }
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard let command = commands.first(where: { $0.name == arguments.first }) else { usage(commands) }
let started: Caller = geteuid() == 0 ? .root : .terminal
#if DEBUG
// A dev build of the app has no helper job, so it runs the tool directly with PBS_MACKUP_APP
// set. "unchecked" (for tests) simulates the app calling an unsigned build's helper, where
// nothing vouches for the caller.
let asApp = ProcessInfo.processInfo.environment["PBS_MACKUP_APP"]
let call = Call(arguments: arguments, input: { FileHandle.standardInput.readDataToEndOfFile() },
                caller: asApp == nil ? started : .app, confirms: asApp == nil || asApp == "unchecked", vouched: asApp == "1",
                asker: getppid())
#else
let call = Call(arguments: arguments, input: { FileHandle.standardInput.readDataToEndOfFile() }, caller: started, confirms: true, vouched: false,
                asker: getppid())
#endif

// Output to stdout; errors to stderr. Usage and not-configured go to stdout with their own
// exit statuses.
do {
    FileHandle.standardOutput.write(try carryOut(command, call) + Data("\n".utf8))
    exit(0)
} catch let stopped as Stopped {
    print(stopped)
    switch stopped {
    case .usage: exit(64)
    case .notConfigured: exit(Runner.Exit.notConfigured.rawValue)
    }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}
