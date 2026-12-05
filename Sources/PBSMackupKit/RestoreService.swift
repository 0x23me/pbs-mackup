import Darwin
import Foundation
import os
import Security

/// XPC interface of the restore daemon: the run tool as root, registered with
/// `SMAppService.daemon` only while a home folder is being restored.
/// - Accepts connections only from the app, checked by code signature.
/// - Every message that reads backups or changes anything carries an authorization for
///   `Identity.restoreRight`, granted by an admin.
/// - Token, key and passphrase only travel in these messages and on fds to the client; they are
///   never written to disk. The daemon holds them in memory until Finish, so the app can store
///   them again after the swap (`secrets`).
@objc public protocol RestoreProtocol {
    /// Snapshots holding the caller's home folder, newest first, as `RestoreChoices` JSON.
    /// `request` is a `RestoreRequest` JSON without a snapshot.
    func snapshots(_ request: Data, authorization: Data, reply: @escaping (Data?, String?) -> Void)
    /// Starts restoring the caller's home folder; it is swapped in once the user logs out.
    /// Replies with an error message, or nil once the restore has begun.
    func start(_ request: Data, authorization: Data, reply: @escaping (String?) -> Void)
    /// `RestoreState` JSON, or nil when there is no restore.
    func status(reply: @escaping (Data?) -> Void)
    /// Ends the restore: clears the daemon's state and removes the authorization right.
    /// Before the swap this discards the restored folder. After it, only the home folder's user
    /// may call it: their app has already emptied the aside folder as them
    /// (`HomeRestore.emptyAside`), and the daemon removes it if empty. Replies with an error or
    /// nil.
    func finish(authorization: Data, reply: @escaping (String?) -> Void)
    /// The token, key and passphrase the restore started with, as `RestoreSecrets` JSON, so the
    /// app can store them again: the old keychain is in the aside folder. Only for the home
    /// folder's user, only between the swap and Finish. No admin prompt, since the daemon only
    /// returns what the app sent. Fails when nothing is held, e.g. after a reboot.
    func secrets(reply: @escaping (Data?, String?) -> Void)
}

public struct RestoreRequest: Codable, Sendable {
    public var repository: String
    public var namespace: String
    public var fingerprint: String?
    public var token: String
    /// The key file, as in the recovery copy.
    public var key: Data
    /// Only for a passphrase-protected key file.
    public var passphrase: String?
    public var snapshot: String?

    public init(repository: String, namespace: String, fingerprint: String?, token: String, key: Data,
                passphrase: String?, snapshot: String? = nil) {
        self.repository = repository; self.namespace = namespace; self.fingerprint = fingerprint
        self.token = token; self.key = key; self.passphrase = passphrase; self.snapshot = snapshot
    }

    var client: Client {
        var config = Config(repository: repository, namespace: namespace, backupID: "", sources: [])
        config.fingerprint = fingerprint
        return Client(config: config, token: Data(token.utf8), key: key, keyPassphrase: passphrase.map { Data($0.utf8) })
    }

    var secrets: RestoreSecrets { RestoreSecrets(token: token, key: key, passphrase: passphrase) }
}

/// Secrets entered for the restore, to store again after the swap: the old keychain stays in
/// the aside folder, and the restored one's keychain can't be opened on this Mac.
public struct RestoreSecrets: Codable, Equatable, Sendable {
    public var token: String
    /// The key file, as in the recovery copy.
    public var key: Data
    public var passphrase: String?

    public init(token: String, key: Data, passphrase: String?) {
        self.token = token; self.key = key; self.passphrase = passphrase
    }

    /// Run tool commands (argv, stdin) that store these.
    /// - The token always: the restore just proved it works.
    /// - The key only if the keychain has none, or a `foreign` one (the run tool asks the user
    ///   to confirm). A key the app stored stays: the restored backups were made with it.
    /// - A locked key file goes to `unlock-key` with its passphrase.
    public func storing(over stored: KeyStore.Status) throws -> [(arguments: [String], input: Data)] {
        var steps = [(arguments: ["set-token"], input: Data(token.utf8))]
        guard !stored.present || stored.foreign else { return steps }
        guard KeyStore.isLocked(key) else { return steps + [(["set-key"], key)] }
        guard let passphrase else { throw Failure(description: "The key file is locked, and its passphrase is no longer known.") }
        let locked = try JSONEncoder().encode(["key": String(decoding: key, as: UTF8.self), "passphrase": passphrase])
        steps.append((["unlock-key"], locked))
        return steps
    }
}

