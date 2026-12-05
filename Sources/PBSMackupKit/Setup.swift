import CryptoKit
import Foundation
import os

/// The encryption key in the Keychain: create, import, export. Only the run tool calls these,
/// since it owns the Keychain items.
public enum KeyStore {
    public struct Status: Codable, Equatable {
        public let present: Bool
        public let fingerprint: String?
        public let created: String?
        /// The key wasn't stored by the app or the run tool. Runs refuse it; see `Seal`.
        public var foreign = false
    }

    public typealias Failure = PBSMackupKit.Failure

    private struct KeyFile: Decodable {
        /// Decodes any value; only presence matters.
        struct Anything: Decodable { init(from decoder: Decoder) throws {} }

        let data: String
        let fingerprint: String?
        let created: String?
        /// Passphrase KDF params; null if the key has no passphrase.
        let kdf: Anything?
        /// Passphrase hint, if any.
        let hint: String?
    }

    /// Parses a key file. Strips the BEGIN/END marker lines and surrounding text of a typed-in
    /// paper key.
    private static func keyFile(_ data: Data) throws -> (data: Data, file: KeyFile) {
        var data = data
        let text = String(decoding: data, as: UTF8.self)
        if let begin = text.range(of: "-----BEGIN PROXMOX BACKUP KEY-----"), let end = text.range(of: "-----END PROXMOX BACKUP KEY-----") {
            data = Data(text[begin.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        }
        guard let file = try? JSONDecoder().decode(KeyFile.self, from: data) else {
            throw Failure(description: "This is not an encryption key file.")
        }
        return (data, file)
    }

    /// Whether `data` is a passphrase-protected key file. False if it isn't a key file at all.
    public static func isLocked(_ data: Data) -> Bool {
        guard let file = try? keyFile(data).file else { return false }
        return file.kdf != nil
    }

    public static func status() throws -> Status {
        guard let stored = try Keychain.get(.encryptionKey), let key = try? JSONDecoder().decode(KeyFile.self, from: stored) else {
            return Status(present: false, fingerprint: nil, created: nil)
        }
        return Status(present: true, fingerprint: key.fingerprint, created: key.created, foreign: !Seal.holds(key: stored))
    }

    /// A path for exchanging a key file with the client (it only takes paths), inside a private
    /// folder removed when `body` returns. The folder is 0700 and, where the build supports it,
    /// also off-limits to the user's other processes (`Paths.guarded`). If the process is
    /// killed, the next run or the helper cleans it up; see `Scratch`.
    private static func withScratchFile<T>(_ body: (URL) throws -> T) throws -> T {
        try Paths.createFolders()
        let scratch = try Scratch(.key)
        defer { scratch.remove() }
        return try body(scratch.folder.appendingPathComponent("key"))
    }

    /// Creates a key with no passphrase; the Keychain protects it. Throws if a key exists, unless
    /// `replacing` (older backups then need the old key's recovery copy). Errors never include
    /// client output, which could contain key material. The client is code-sign checked before
    /// it runs, as in `Client.launch`, since it sees the key.
    public static func create(client: URL, replacing: Bool = false) throws -> Status {
        try create(client: client, replacing: replacing, signedAs: Client.requirement())
    }

    static func create(client: URL, replacing: Bool = false, signedAs requirement: SecRequirement?) throws -> Status {
        guard try replacing || !status().present else { throw Failure(description: "There is an encryption key already.") }
        try withScratchFile { file in
            let made = try Client.launch(client, ["key", "create", file.path, "--kdf", "none"], mergingErrors: true,
                                         signedAs: requirement).finish()
            guard made.status == 0, let key = try? Data(contentsOf: file) else {
                throw Failure(description: "The client could not create a key (exit status \(made.status)).")
            }
            try Keychain.set(.encryptionKey, key)
        }
        return try status()
    }

    /// Stores a key file, e.g. a recovery copy from another Mac. Rejects passphrase-protected
    /// keys, since unattended backups can't prompt; use `importKey(_:passphrase:client:)`.
    public static func importKey(_ data: Data) throws -> Status {
        let (data, file) = try keyFile(data)
        guard file.kdf == nil else {
            throw Failure(description: """
                This key file is locked with a passphrase, and a backup that runs by itself cannot ask for one. \
                Import it in Settings, which asks for the passphrase and stores the key without it \
                (or with pbs-mackup-run unlock-key).
                """)
        }
        try Keychain.set(.encryptionKey, data)
        return try status()
    }

    /// Removes the passphrase from a key file with the client, then stores it like `importKey`.
    /// - Both key files only exist in a private scratch folder (`withScratchFile`).
    /// - The passphrase goes to the client on its own fd, never in argv or env vars, and only
    ///   after the client's code signature is checked (`Client.launch`).
    /// - Errors never include client output.
    public static func importKey(_ data: Data, passphrase: String, client: URL) throws -> Status {
        try importKey(data, passphrase: passphrase, client: client, signedAs: Client.requirement())
    }

    static func importKey(_ data: Data, passphrase: String, client: URL, signedAs requirement: SecRequirement?) throws -> Status {
        let (data, file) = try keyFile(data)
        guard file.kdf != nil else { return try importKey(data) }
        // The client reads only the first line from the fd and rejects anything under 5 bytes.
        guard !passphrase.contains(where: \.isNewline) else { throw Failure(description: "A passphrase is one line.") }
        let wrong = "The passphrase is wrong." + (file.hint.map { " The key file's hint: \($0)" } ?? "")
        guard passphrase.utf8.count >= 5 else { throw Failure(description: wrong) }
        let unlocked: Data = try withScratchFile { path in
            let descriptor = open(path.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { throw Failure(description: "The key file could not be passed on: \(String(cString: strerror(errno))).") }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.close()

            // `key change-passphrase` requires a tty on stdin even when the old passphrase comes
            // from an fd. With `--kdf none` it doesn't prompt for a new one.
            let child = try Client.launch(client, ["key", "change-passphrase", path.path, "--kdf", "none"],
                                          adding: ["PBS_ENCRYPTION_PASSWORD_FD": "3"], input: [3: Data((passphrase + "\n").utf8)],
                                          mergingErrors: true, terminal: true, signedAs: requirement)
            // If it ever does prompt on the tty, nobody will answer; don't hang forever.
            DispatchQueue.global().asyncAfter(deadline: .now() + 120) { child.signal(SIGKILL) }
            let result = child.finish()
            guard result.status == 0 else {
                let said = String(decoding: result.output, as: UTF8.self)
                if said.contains("Unable to decrypt key") || said.contains("Passphrase is too short") { throw Failure(description: wrong) }
                if said.contains("wrong fingerprint") { throw Failure(description: "The key in this file does not have the fingerprint the file names.") }
                throw Failure(description: "The client could not unlock the key (exit status \(result.status)).")
            }
            guard let key = try? Data(contentsOf: path), let unlocked = try? keyFile(key).file, unlocked.kdf == nil else {
                throw Failure(description: "The client did not leave an unlocked key.")
            }
            return key
        }
        return try importKey(unlocked)
    }

    /// Writes the recovery copy (the key file), mode 0600 from creation. Written to a temp file
    /// next to `url` and renamed, so an existing file is replaced atomically.
    public static func export(to url: URL) throws {
        guard let key = try Keychain.get(.encryptionKey) else { throw Failure(description: "There is no encryption key yet.") }
        let scratch = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent)-\(UUID().uuidString)")
        do {
            let descriptor = open(scratch.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try file.write(contentsOf: key)
            try file.close()
            // Not replaceItemAt: it keeps the old file's metadata, including its permissions.
            guard rename(scratch.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            unlink(scratch.path)
            throw Failure(description: "The recovery file could not be written: \(error.localizedDescription)")
        }
    }

    /// Printable paper key, in the format of `proxmox-backup-client key paperkey`: the key file
    /// between BEGIN/END markers. Built here because the client's command needs `qrencode`.
    public static func paperKey(subject: String) throws -> String {
        guard let key = try Keychain.get(.encryptionKey), let status = try? status() else {
            throw Failure(description: "There is no encryption key yet.")
        }
        return """
            Encryption key for the backups of \(subject)
            Fingerprint: \(status.fingerprint ?? "unknown")
            Created: \(status.created ?? "unknown")

            Keep this page somewhere safe. Whoever has it can read the backups; without it or the
            key file nobody can. To use it, type everything from BEGIN to END into a file and
            import that file in the app's settings.

            -----BEGIN PROXMOX BACKUP KEY-----
            \(String(decoding: key, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            -----END PROXMOX BACKUP KEY-----
            """
    }
}

/// Fetches a server's TLS certificate, to show its fingerprint when the client won't trust it
/// on its own.
public enum ServerCertificate {
    public struct Info: Codable, Equatable, Sendable {
        /// SHA-256, formatted as the client and the PBS dashboard show it.
        public let fingerprint: String
        /// Whether the client trusts it without a pinned fingerprint.
        public let trusted: Bool
    }

    /// The only roots the client's OpenSSL sees (`Client` restricts it to this file). Roots
    /// added to the Keychain are not included.
    public static let roots = "/etc/ssl/cert.pem"

    /// Empty if the file can't be read.
    static func certificates(inPEMFile path: String) -> [SecCertificate] {
        guard let file = FileManager.default.contents(atPath: path) else { return [] }
        return String(decoding: file, as: UTF8.self).components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { block in
            guard let end = block.range(of: "-----END CERTIFICATE-----"),
                  let der = Data(base64Encoded: String(block[..<end.lowerBound]), options: .ignoreUnknownCharacters) else { return nil }
            return SecCertificateCreateWithData(nil, der as CFData)
        }
    }

    /// Whether the client will accept this chain. Mimics the client's OpenSSL: only roots from
    /// the file, the requested hostname, no fetching of missing intermediates. Plain macOS
    /// evaluation would also trust Keychain-added roots, which the client never sees; those
    /// need a pinned fingerprint. So does everything if the roots file can't be read.
    static func accepted(_ trust: SecTrust, roots: String = ServerCertificate.roots) -> Bool {
        let anchors = certificates(inPEMFile: roots)
        guard !anchors.isEmpty,
              SecTrustSetAnchorCertificates(trust, anchors as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    private final class Probe: NSObject, URLSessionDelegate {
        let info = OSAllocatedUnfairLock<Info?>(initialState: nil)
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if let trust = challenge.protectionSpace.serverTrust,
               let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first {
                let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
                let found = Info(fingerprint: digest.hex(separator: ":"), trusted: ServerCertificate.accepted(trust))
                info.withLock { $0 = found }
            }
            completionHandler(.cancelAuthenticationChallenge, nil)     // inspect only, never send a request
        }
    }

    /// Nil if the server can't be reached.
    public static func fetch(host: String, port: Int) async -> Info? {
        guard let url = URL(string: "https://\(host.contains(":") ? "[\(host)]" : host):\(port)/") else { return nil }
        let probe = Probe()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        let session = URLSession(configuration: configuration, delegate: probe, delegateQueue: nil)
        _ = try? await session.data(from: url)
        session.invalidateAndCancel()
        return probe.info.withLock { $0 }
    }
}

public enum FullDiskAccess {
    /// Whether this process has Full Disk Access (also needed to mount APFS snapshots).
    /// Probes the TCC databases, which only open with FDA. The system one always exists; the
    /// per-user one is gone on newer macOS (e.g. 27).
    public static var granted: Bool {
        let databases = ["/Library/Application Support/com.apple.TCC/TCC.db",
                         Paths.home.appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db").path]
        for database in databases {
            let file = open(database, O_RDONLY)
            if file >= 0 {
                close(file)
                return true
            }
        }
        return false
    }
}
