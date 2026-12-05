import Foundation
import os
import Security

/// Runs the bundled `proxmox-backup-client`.
/// Secrets never go in argv or env vars, which any process of the same user can read: the key
/// is passed on stdin (`--keyfd 0`), the token on its own fd (`PBS_PASSWORD_FD`).
public struct Client: Sendable {
    public typealias Failure = PBSMackupKit.Failure

    public let config: Config
    private let token: Data
    private let key: Data
    /// Only set for `restore-home`, for a passphrase-protected key file.
    private let keyPassphrase: Data?

    /// `needsKey: false` is for the connection check during setup, before a key exists.
    public init(config: Config, needsKey: Bool = true) throws {
        try self.init(config: config, token: nil, needsKey: needsKey)
    }

    /// A non-nil `token` overrides the stored one, to test it before saving; see `accept`.
    private init(config: Config, token: Data?, needsKey: Bool) throws {
        guard let token = try token ?? Keychain.get(.token) else {
            throw Failure(description: "The API token is not in the Keychain.")
        }
        // Don't fetch the key when it isn't needed, so it can't leak by mistake.
        guard let key = try needsKey ? Keychain.get(.encryptionKey) : Data() else {
            throw Failure(description: "The encryption key is not in the Keychain.")
        }
        // A key planted in the Keychain by another program would encrypt backups for its owner.
        guard !needsKey || Seal.holds(key: key) else { throw Failure(description: Seal.keyChanged) }
        self.config = config
        self.token = token
        self.key = key
        self.keyPassphrase = nil
    }

    /// For `restore-home`, run as root on a Mac that isn't set up yet: the token and key come
    /// from the user, not the Keychain, so there's no seal to check the key against.
    /// `keyPassphrase` is passed on its own fd (`PBS_ENCRYPTION_PASSWORD_FD`).
    public init(config: Config, token: Data, key: Data, keyPassphrase: Data? = nil) {
        self.config = config
        self.token = token
        self.key = key
        self.keyPassphrase = keyPassphrase
    }

    public var executable: URL { Client.executable(clientPath: config.clientPath) }

    /// Release builds always use the client in the app bundle, ignoring config and env vars.
    /// Debug builds try, in order: `clientPath`, the bundled one, `PBS_MACKUP_CLIENT`, and a
    /// build in a sibling `proxmox-backup-macos` checkout.
    public static func executable(clientPath: String?) -> URL {
        // Not argv[0]: launchd starts the tool with a path relative to the bundle.
        let tool = Bundle.main.executableURL?.resolvingSymlinksInPath() ?? URL(fileURLWithPath: ".")
        let bundled = Client.bundled(for: tool)
        #if DEBUG
        if let path = clientPath { return URL(fileURLWithPath: (path as NSString).expandingTildeInPath) }
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        if let path = ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"] { return URL(fileURLWithPath: path) }
        // .build/debug/pbs-mackup-run: three levels up is the checkout.
        let checkout = tool.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return checkout.deletingLastPathComponent()
            .appendingPathComponent("proxmox-backup-macos/native-target/release/proxmox-backup-client")
        #else
        return bundled
        #endif
    }

    /// `Contents/Helpers/proxmox-backup-client` of the app containing `tool`, whether the tool
    /// is in `Contents/MacOS` or in its own nested bundle.
    static func bundled(for tool: URL) -> URL {
        (Identity.app(of: tool)?.appendingPathComponent("Contents") ?? tool.deletingLastPathComponent().deletingLastPathComponent())
            .appendingPathComponent("Helpers/proxmox-backup-client")
    }