public struct RestoreChoices: Codable, Sendable {
    /// `<name>.pxar`
    public let archive: String
    public let snapshots: [Client.Snapshot]
}

public struct RestoreState: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// Client is restoring into the root-only staging folder.
        case restoring
        /// Restore complete; swapped in once the user logs out.
        case waitingForLogout
        /// Swapped in; the previous home folder is set aside.
        case done
        case failed
    }

    public var phase: Phase
    public var user: String
    public var uid: UInt32
    public var home: String
    public var snapshot: String
    public var archive: String
    /// 0...1, while restoring.
    public var progress: Double?
    public var message: String?
    public var notes: [String] = []
    public init(phase: Phase, user: String, uid: UInt32, home: String, snapshot: String, archive: String,
                progress: Double? = nil, message: String? = nil, notes: [String] = []) {
        self.phase = phase; self.user = user; self.uid = uid; self.home = home; self.snapshot = snapshot
        self.archive = archive; self.progress = progress; self.message = message; self.notes = notes
    }

    public var places: HomeRestore.Places { HomeRestore.Places(home: URL(fileURLWithPath: home)) }
    public var restored: String { places.restored.path }
    public var aside: String { places.aside.path }
}

public final class RestoreService: NSObject, NSXPCListenerDelegate, RestoreProtocol, @unchecked Sendable {
    /// Persists the restore state across reboots. Holds no secrets.
    static var stateFile: URL {
        URL(fileURLWithPath: "/Library/Application Support").appendingPathComponent(Identity.bundleID)
            .appendingPathComponent("restore.json")
    }

    private let log = Logger(subsystem: Identity.bundleID, category: "restore")
    private let lock = NSLock()
    private var current: RestoreState?
    /// Held until Finish or failure. Memory only: after a reboot the user enters them again.
    private var secrets: RestoreSecrets?

    /// Entry point launchd runs for `Identity.restoreLabel`.
    public static func serve() -> Never {
        defineRight()
        let service = RestoreService()
        service.resume()
        let listener = NSXPCListener(machServiceName: Identity.restoreLabel)
        listener.delegate = service
        listener.resume()
        withExtendedLifetime((service, listener)) { dispatchMain() }
    }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Only accept the app signed by our own team. An unsigned build has no team to check
        // against, so it accepts nothing.
        guard case .team = Signature.own, HelperConnection.restrict(connection, to: Identity.bundleID) else { return false }
        // Finish removes the right. If the daemon is still running afterwards, put our rule
        // back before the app asks an admin, rather than one someone added in the meantime.
        RestoreService.defineRight()
        connection.exportedInterface = NSXPCInterface(with: RestoreProtocol.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    // MARK: - Messages

    public func snapshots(_ request: Data, authorization: Data, reply: @escaping (Data?, String?) -> Void) {
        do {
            try RestoreService.check(authorization)
            let request = try JSONDecoder().decode(RestoreRequest.self, from: request)
            let account = try caller()
            let archive = Config.archiveName(for: account.home.path)
            let snapshots = try request.client.snapshots(group: nil).filter { $0.archives.contains(archive) }
            reply(try JSONEncoder.iso8601.encode(RestoreChoices(archive: archive, snapshots: snapshots)), nil)
        } catch {
            reply(nil, "\(error)")
        }
    }

    public func start(_ request: Data, authorization: Data, reply: @escaping (String?) -> Void) {
        do {
            try RestoreService.check(authorization)
            let request = try JSONDecoder().decode(RestoreRequest.self, from: request)
            let account = try caller()
            let archive = Config.archiveName(for: account.home.path)
            guard let name = request.snapshot else { throw Failure(description: "No snapshot was chosen.") }
            let client = request.client
            let snapshot = try HomeRestore.choose(from: client.snapshots(group: nil), archive: archive, requested: name, group: nil)
            let state = RestoreState(phase: .restoring, user: account.name, uid: account.uid, home: account.home.path,
                                     snapshot: snapshot.name, archive: archive)
            try lock.withLock {
                if let current, current.phase != .failed {
                    throw Failure(description: "A restore of \(current.user)'s home folder is under way or not finished yet.")
                }
                try RestoreService.preflight(state, size: snapshot.size)
                current = state
                secrets = request.secrets
                save()
            }
            log.notice("restoring \(archive, privacy: .public) from \(snapshot.name, privacy: .public) for uid \(account.uid)")
            reply(nil)
            let places = state.places
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                do {
                    try HomeRestore.restore(client, snapshot: snapshot.name, archive: archive, into: places) { output in
                        if let progress = RestoreService.progress(in: output) { update { $0.progress = progress } }
                    }
                    let notes = try HomeRestore.adapt(places.restored, to: account)
                    update { $0.phase = .waitingForLogout; $0.progress = 1; $0.notes = notes }
                    waitForLogout()
                } catch {
                    log.error("restore failed: \(String(describing: error), privacy: .public)")
                    update { $0.phase = .failed; $0.message = "\(error)" }
                }
            }
        } catch {
            reply("\(error)")
        }
    }

