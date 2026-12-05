import Foundation
import Security

/// Storage for the API token secret and the encryption key. They live only in the Keychain.
///
/// A run tool built with a provisioning profile (see `Scripts/bundle.sh`) uses the data
/// protection keychain, in an access group prefixed with our Team ID. Only processes whose
/// profile grants that group can read, add, replace or delete the items: no other developer's
/// code, and of ours only the run tool (not the app, not the client).
///
/// Other builds use the login keychain, as 0.2-0.5 did. It grants access by signing identifier
/// and team (not version), and lets any process delete an item and plant its own. The first
/// profiled run tool migrates items out of it (`get`), so older run tools find nothing there.
/// Items from before 0.2 (stored under the bundle ID as service) are not migrated.
public enum Keychain {
    public enum Item: String, CaseIterable, Sendable {
        case token
        case encryptionKey = "encryption-key"
    }
    public static var service: String { Identity.toolIdentifier }

    public struct Failure: Error, CustomStringConvertible {
        public let status: OSStatus
        /// Set when an existing item (likely another process's) couldn't be replaced.
        var held: Item? = nil
        public var description: String {
            let said = (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
            guard let held else { return said }
            return "Another program holds a Keychain item named \(Keychain.service) (account \(held.rawValue)) and could read "
                + "what is stored in it, so nothing was stored (\(said)). Delete that item in Keychain Access, then try again."
        }
    }

    enum Place: Equatable {
        case login
        /// Data protection keychain, in this access group.
        case guarded(group: String)
    }

    /// Data protection keychain if the process has the `<team>.<bundleID>` access group, else
    /// login. `groups` is the process's actual `keychain-access-groups` entitlement as reported
    /// by macOS, which enforces it; we don't infer anything from the install location.
    static func place(groups: [String]?, team: String?, bundleID: String) -> Place {
        guard let team, let groups, groups.contains("\(team).\(bundleID)") else { return .login }
        return .guarded(group: "\(team).\(bundleID)")
    }

    static let place: Place = {
        let groups = SecTaskCreateFromSelf(nil).flatMap {
            SecTaskCopyValueForEntitlement($0, "keychain-access-groups" as CFString, nil) as? [String]
        }
        return place(groups: groups, team: Identity.team, bundleID: Identity.bundleID)
    }()