    /// The client's environment, built from scratch. Inherited env vars are dropped: they could
    /// point it at another server, proxy, CA roots, or a command to run.
    ///
    /// `HOME` is `Paths.clientHome`, not the user's home. The client trusts
    /// `~/.config/proxmox-backup`, and any process of the user can write there:
    /// - `master-public.pem` makes every backup upload the key, encrypted to that public key.
    /// - a line in `fingerprints` makes the client accept a bad certificate and send the token.
    /// - `encryption-key.json` becomes the key for commands given none.
    /// `clientHome` is under `Paths.guarded`, out of other developers' reach where the build
    /// has a group container.
    ///
    /// `XDG_CONFIG_HOME`, `XDG_CONFIG_DIRS` (default `/etc/xdg`) and `XDG_CACHE_HOME` are set
    /// explicitly too. `XDG_RUNTIME_DIR` stays unset: the client would cache login tickets
    /// there, and it never needs one since it gets the secret on every run.
    static func environment(inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = ["HOME": Paths.clientHome.path, "XDG_CONFIG_HOME": clientSettings.path, "XDG_CONFIG_DIRS": clientSettings.path,
                           "XDG_CACHE_HOME": clientCache.path, "USER": NSUserName(), "LOGNAME": NSUserName(),
                           "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        environment["LANG"] = inherited["LANG"]
        // The client's OpenSSL looks for CA roots and config in Homebrew's prefix, which is
        // user-writable. Use the system roots and no config, as on a Mac without Homebrew.
        environment["SSL_CERT_FILE"] = "/etc/ssl/cert.pem"
        environment["SSL_CERT_DIR"] = "/etc/ssl/certs"
        environment["OPENSSL_CONF"] = "/dev/null"
        #if DEBUG
        // The tests' stand-in client reads these.
        for (name, value) in inherited where name.hasPrefix("PBS_MACKUP_") { environment[name] = value }
        #endif
        return environment
    }

    static var clientSettings: URL { Paths.clientHome.appendingPathComponent(".config") }
    static var clientCache: URL { Paths.clientHome.appendingPathComponent(".cache") }

    /// Creates the client's home folders with mode 0700. An existing one must be a real
    /// directory (not a symlink) owned by this user; otherwise throws rather than start a client
    /// with config from who knows where.
    static func makeHome() throws {
        try FileManager.default.createDirectory(at: Paths.guarded, withIntermediateDirectories: true)
        for folder in [Paths.clientHome, clientSettings, clientCache] {
            if mkdir(folder.path, 0o700) == 0 { continue }
            let reason = String(cString: strerror(errno))
            var info = stat()
            guard lstat(folder.path, &info) == 0 else {
                throw Failure(description: "The client's own folder \(folder.path) could not be made (\(reason)), so no client was started.")
            }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(),
                  info.st_mode & 0o077 == 0 || chmod(folder.path, 0o700) == 0 else {
                throw Failure(description: "\(folder.path) is not a folder of this user alone, so no client was started. Remove it.")
            }
        }
    }

    /// Appends `--ns`, and `--keyfd 0` unless `usesKey` is false. `mergingErrors` merges stderr
    /// into stdout. Release builds only start a client signed by the same developer.
    public func start(_ arguments: [String], usesKey: Bool = true, mergingErrors: Bool = false) throws -> Child {
        try start(arguments, usesKey: usesKey, mergingErrors: mergingErrors, signedAs: Client.requirement())
    }

    /// The client must be signed by our team, with the `.client` identifier, and without
    /// disable-library-validation. Clients up to 0.4 had that entitlement (for FUSE-T); swapped
    /// in for the current one, such a client would load whatever library it finds.
    /// Nil in debug builds (stand-in clients) and ad-hoc signed builds.
    static func requirement() throws -> SecRequirement? {
        #if DEBUG
        return nil
        #else
        switch Signature.own {
        case .team(let team):
            if let signed = Signature.requirement(team: team, identifier: Identity.bundleID + ".client"),
               let requirement = Signature.withoutForeignLibraries(signed) { return requirement }
        case .nobody:
            return nil
        case .unknown:
            break
        }
        throw Failure(description: "This program no longer matches its own signature, so it starts no client. Install the app again.")
        #endif
    }

    /// Caps RLIMIT_NOFILE at 8192 (soft and hard), once; inherited by clients. In an
    /// incremental backup the client keeps up to (hard - soft/2) files open. launchd gives a
    /// soft limit of 256 and an unlimited hard limit, so the client would hit the kernel limit
    /// (~120,000) and fail with "Too many open files". At 8192 it keeps 4096 open. A lower hard
    /// limit is left alone.
    static let openFiles: rlim_t = {
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        if limit.rlim_max > 8192 {
            limit = rlimit(rlim_cur: 8192, rlim_max: 8192)
            setrlimit(RLIMIT_NOFILE, &limit)
        }
        getrlimit(RLIMIT_NOFILE, &limit)
        return limit.rlim_max
    }()

    /// The only way a client is started. Env is `environment()` plus `variables`; `input`
    /// maps fds to the data written to them.
    ///
    /// With a `requirement`, both the file on disk and the running process are checked, since
    /// the file can be swapped in between. The process starts suspended, so one that fails the
    /// check never runs an instruction and never gets the token, key or passphrase.
    /// `passes` is injectable so tests can use a slow check.
    static func launch(_ executable: URL, _ arguments: [String], adding variables: [String: String] = [:],
                       input: [Int32: Data] = [:], mergingErrors: Bool = false, terminal: Bool = false,
                       signedAs requirement: SecRequirement?,
                       judgedBy passes: (pid_t, SecRequirement) -> Bool = Client.runs) throws -> Child {
        if let requirement, !Signature.isSigned(executable, as: requirement) {
            throw Failure(description: "\(executable.path) is not signed the way this app's developer signs its client, so it was not started. Install the app again.")
        }
        _ = Client.openFiles
        try makeHome()
        // A client that fails to resume (see `Child.resume`) has done nothing and got nothing:
        // kill it and retry, at most three times.
        for _ in 1...3 {
            let child = try Child(executable, arguments, environment: environment().merging(variables) { $1 }, input: input,
                                  mergingErrors: mergingErrors, sendingInput: false, terminal: terminal, suspended: true)
            if let requirement, !passes(child.pid, requirement) {
                child.closeInput()
                // Already killed by macOS: it got nothing, and its status says why.
                guard child.isRunning else { return child }
                child.signal(SIGKILL)
                child.wait()
                throw Failure(description: "The client that started is not signed the way this app's developer signs its client. It was stopped before it ran.")
            }
            if child.resume() {
                child.sendInput()
                return child
            }
            child.closeInput()
            child.signal(SIGKILL)
            child.wait()
        }
        throw Failure(description: "The client was started three times and did not begin to run any of them. Try again, or restart the Mac.")
    }

    static func runs(_ pid: pid_t, as requirement: SecRequirement) -> Bool {
        Signature.running(pid).map { Signature.isSigned($0, as: requirement) } ?? false
    }

    /// `start` with an explicit `requirement`; see `launch`.
    func start(_ arguments: [String], usesKey: Bool = true, mergingErrors: Bool = false,
               signedAs requirement: SecRequirement?) throws -> Child {
        var variables = ["PBS_REPOSITORY": config.repository, "PBS_PASSWORD_FD": "3"]
        variables["PBS_FINGERPRINT"] = config.fingerprint
        // The client reads only the first line from the fd.
        let secret = String(decoding: token, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        var input: [Int32: Data] = [3: Data(secret.utf8)]
        // Without a key, stdin is empty.
        if usesKey { input[0] = key }
        if usesKey, let keyPassphrase {
            variables["PBS_ENCRYPTION_PASSWORD_FD"] = "4"
            input[4] = Data((String(decoding: keyPassphrase, as: UTF8.self).trimmingCharacters(in: .newlines) + "\n").utf8)
        }
        return try Client.launch(executable, arguments + ["--ns", config.namespace] + (usesKey ? ["--keyfd", "0"] : []),
                                 adding: variables, input: input, mergingErrors: mergingErrors, signedAs: requirement)
    }

    /// Returns stdout, or throws with the client's last error line.
    public func capture(_ arguments: [String], usesKey: Bool = true) throws -> Data {
        try capture(start(arguments, usesKey: usesKey))
    }

    func capture(_ child: Child) throws -> Data {
        let result = child.finish()
        guard result.status == 0 else { throw Client.failure(status: result.status, errors: result.errors) }
        return result.output
    }

    /// Streams stdout to `take`; throws like `capture`.
    func stream(_ arguments: [String], to take: (Data) -> Void) throws {
        let result = try start(arguments).finish(output: take)
        guard result.status == 0 else { throw Client.failure(status: result.status, errors: result.errors) }
    }

    /// The last `Error:` line, else the last line of stderr.
    private static func failure(status: Int32, errors: Data) -> Failure {
        let lines = String(decoding: errors, as: UTF8.self).split(separator: "\n")
        let stated = lines.last(where: { $0.hasPrefix("Error: ") }).map { String($0.dropFirst(7)) }
        return Failure(description: stated ?? lines.last.map(String.init) ?? "The client exited with status \(status).")
    }

    /// Throws the server's error if the repository, namespace or token is wrong.
    public func checkConnection() throws {
        _ = try capture(["snapshot", "list", "host/\(config.backupID)", "--output-format", "json"], usesKey: false)
    }

    /// Checks an unsaved config against the server, with `token` if given (non-empty), else the
    /// stored one. Only on success are the token and config saved; otherwise throws and nothing
    /// changes. Needs no encryption key.
    public static func accept(_ candidate: Config, token: Data? = nil) throws {
        let token = token.flatMap { $0.isEmpty ? nil : $0 }
        try Client(config: candidate, token: token, needsKey: false).checkConnection()
        guard let token else { return try candidate.save() }
        let previous = try Keychain.get(.token)
        do {
            try Keychain.set(.token, token)
            try candidate.save()
        } catch {
            // Save both or neither: the old config wasn't checked with the new token. Restore the
            // old token, since a failed set may already have removed it.
            if let previous { try? Keychain.set(.token, previous) }
            throw error
        }
    }

    // MARK: - Names

    /// PBS's rule for backup ids and archive names: `[A-Za-z0-9._-]`, not starting with `.` or `-`.
    private static let safeID = "[A-Za-z0-9_][A-Za-z0-9._-]*"

    /// `host/<id>/<time>`, time as `2026-11-12T14:00:05Z`. Snapshot and archive names come
    /// from the server and the command line and end up in client argv and cache paths, so
    /// anything else is rejected, here and in `isArchive`.
    public static func isSnapshot(_ name: String) -> Bool {
        matches(name, "host/\(safeID)/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z")
    }

    /// `<folder>.pxar`, where `<folder>` follows `safeID` and has no `..`.
    public static func isArchive(_ name: String) -> Bool {
        matches(name, safeID + "\\.pxar") && !name.contains("..")
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        // Not `$`: that also matches before a line break at the end.
        text.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }

    /// Validates names passed to `list`, `restore` etc.
    static func check(snapshot: String? = nil, archives: [String]) throws {
        if let snapshot, !isSnapshot(snapshot) {
            throw Failure(description: "“\(snapshot)” is not a snapshot: it should look like host/my-mac/2026-11-12T14:00:05Z.")
        }
        if let archive = archives.first(where: { !isArchive($0) && $0 != settingsBlob }) {
            throw Failure(description: "“\(archive)” is not an archive: it should look like Documents.pxar.")
        }
    }

    /// The client parses anything starting with `-` as an option, even after `--`, and a file
    /// can be named `-repository=...`. A leading slash makes it a path; the client strips it.
    static func pathArgument(_ path: String) -> String { "/" + path }

    // MARK: - Browsing and restoring

    public struct Snapshot: Codable, Equatable, Identifiable, Sendable {
        public var id: String { name }
        /// `host/<id>/<time>`.
        public let name: String
        public let time: Date
        /// As `<folder>.pxar`.
        public let archives: [String]
        public let size: Int64?
        /// Whether the snapshot holds a settings manifest; older ones don't.
        public var hasSettings = false
    }

    public struct Entry: Codable, Equatable, Identifiable, Sendable {
        public var id: String { name }
        public let name: String
        public let type: String
        public let mtime: Int64
        public let size: Int64?
        public var isDirectory: Bool { type == "directory" }
        public init(name: String, type: String, mtime: Int64, size: Int64?) {
            self.name = name; self.type = type; self.mtime = mtime; self.size = size
        }
    }

    /// This Mac's snapshots, newest first. Entries with invalid names are dropped.
    public func snapshots() throws -> [Snapshot] { try snapshots(group: "host/\(config.backupID)") }

    /// Snapshots of group `host/<id>`, or of the whole namespace if nil; newest first.
    public func snapshots(group: String?) throws -> [Snapshot] {
        struct Raw: Decodable {
            struct File: Decodable { let filename: String }
            let backupType: String, backupID: String, backupTime: Int64
            let files: [File]
            let size: Int64?
            enum CodingKeys: String, CodingKey {
                case backupType = "backup-type", backupID = "backup-id", backupTime = "backup-time", files, size
            }
        }
        let data = try capture(["snapshot", "list"] + (group.map { [$0] } ?? []) + ["--output-format", "json"], usesKey: false)
        let formatter = ISO8601DateFormatter()
        return try JSONDecoder().decode([Raw].self, from: data).compactMap { raw -> Snapshot? in
            let time = Date(timeIntervalSince1970: TimeInterval(raw.backupTime))
            let name = "\(raw.backupType)/\(raw.backupID)/\(formatter.string(from: time))"
            guard Client.isSnapshot(name) else { return nil }
            let files = raw.files.map(\.filename)
            return Snapshot(name: name, time: time, archives: Client.archives(in: files), size: raw.size,
                            hasSettings: files.contains(Client.settingsBlob + ".blob"))
        }.sorted { $0.time > $1.time }
    }

    /// The server stores it as `settings.conf.blob`.
    public static let settingsBlob = "settings.conf"

    /// Folder archives among a snapshot's files, minus the port's `native-macos-payloads` archives.
    static func archives(in files: [String]) -> [String] {
        files.compactMap { file -> String? in
            for suffix in [".mpxar.didx", ".pxar.didx"] where file.hasSuffix(suffix) {
                let base = String(file.dropLast(suffix.count))
                return base.hasPrefix("native-macos-payloads") ? nil : base + ".pxar"
            }
            return nil
        }.filter(isArchive).sorted()
    }

    /// Fetches just the settings manifest; see `Snapshot.hasSettings`.
    public func settings(snapshot: String) throws -> SettingsManifest {
        try Client.check(snapshot: snapshot, archives: [Client.settingsBlob])
        return try SettingsManifest.decode(capture(["restore", snapshot, Client.settingsBlob, "-"]))
    }

    /// Lists one directory; `path` is relative to the archive root, empty for the root.
    public func list(snapshot: String, archive: String, path: String) throws -> [Entry] {
        try Client.check(snapshot: snapshot, archives: [archive])
        let data = try capture(["catalog", "list", snapshot, archive, Client.pathArgument(path)])
        return try JSONDecoder().decode([Entry].self, from: data)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// A file state that differs from the previous one in size or mtime.
    public struct Version: Codable, Equatable, Identifiable, Sendable {
        public var id: String { snapshot }
        /// The oldest snapshot with this state.
        public let snapshot: String
        public let backedUp: Date
        public let modified: Int64
        public let size: Int64?
    }

    /// One entry per change across snapshots (not per snapshot), newest first. `path` is
    /// relative to the archive root.
    public func versions(archive: String, path: String) throws -> [Version] {
        try Client.check(archives: [archive])
        let parent = (path as NSString).deletingLastPathComponent, name = (path as NSString).lastPathComponent
        let snapshots = try snapshots().filter { $0.archives.contains(archive) }
        let seen = OSAllocatedUnfairLock(initialState: (entries: [Entry?](repeating: nil, count: snapshots.count), failure: Error?.none))
        // One client per snapshot, a few at a time.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        for (index, snapshot) in snapshots.enumerated() {
            queue.addOperation {
                let listed = Result { try self.list(snapshot: snapshot.name, archive: archive, path: parent) }
                seen.withLock {
                    switch listed {
                    case .success(let found): $0.entries[index] = found.first { $0.name == name }
                    // A missing path just means the folder didn't exist yet. Any other error (e.g.
                    // the server went away) must surface, or versions would silently go missing.
                    case .failure(let error): if !Client.isMissingPath(error) { $0.failure = $0.failure ?? error }
                    }
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        let (entries, failure) = seen.withLock { $0 }
        if let failure { throw failure }
        return Client.versions(in: Array(zip(snapshots, entries)))
    }

    /// The client only reports this as text, so this is the one place that matches it.
    public static func isMissingPath(_ error: Error) -> Bool { "\(error)".contains("no such path") }

    /// `seen` is newest first, as `snapshots()` returns them.
    static func versions(in seen: [(snapshot: Snapshot, entry: Entry?)]) -> [Version] {
        var versions: [Version] = []
        for (snapshot, entry) in seen.reversed() {
            guard let entry else { continue }
            if let last = versions.last, last.modified == entry.mtime, last.size == entry.size { continue }
            versions.append(Version(snapshot: snapshot.name, backedUp: snapshot.time, modified: entry.mtime, size: entry.size))
        }
        return versions.reversed()
    }

    /// What to do when the folder already has an item of that name.
    public enum Conflict: String {
        /// The restored item gets a numbered name.
        case keepBoth = "keep-both"
        /// Replaced only once the restored item is complete.
        case replace
        case skip
    }

    /// Restores one item into `folder`; returns its final location, or nil if skipped. An
    /// existing item is touched only with `.replace`, and only after the restore completed.
    public func restore(snapshot: String, archive: String, path: String, into folder: URL,
                        conflict: Conflict = .keepBoth) throws -> URL? {
        try Client.check(snapshot: snapshot, archives: [archive])
        let path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !path.isEmpty else { throw Failure(description: "Nothing selected to restore.") }
        let name = (path as NSString).lastPathComponent
        let existing = folder.appendingPathComponent(name)
        let taken = exists(existing)
        if taken && conflict == .skip { return nil }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The client gives the staging folder the metadata of the archive's root folder.
        let staging = folder.appendingPathComponent(".pbs-mackup-restore-\(UUID().uuidString)")
        var keepStaging = false
        defer { if !keepStaging { removeRestored(staging) } }
        // Not `restore --pattern`: that reads the whole archive to find one item.
        _ = try capture(["catalog", "extract", snapshot, archive, Client.pathArgument(path), staging.path])
        let restored = staging.appendingPathComponent(name)
        guard exists(restored) else { throw Failure(description: "The snapshot has no \(path).") }
        if taken && conflict == .replace {
            // Not replaceItemAt: it keeps the old item's metadata. Move the old item into
            // staging (deleted with it), and move it back if the restored one can't take its place.
            let aside = staging.appendingPathComponent("replaced-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: existing, to: aside)
            do { try Client.move(restored, to: existing) } catch let failure {
                do { try FileManager.default.moveItem(at: aside, to: existing) } catch {
                    // The old item is still in staging, so keep staging.
                    keepStaging = true
                    throw Failure(description: "\(name) could not be replaced (\(failure.localizedDescription)), and the item "
                        + "that was there could not be put back. It is at \(aside.path).")
                }
                throw failure
            }
            return existing
        }
        let destination = Client.freeName(for: name, in: folder)
        try Client.move(restored, to: destination)
        return destination
    }

    /// A locked item (Finder's Locked, restored by the client) can't be renamed, so the flags
    /// are cleared for the move and set again afterwards.
    static func move(_ item: URL, to destination: URL) throws {
        var info = stat()
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        let locked = lstat(item.path, &info) == 0 && info.st_flags & locks != 0
        if locked { lchflags(item.path, info.st_flags & ~locks) }
        do { try FileManager.default.moveItem(at: item, to: destination) } catch {
            if locked { lchflags(item.path, info.st_flags) }
            throw error
        }
        if locked { lchflags(destination.path, info.st_flags) }
    }

    /// `name`, or `name 2`, `name 3`, ... before the extension, whichever is not taken in `folder`.
    static func freeName(for name: String, in folder: URL) -> URL {
        var candidate = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var number = 2
        while exists(candidate) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(number)" : "\(base) \(number).\(ext)")
            number += 1
        }
        return candidate
    }
}

extension Signature {
    /// `signed`, plus no `disable-library-validation` entitlement.
    static func withoutForeignLibraries(_ signed: SecRequirement) -> SecRequirement? {
        var text: CFString?
        guard SecRequirementCopyString(signed, [], &text) == errSecSuccess, let text else { return nil }
        return requirement("(\(text)) and ! entitlement[\"com.apple.security.cs.disable-library-validation\"] exists")
    }
}