    public func status(reply: @escaping (Data?) -> Void) {
        let state = lock.withLock { current }
        reply(state.flatMap { try? JSONEncoder.iso8601.encode($0) })
    }

    public func finish(authorization: Data, reply: @escaping (String?) -> Void) {
        do {
            try RestoreService.check(authorization)
            let asking = NSXPCConnection.current()?.effectiveUserIdentifier
            try lock.withLock {
                switch current?.phase {
                case .restoring:
                    throw Failure(description: "The restore is still running.")
                case .waitingForLogout, .failed:
                    // Still in the root-only staging folder, so safe for root to delete.
                    if let current { HomeRestore.discard(current.places) }
                case .done:
                    guard let state = current else { break }
                    // The user can modify the aside folder, so root deletes nothing in it. Their
                    // app empties it as them; root only rmdirs it. Hence only that user may finish.
                    guard asking == state.uid else {
                        throw Failure(description: "This restore is \(state.user)'s. \(state.user) finishes it from their own account, "
                            + "where the home folder that was set aside is deleted as them.")
                    }
                    rmdir(state.aside)
                case nil:
                    break
                }
                forget()
            }
            reply(nil)
        } catch {
            reply("\(error)")
        }
    }

    public func secrets(reply: @escaping (Data?, String?) -> Void) {
        do {
            let asking = NSXPCConnection.current()?.effectiveUserIdentifier
            let handed = try lock.withLock { try RestoreService.handOver(secrets, of: current, to: asking) }
            reply(try JSONEncoder().encode(handed), nil)
        } catch {
            reply(nil, "\(error)")
        }
    }

    /// Returns the secrets only after the swap, and only to the restored home folder's user.
    static func handOver(_ secrets: RestoreSecrets?, of state: RestoreState?, to asking: uid_t?) throws -> RestoreSecrets {
        guard let state, state.phase == .done else { throw Failure(description: "No restored home folder is in place.") }
        guard asking == state.uid else { throw Failure(description: "This restore is \(state.user)'s.") }
        guard let secrets else {
            throw Failure(description: "The restore helper no longer has the token and the key: the Mac restarted after the restore.")
        }
        return secrets
    }

    // MARK: - The swap

    /// Waits for the user to log out, kills their remaining processes, then swaps the restored
    /// folder in. A login in between defers it to the next logout.
    private func waitForLogout() {
        while let state = lock.withLock({ current }), state.phase == .waitingForLogout {
            if !HomeRestore.isLoggedIn(state.user), HomeRestore.endBackgroundSession(uid: state.uid), !HomeRestore.isLoggedIn(state.user) {
                do {
                    try HomeRestore.swap(state.places)
                    log.notice("the restored home folder of uid \(state.uid) is in place")
                    update { $0.phase = .done }
                } catch {
                    log.error("swap failed: \(String(describing: error), privacy: .public)")
                    update { $0.phase = .failed; $0.message = "\(error)" }
                }
                return
            }
            sleep(2)
        }
    }

    /// After a reboot: a restore that was running died with the client and is discarded; one
    /// waiting for logout resumes waiting.
    private func resume() {
        guard let data = try? Data(contentsOf: RestoreService.stateFile),
              var state = try? JSONDecoder.iso8601.decode(RestoreState.self, from: data) else { return }
        if state.phase == .restoring {
            HomeRestore.discard(state.places)
            state.phase = .failed
            state.message = "The Mac restarted while the home folder was being restored. Start the restore again."
        } else if state.phase == .waitingForLogout, !exists(state.places.restored) {
            // A restored folder next to the home folder was writable by the user. Root must
            // neither swap it in nor delete it.
            let before = state.home + ".restored"
            state.phase = .failed
            state.message = exists(URL(fileURLWithPath: before))
                ? "This version does not finish a restore that an earlier one began. Have an administrator remove \(before) "
                    + "(sudo rm -rf in Terminal), then start the restore again."
                : "The restored folder is no longer there. Start the restore again."
        }
        lock.withLock { current = state; save() }
        if state.phase == .waitingForLogout { DispatchQueue.global().async { self.waitForLogout() } }
    }