    private static func query(_ item: Item, in place: Place) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: item.rawValue]
        switch place {
        case .login:
            // Must be explicit: with an access group entitlement, omitting it searches both
            // keychains and could find or delete the item in the other one.
            query[kSecUseDataProtectionKeychain as String] = false
        case .guarded(let group):
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecAttrAccessGroup as String] = group
        }
        return query
    }

    /// In the data protection keychain, items are this-device-only and readable while the Mac
    /// is locked, since backups run then too. The login keychain has no such option.
    private static func store(_ item: Item, in place: Place) -> Store {
        Store(
            delete: { place == .login ? removeFromLogin(item) : SecItemDelete(query(item, in: place) as CFDictionary) },
            add: { value in
                var add = query(item, in: place)
                add[kSecValueData as String] = value
                if place != .login { add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly }
                return SecItemAdd(add as CFDictionary, nil)
            },
            read: { try read(query(item, in: place)) })
    }

    /// Legacy login-keychain item, for a run tool that now stores elsewhere. Accessed with
    /// prompts disabled: our own items need no prompt, and an item planted by another process
    /// (which would prompt) is treated as absent.
    private static func left(_ item: Item) -> Store {
        let login = store(item, in: .login)
        return Store(
            delete: { Legacy.unasked.withoutQuestions { login.delete() } },
            add: login.add,
            read: { try Legacy.unasked.withoutQuestions { try login.read() } })
    }

    /// With `PBS_MACKUP_HOME` set (tests only; honored only by dev builds), secrets are plain
    /// files under it so tests never touch the real Keychain.
    private static func testFile(_ item: Item) -> URL? {
        Paths.override?.appendingPathComponent("secrets/\(item.rawValue)")
    }

    /// Also records the encryption key in the seal.
    public static func set(_ item: Item, _ value: Data) throws {
        if let file = testFile(item) {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try value.write(to: file)
        } else if place == .login {
            try replace(item, with: value, in: store(item, in: .login))
        } else {
            // No other developer's process can hold an item here, so report the plain
            // Keychain error.
            do { try replace(item, with: value, in: store(item, in: place)) } catch let failure as Failure {
                throw Failure(status: failure.status)
            }
            // Clean up the legacy login-keychain copy.
            _ = left(item).delete()
        }
        if item == .encryptionKey { try Seal.set(key: value) }
    }

    /// One Keychain item's operations, injectable for tests of `replace` and `get`.
    struct Store {
        let delete: () -> OSStatus
        let add: (Data) -> OSStatus
        /// Nil when the item does not exist.
        var read: () throws -> Data? = { nil }
    }

    /// Deletes and re-adds the item; never updates in place. The process that created an item
    /// keeps read access and any process may write to it, so updating an item planted by
    /// another process would leak the secret to it. Re-adding makes the item ours alone. If a
    /// foreign item can't be deleted, nothing is stored and the error says what to do. The old
    /// item isn't read first, since that would trigger a macOS access prompt.
    static func replace(_ item: Item, with value: Data, in store: Store) throws {
        let removed = store.delete()
        guard removed == errSecSuccess || removed == errSecItemNotFound else { throw Failure(status: removed, held: item) }
        let added = store.add(value)
        // A duplicate right after the delete means another process re-planted it.
        guard added == errSecSuccess else { throw Failure(status: added, held: added == errSecDuplicateItem ? item : nil) }
    }

    /// Nil when the item does not exist.
    public static func get(_ item: Item) throws -> Data? {
        if let file = testFile(item) { return try? Data(contentsOf: file) }
        guard place != .login else { return try store(item, in: .login).read() }
        return try get(item, in: store(item, in: place), before: left(item), holds: Seal.holds(key:))
    }

    /// Reads from `store`, migrating from `before` (the legacy login keychain) while `store` is
    /// empty, then deleting the legacy copy so older run tools find nothing. Once `store` has
    /// the item, `before` is only deleted, never read.
    ///
    /// Any process can plant a login-keychain item, so migration is guarded:
    /// - The key is migrated only if the seal matches (`holds`). Otherwise it's returned but
    ///   left in place; `Client` and `Setup` then report it as foreign and the user imports the
    ///   recovery copy, which `set` stores in the new place.
    /// - The token has no seal and is migrated as is. A planted token only makes the server
    ///   reject backups (the user is told), and the server is the one from the sealed config.
    static func get(_ item: Item, in store: Store, before: Store, holds: (Data) -> Bool) throws -> Data? {
        if let value = try store.read() {
            // Retry a legacy delete that failed on an earlier run.
            _ = before.delete()
            return value
        }
        // Unreadable without a prompt means it isn't ours.
        guard let left = try? before.read() else { return nil }
        guard item != .encryptionKey || holds(left) else { return left }
        // Delete the legacy copy only after storing succeeded; on failure, use it anyway and
        // retry next time.
        guard (try? replace(item, with: left, in: store)) != nil else { return left }
        _ = before.delete()
        return left
    }

    /// Finds the item by ref and deletes that. `SecItemDelete` by query fails with
    /// `errSecInvalidOwnerEdit` for items created by another build of this tool, i.e. after
    /// every update.
    private static func removeFromLogin(_ item: Item) -> OSStatus {
        var find = query(item, in: .login)
        find[kSecReturnRef as String] = true
        find[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &found)
        guard status == errSecSuccess, let found else { return status == errSecSuccess ? errSecItemNotFound : status }
        return Legacy.unasked.remove(found)
    }

    private static func read(_ query: [String: Any]) throws -> Data? {
        var find = query
        find[kSecReturnData as String] = true
        find[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(find as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return result as? Data
    }

    /// Login-keychain calls that need deprecated APIs with no replacement. Called through a
    /// protocol to keep the build free of deprecation warnings.
    private protocol Unasked: Sendable {
        func withoutQuestions<T>(_ work: () throws -> T) rethrows -> T
        func remove(_ found: CFTypeRef) -> OSStatus
    }

    private struct Legacy: Unasked {
        static let unasked: Unasked = Legacy()
        private static let lock = NSLock()

        /// Runs `work` with keychain prompts disabled; anything that would prompt fails instead.
        /// The setting is process-wide, hence the lock.
        @available(macOS, deprecated: 10.10)
        func withoutQuestions<T>(_ work: () throws -> T) rethrows -> T {
            Legacy.lock.lock()
            defer { Legacy.lock.unlock() }
            var allowed: DarwinBoolean = true
            SecKeychainGetUserInteractionAllowed(&allowed)
            SecKeychainSetUserInteractionAllowed(false)
            defer { SecKeychainSetUserInteractionAllowed(allowed.boolValue) }
            return try work()
        }

        @available(macOS, deprecated: 10.10)
        func remove(_ found: CFTypeRef) -> OSStatus {
            guard CFGetTypeID(found) == SecKeychainItemGetTypeID() else { return errSecItemNotFound }
            return SecKeychainItemDelete(found as! SecKeychainItem)
        }
    }
}