    private func update(_ change: (inout RestoreState) -> Void) {
        lock.withLock {
            guard var state = current else { return }
            change(&state)
            current = state
            if state.phase == .failed { secrets = nil }
            save()
        }
    }

    /// With the lock held.
    private func save() {
        guard let current else { try? FileManager.default.removeItem(at: RestoreService.stateFile); return }
        let folder = RestoreService.stateFile.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? JSONEncoder.iso8601.encode(current).write(to: RestoreService.stateFile, options: .atomic)
    }

    /// With the lock held. Clears all restore state; the app unregisters the daemon next.
    /// The state folder is removed only if empty.
    private func forget() {
        current = nil
        secrets = nil
        try? FileManager.default.removeItem(at: RestoreService.stateFile)
        rmdir(RestoreService.stateFile.deletingLastPathComponent().path)
        RestoreService.removeRight()
    }

    // MARK: - Checks

    /// The user who sent the current XPC message.
    private func caller() throws -> HomeRestore.Account {
        guard let connection = NSXPCConnection.current() else { throw Failure(description: "No one asked.") }
        let uid = connection.effectiveUserIdentifier
        guard uid != 0, let entry = getpwuid(uid) else { throw Failure(description: "The home folder of root is not restored.") }
        return try HomeRestore.account(String(cString: entry.pointee.pw_name))
    }

    /// `HomeRestore.preflight` plus a Full Disk Access check (`restore-home` only finds that
    /// missing at the swap).
    static func preflight(_ state: RestoreState, size: Int64?) throws {
        // Without Full Disk Access even root can't read or move a home folder.
        guard opendir(state.home + "/Documents").map({ closedir($0); return true }) ?? (errno == ENOENT) else {
            throw Failure(description: "PBS Mackup needs Full Disk Access to put a home folder in place. Turn it on in System Settings, then restore again.")
        }
        try HomeRestore.preflight(state.places, size: size)
    }

    /// Parses the last "progress 22% (...)" in the client's output.
    static func progress(in output: Data) -> Double? {
        let text = String(decoding: output, as: UTF8.self)
        guard let found = text.range(of: "progress ", options: .backwards) else { return nil }
        let digits = text[found.upperBound...].prefix { $0.isASCII && $0.isNumber }
        guard text[found.upperBound...].dropFirst(digits.count).hasPrefix("%"), let percent = Double(digits) else { return nil }
        return percent / 100
    }

    // MARK: - Authorization

    /// Rule for `Identity.restoreRight`: admin authentication, valid for 5 minutes in the app's
    /// authorization (enough to go from listing backups to starting), not shared. The built-in
    /// `authenticate-admin` has timeout 0, so it would already be expired when the daemon,
    /// which can't prompt, checks it.
    static var rightDefinition: [String: Any] {
        ["class": "user", "group": "admin", "timeout": 300, "shared": false, "allow-root": false,
         "authenticate-user": true, "session-owner": false]
    }

    /// Writes `rightDefinition` to the authorization database unless the stored rule is exactly
    /// that; returns whether it is now. Any process may add a missing right with any rule
    /// (`config.add.` allows everyone), e.g. one that allows all without asking; only modifying
    /// an existing right needs root or an admin. The right doesn't exist between restores, so
    /// any rule found may have been planted, and the daemon trusts only its own.
    @discardableResult
    static func defineRight() -> Bool {
        if let stored = storedRight(), isOwnDefinition(stored) { return true }
        var reference: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &reference) == errAuthorizationSuccess, let reference else { return false }
        defer { AuthorizationFree(reference, []) }
        AuthorizationRightSet(reference, Identity.restoreRight, rightDefinition as CFDictionary, rightPrompt as CFString, nil, nil)
        return storedRight().map(isOwnDefinition) ?? false
    }

    static let rightPrompt = "PBS Mackup wants to restore your home folder from a backup."

    /// Removes `Identity.restoreRight` so nothing is left behind after uninstall. Removes any
    /// rule found; the daemon rewrites its own before checking the next message.
    static func removeRight() {
        guard storedRight() != nil else { return }
        var reference: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &reference) == errAuthorizationSuccess, let reference else { return }
        defer { AuthorizationFree(reference, []) }
        AuthorizationRightRemove(reference, Identity.restoreRight)
    }

    /// nil when the right doesn't exist.
    private static func storedRight() -> [String: Any]? {
        var stored: CFDictionary?
        guard AuthorizationRightGet(Identity.restoreRight, &stored) == errAuthorizationSuccess else { return nil }
        return stored as? [String: Any]
    }

    /// Keys the authorization database adds to a rule by itself. None of them grants access or
    /// is shown in the prompt.
    static let bookkeeping: Set<String> = ["created", "modified", "version", "comment", "identifier", "requirement", "tries"]

    /// Whether a stored rule is exactly what `defineRight` wrote: every `rightDefinition` entry,
    /// `rightPrompt` in every localization (a planted rule could show any text), and nothing
    /// else except `bookkeeping` and false flags. An extra key such as `entitled` or
    /// `mechanisms` could grant access without an admin.
    static func isOwnDefinition(_ stored: [String: Any]) -> Bool {
        let prompts = stored["default-prompt"] as? [String: String] ?? [:]
        return rightDefinition.allSatisfy { key, value in (stored[key] as? NSObject)?.isEqual(value) ?? false }
            && !prompts.isEmpty && prompts.values.allSatisfy { $0 == rightPrompt }
            && stored.allSatisfy { key, value in
                rightDefinition[key] != nil || key == "default-prompt" || bookkeeping.contains(key)
                    || (value as? NSNumber).map { $0 == false } == true
            }
    }

    public static let refused = "An administrator has to allow the restore."

    /// Throws unless the app's authorization (external form) holds the restore right under the
    /// daemon's own rule, which `defineRight` writes first if needed. Once written, only root or
    /// an admin can change it, so it still applies when the rights are copied. Non-interactive:
    /// the app already prompted.
    static func check(_ external: Data) throws {
        let refused = Failure(description: RestoreService.refused)
        guard external.count == MemoryLayout<AuthorizationExternalForm>.size else { throw refused }
        var form = AuthorizationExternalForm()
        _ = withUnsafeMutableBytes(of: &form) { external.copyBytes(to: $0) }
        var reference: AuthorizationRef?
        guard AuthorizationCreateFromExternalForm(&form, &reference) == errAuthorizationSuccess, let reference else { throw refused }
        defer { AuthorizationFree(reference, []) }
        guard defineRight(), RestoreAuthorization.copyRight(reference, interactive: false) else { throw refused }
    }
}

/// The app's side of the restore right. The external form is only valid while this object
/// lives, so the app keeps it for the whole restore.
public final class RestoreAuthorization: @unchecked Sendable {
    private let reference: AuthorizationRef
    /// Sent with each message to the daemon.
    public let externalForm: Data

    /// Prompts for admin authentication for `Identity.restoreRight`. Blocks while the prompt
    /// is up, so call it off the main thread. Throws if denied.
    public init() throws {
        var made: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &made) == errAuthorizationSuccess, let made else {
            throw Failure(description: "macOS could not ask for an administrator.")
        }
        guard RestoreAuthorization.copyRight(made, interactive: true) else {
            AuthorizationFree(made, [])
            throw Failure(description: "An administrator has to allow the restore.")
        }
        var form = AuthorizationExternalForm()
        guard AuthorizationMakeExternalForm(made, &form) == errAuthorizationSuccess else {
            AuthorizationFree(made, [])
            throw Failure(description: "macOS could not hand on the authorization.")
        }
        reference = made
        externalForm = withUnsafeBytes(of: form) { Data($0) }
    }

    deinit { AuthorizationFree(reference, [.destroyRights]) }

    static func copyRight(_ reference: AuthorizationRef, interactive: Bool) -> Bool {
        Identity.restoreRight.withCString { name in
            var item = AuthorizationItem(name: name, valueLength: 0, value: nil, flags: 0)
            return withUnsafeMutablePointer(to: &item) { items in
                var rights = AuthorizationRights(count: 1, items: items)
                let flags: AuthorizationFlags = interactive ? [.extendRights, .interactionAllowed] : [.extendRights]
                return AuthorizationCopyRights(reference, &rights, nil, flags, nil) == errAuthorizationSuccess
            }
        }
    }
}
