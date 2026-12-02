import Foundation
import Testing
@testable import PBSMackupKit

// Setup: the key and its recovery copies, the server certificate, which folders can be added,
// and the run tool commands for these. No real client, server or Keychain needed.

private let plainKey = Data(#"{"kdf":null,"created":"2026-01-02T03:04:05+01:00","data":"bm90IGEgcmVhbCBrZXk=","fingerprint":"aa:bb:cc"}"#.utf8)
/// Passphrase-protected, as written by `proxmox-backup-client key create --kdf scrypt`.
private let lockedKey = Data(#"{"kdf":{"Scrypt":{"n":65536,"r":8,"p":1,"salt":"c2FsdA=="}},"created":"2026-01-02T03:04:05+01:00","data":"bm90IGEgcmVhbCBrZXk=","fingerprint":"aa:bb:cc"}"#.utf8)

/// Real keys from `proxmox-backup-client key create <file> --kdf scrypt` / `--kdf pbkdf2`,
/// passphrase “correct horse”, with their fingerprints.
private let realLockedKeys = [
    (Data(#"{"kdf":{"Scrypt":{"n":65536,"r":8,"p":1,"salt":"b86TUKqKNDQojwtkQH8zwqdwIzq4uqNzE2C9i77ywK4="}},"created":"2026-11-14T01:47:34+01:00","modified":"2026-11-14T01:47:34+01:00","data":"SU4/LxXv/Vu6/OV5JgcCyTSs/eIMF2P24eZ3iI1HX3GlxiUkqDnANrcreIUBXGhYHmKRewgMZEZu3BOwpOb2hA==","fingerprint":"f4:a4:79:02:4d:4b:ae:c8:7e:5e:a3:f9:86:cf:e1:22:f4:f1:cd:eb:09:2c:81:80:de:eb:72:27:8e:92:cb:61"}"#.utf8),
     "f4:a4:79:02:4d:4b:ae:c8:7e:5e:a3:f9:86:cf:e1:22:f4:f1:cd:eb:09:2c:81:80:de:eb:72:27:8e:92:cb:61"),
    (Data(#"{"kdf":{"PBKDF2":{"iter":65535,"salt":"Rwp8++mRZpty2n7XJiRpQ8IbfDmNhtSFaPIX7hngEf8="}},"created":"2026-11-14T01:47:34+01:00","modified":"2026-11-14T01:47:34+01:00","data":"bI8dwo+UIKAR3T5PLgEBIGIMJ7obVLeQnrhqgWESlYlVcd3UyJRpK9zoUiLglHDMkugMF9XXQPPhJTbKnMgPug==","fingerprint":"6c:c0:88:63:f9:79:9e:e3:4e:7f:0c:ca:28:63:db:39:bd:9b:a9:74:32:41:49:c1:62:90:bc:16:d7:bd:8f:c3"}"#.utf8),
     "6c:c0:88:63:f9:79:9e:e3:4e:7f:0c:ca:28:63:db:39:bd:9b:a9:74:32:41:49:c1:62:90:bc:16:d7:bd:8f:c3"),
]

/// Stub for `key change-passphrase <file> --kdf none`. Records argv, env and the folder's mode,
/// requires a tty on stdin like the real client, and accepts “correct horse” from the fd in
/// PBS_ENCRYPTION_PASSWORD_FD.
private let unlockingClient = """
    #!/bin/sh
    noted="$(/usr/bin/dirname "$0")"
    printf '%s\\n' "$@" > "$noted/client-arguments"
    env > "$noted/client-environment"
    /usr/bin/stat -f %Lp "$(/usr/bin/dirname "$3")" > "$noted/client-folder"
    [ -t 0 ] || { echo "Error: unable to change passphrase - no tty" >&2; exit 255; }
    [ "$1 $2 $4 $5" = "key change-passphrase --kdf none" ] || exit 2
    read -r passphrase <&"$PBS_ENCRYPTION_PASSWORD_FD"
    if [ "$passphrase" != "correct horse" ]; then
        echo "Error: Unable to decrypt key (wrong password?) - error:1C800066:Provider routines::cipher operation failed" >&2
        exit 255
    fi
    umask 077
    printf '%s' '\(String(decoding: plainKey, as: UTF8.self))' > "$3"

    """

private func unlockingClient(in home: URL) throws -> URL {
    let client = home.appendingPathComponent("proxmox-backup-client")
    try Data(unlockingClient.utf8).write(to: client)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: client.path)
    return client
}

/// Runs `body` with PBS_MACKUP_HOME set to a temp folder: the key is a file, not a Keychain item.
private func withPrivateHome(_ body: (URL) throws -> Void) throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-setup-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    setenv("PBS_MACKUP_HOME", home.path, 1)
    defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
    try body(home)
}

/// Runs the debug build of pbs-mackup-run in a private home. Must be the debug build: only it keeps
/// secrets under PBS_MACKUP_HOME and skips the Touch ID confirmation.
private func runTool(_ arguments: [String], home: URL, input: Data = Data(),
                     environment: [String: String] = [:]) throws -> (status: Int32, output: String, errors: String) {
    let process = Process(), output = Pipe(), errors = Pipe(), standardInput = Pipe()
    process.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build/debug/pbs-mackup-run")
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(["PBS_MACKUP_HOME": home.path]) { $1 }.merging(environment) { $1 }
    process.standardOutput = output
    process.standardError = errors
    process.standardInput = standardInput
    try process.run()
    standardInput.fileHandleForWriting.write(input)
    try standardInput.fileHandleForWriting.close()
    let printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let complaints = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return (process.terminationStatus, printed, complaints)
}

private func mode(of file: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
}

@Test func archiveNamesAreWhatTheClientTakes() {
    // The client allows letters, digits, - and _ before ".pxar", and parses a leading - as a flag.
    #expect(Config.archiveName(for: "/Users/me/-x") == "_x.pxar")
    #expect(Config.archiveName(for: "/Users/me/.ssh") == "_ssh.pxar")
    #expect(Config.archiveName(for: "/Users/me/Photos Library.photoslibrary") == "Photos_Library_photoslibrary.pxar")
    #expect(Config.archiveName(for: "/Users/me/a-b_c") == "a-b_c.pxar")
    #expect(Config.archiveName(for: "/Users/me/Fotos été") == "Fotos__t_.pxar")
}

@Test func aFolderThatARunCouldNotReadIsNotAdded() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-folders-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    func path(_ name: String) -> String { root.appendingPathComponent(name).path }
    for folder in ["one/Downloads", "two/Downloads", "three/downloads", "two/Fotos é", "two/Fotos ü"] {
        try FileManager.default.createDirectory(atPath: path(folder), withIntermediateDirectories: true)
    }
    try Data("x".utf8).write(to: root.appendingPathComponent("note.txt"))
    try FileManager.default.createSymbolicLink(atPath: path("link"), withDestinationPath: path("one/Downloads"))

    #expect(Config.objection(toAdding: path("one/Downloads"), to: []) == nil)
    #expect(Config.objection(toAdding: path("two/Fotos é"), to: [path("one/Downloads")]) == nil)
    // Same folder name means same archive name, which the client rejects.
    #expect(Config.objection(toAdding: path("two/Downloads"), to: [path("one/Downloads")])?.contains("same name") == true)
    #expect(Config.objection(toAdding: path("two/Fotos ü"), to: [path("two/Fotos é")])?.contains("same name") == true)
    #expect(Config.objection(toAdding: path("three/downloads"), to: [path("one/Downloads")])?.contains("same name") == true)
    // The archive is named after the symlink's target.
    #expect(Config.objection(toAdding: path("link"), to: [path("two/Downloads")])?.contains("same name") == true)
    #expect(Config.objection(toAdding: path("link"), to: [path("one/Downloads")])?.contains("already in the list") == true)
    #expect(Config.objection(toAdding: path("note.txt"), to: [])?.contains("not a folder") == true)
    #expect(Config.objection(toAdding: path("missing"), to: [])?.contains("not a folder") == true)
    // /dev is a folder, but not on the snapshotted volume.
    #expect(Config.objection(toAdding: "/dev", to: [])?.contains("another disk") == true)
}

@Test func aCertificateIsTrustedOnlyThroughTheRootsTheClientHas() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-roots-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func path(_ name: String) -> String { folder.appendingPathComponent(name).path }
    try Data("""
        [req]
        distinguished_name = name
        [name]
        [root]
        basicConstraints = critical,CA:TRUE
        keyUsage = critical,keyCertSign
        [server]
        basicConstraints = CA:FALSE
        subjectAltName = DNS:pbs.test
        extendedKeyUsage = serverAuth
        """.utf8).write(to: folder.appendingPathComponent("openssl.cnf"))
    // A private root CA, as on a home server, and a cert for pbs.test signed by it.
    for arguments in [
        ["req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "30", "-config", path("openssl.cnf"),
         "-extensions", "root", "-subj", "/CN=pbs-mackup test root", "-keyout", path("root.key"), "-out", path("root.pem")],
        ["req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", path("openssl.cnf"), "-subj", "/CN=pbs.test",
         "-keyout", path("server.key"), "-out", path("server.csr")],
        ["x509", "-req", "-sha256", "-days", "30", "-in", path("server.csr"), "-CA", path("root.pem"), "-CAkey", path("root.key"),
         "-CAcreateserial", "-extfile", path("openssl.cnf"), "-extensions", "server", "-out", path("server.pem")],
    ] {
        let made = tool("/usr/bin/openssl", arguments)
        try #require(made.status == 0, "\(made.output)")
    }
    let server = try #require(ServerCertificate.certificates(inPEMFile: path("server.pem")).first)
    func trust(for host: String) throws -> SecTrust {
        var trust: SecTrust?
        #expect(SecTrustCreateWithCertificates(server, SecPolicyCreateSSL(true, host as CFString), &trust) == errSecSuccess)
        return try #require(trust)
    }

    #expect(ServerCertificate.accepted(try trust(for: "pbs.test"), roots: path("root.pem")))       // root known to the client,
    #expect(!ServerCertificate.accepted(try trust(for: "other.test"), roots: path("root.pem")))    // but wrong hostname
    // Not trusted via the macOS system roots alone (all the client gets), nor with no roots file.
    #expect(ServerCertificate.certificates(inPEMFile: ServerCertificate.roots).count > 50)
    #expect(!ServerCertificate.accepted(try trust(for: "pbs.test")))
    #expect(!ServerCertificate.accepted(try trust(for: "pbs.test"), roots: path("missing.pem")))
}

extension PrivateHomeTests {
@Test func aKeyLockedWithAPassphraseIsNotTaken() throws {
    try withPrivateHome { _ in
        #expect(KeyStore.isLocked(lockedKey) && !KeyStore.isLocked(plainKey) && !KeyStore.isLocked(Data("not a key".utf8)))
        let refusal = #expect(throws: KeyStore.Failure.self) { try KeyStore.importKey(lockedKey) }
        // The message points to where such a key can be imported.
        #expect(refusal?.description.contains("asks for the passphrase") == true)
        let stored = try KeyStore.status()
        #expect(!stored.present)
        #expect(try KeyStore.importKey(plainKey).fingerprint == "aa:bb:cc")
        // A key file without a `kdf` field.
        #expect(try KeyStore.importKey(Data(#"{"data":"bm90IGEgcmVhbCBrZXk=","fingerprint":"dd:ee:ff"}"#.utf8)).fingerprint == "dd:ee:ff")
    }
}

@Test func theRecoveryFileReplacesAnOlderOneAndIsTheOwnersAlone() throws {
    try withPrivateHome { home in
        _ = try KeyStore.importKey(plainKey)
        let folder = home.appendingPathComponent("stick")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent("recovery.json")
        try Data("an older copy".utf8).write(to: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path)

        try KeyStore.export(to: copy)
        #expect(try Data(contentsOf: copy) == plainKey)
        #expect(try mode(of: copy) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["recovery.json"])   // no temp file left

        // A failed write leaves nothing behind either.
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("taken/by a folder"), withIntermediateDirectories: true)
        #expect(throws: KeyStore.Failure.self) { try KeyStore.export(to: folder.appendingPathComponent("taken")) }
        #expect(throws: KeyStore.Failure.self) { try KeyStore.export(to: folder.appendingPathComponent("missing/recovery.json")) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["recovery.json", "taken"])
    }
}

@Test func aNewKeyPassesThroughAFolderOnlyTheOwnerCanEnter() throws {
    try withPrivateHome { home in
        // Stub for `key create <file> --kdf none`: records the folder's mode, then writes a key.
        let client = home.appendingPathComponent("proxmox-backup-client")
        try Data("""
            #!/bin/sh
            /usr/bin/stat -f %Lp "$(/usr/bin/dirname "$3")" > "$0.folder"
            umask 077
            printf '%s' '\(String(decoding: plainKey, as: UTF8.self))' > "$3"

            """.utf8).write(to: client)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: client.path)

        #expect(try KeyStore.create(client: client).fingerprint == "aa:bb:cc")
        #expect(try String(contentsOfFile: client.path + ".folder", encoding: .utf8) == "700\n")
        #expect(try Keychain.get(.encryptionKey) == plainKey)
        #expect(try FileManager.default.contentsOfDirectory(atPath: Paths.cache.path).filter { $0.hasPrefix("key-") } == [])
        #expect(throws: KeyStore.Failure.self) { try KeyStore.create(client: client) }       // a key exists already
        #expect(try KeyStore.create(client: client, replacing: true).present)
    }
}

@Test func aKeyLockedWithAPassphraseIsStoredWithoutIt() throws {
    try withPrivateHome { home in
        let client = try unlockingClient(in: home)
        func noted(_ what: String) -> String { (try? String(contentsOf: home.appendingPathComponent("client-\(what)"), encoding: .utf8)) ?? "" }
        func leftOver() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: Paths.guarded.path).filter { $0.hasPrefix("key-") }
        }

        // Wrong passphrase: nothing stored; the error includes the key file's hint.
        let wrong = #expect(throws: KeyStore.Failure.self) { try KeyStore.importKey(lockedKey, passphrase: "wrong horse", client: client) }
        #expect(wrong?.description == "The passphrase is wrong.")
        #expect(try !KeyStore.status().present)
        let hinted = Data(String(decoding: lockedKey, as: UTF8.self).replacingOccurrences(of: "}},", with: #"}},"hint":"the stable","#).utf8)
        let hint = #expect(throws: KeyStore.Failure.self) { try KeyStore.importKey(hinted, passphrase: "wrong horse", client: client) }
        #expect(hint?.description == "The passphrase is wrong. The key file's hint: the stable")
        // Passphrases the client would reject are refused before it starts.
        try FileManager.default.removeItem(at: home.appendingPathComponent("client-arguments"))
        #expect(throws: KeyStore.Failure.self) { try KeyStore.importKey(lockedKey, passphrase: "four", client: client) }
        #expect(throws: KeyStore.Failure.self) { try KeyStore.importKey(lockedKey, passphrase: "correct\nhorse", client: client) }
        #expect(noted("arguments").isEmpty)

        // Correct passphrase: stores the unlocked key, same as importing it directly.
        #expect(try KeyStore.importKey(lockedKey, passphrase: "correct horse", client: client).fingerprint == "aa:bb:cc")
        #expect(try Keychain.get(.encryptionKey) == plainKey)
        #expect(try KeyStore.status().foreign == false)
        // Passphrase never in argv or env; the key went through a 0700 temp folder, now removed.
        #expect(!noted("arguments").isEmpty && !noted("arguments").contains("horse"))
        #expect(!noted("environment").isEmpty && !noted("environment").contains("horse"))
        #expect(noted("environment").contains("PBS_ENCRYPTION_PASSWORD_FD=3\n"))
        #expect(noted("folder") == "700\n")
        #expect(try leftOver() == [])

        // A paper key with its BEGIN/END markers and surrounding text; and an unprotected key,
        // where the passphrase is ignored.
        try Keychain.set(.encryptionKey, Data("another key".utf8))
        let paper = "Encryption key\n\n-----BEGIN PROXMOX BACKUP KEY-----\n\(String(decoding: lockedKey, as: UTF8.self))\n-----END PROXMOX BACKUP KEY-----\n"
        #expect(KeyStore.isLocked(Data(paper.utf8)))
        #expect(try KeyStore.importKey(Data(paper.utf8), passphrase: "correct horse", client: client).fingerprint == "aa:bb:cc")
        #expect(try Keychain.get(.encryptionKey) == plainKey)
        let plain = Data(#"{"kdf":null,"data":"bm90IGEgcmVhbCBrZXk=","fingerprint":"dd:ee:ff"}"#.utf8)
        #expect(try KeyStore.importKey(plain, passphrase: "not asked", client: client).fingerprint == "dd:ee:ff")
        #expect(try leftOver() == [])
    }
}

/// Checks `KeyStore.importKey(_:passphrase:client:)` against the real client's
/// `key change-passphrase`. Runs only when PBS_MACKUP_CLIENT points to one.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"].map(FileManager.default.isExecutableFile) == true))
func theRealClientTakesThePassphraseOffAKey() throws {
    let client = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["PBS_MACKUP_CLIENT"]))
    try withPrivateHome { _ in
        for (locked, fingerprint) in realLockedKeys {
            try Keychain.set(.encryptionKey, plainKey)
            let wrong = #expect(throws: KeyStore.Failure.self) { try KeyStore.importKey(locked, passphrase: "wrong horse", client: client) }
            #expect(wrong?.description == "The passphrase is wrong.")
            #expect(try Keychain.get(.encryptionKey) == plainKey)       // existing key kept
            #expect(try KeyStore.importKey(locked, passphrase: "correct horse", client: client).fingerprint == fingerprint)
            struct Unlocked: Decodable { let kdf: String?, data: String, created: String }
            let stored = try JSONDecoder().decode(Unlocked.self, from: try #require(try Keychain.get(.encryptionKey)))
            #expect(stored.kdf == nil && Data(base64Encoded: stored.data)?.count == 32)
            #expect(stored.created == "2026-11-14T01:47:34+01:00")      // creation date preserved
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: Paths.guarded.path).filter { $0.hasPrefix("key-") } == [])
    }
}

@Test func theRunToolTakesItsCommandsFromOneList() throws {
    try withPrivateHome { home in
        let unknown = try runTool(["no-such-command"], home: home)
        #expect(unknown.status == 64)
        for line in ["pbs-mackup-run --manual\n", "pbs-mackup-run export-key <file>\n", "pbs-mackup-run certificate <host> <port>\n"] {
            #expect(unknown.output.contains(line), "missing \(line)")
        }
        // Missing arguments: print usage for that command only.
        let short = try runTool(["export-key"], home: home)
        #expect(short.status == 64)
        #expect(short.output.contains("pbs-mackup-run export-key <file>\n") && !short.output.contains("paper-key"))
        #expect(try runTool(["restore", "snapshot", "archive"], home: home).status == Runner.Exit.notConfigured.rawValue)

        // Without a config a run stops immediately; other commands don't need one.
        for run in [[], ["--manual"], ["--full"], ["snapshots"]] {
            let stopped = try runTool(run, home: home)
            #expect(stopped.status == Runner.Exit.notConfigured.rawValue)
            #expect(stopped.output.contains("no usable configuration"))
        }
        #expect(try runTool(["status"], home: home).output == "no run yet\n")
        let status = try runTool(["setup-status"], home: home)
        #expect(status.status == 0)
        #expect(status.output.contains(#""configured":false"#) && status.output.contains(#""present":false"#))
    }
}

@Test func theRunToolStoresAKeyAndHandsOutItsRecoveryCopies() throws {
    try withPrivateHome { home in
        let locked = try runTool(["set-key"], home: home, input: lockedKey)
        #expect(locked.status == 1)
        #expect(locked.errors.contains("locked with a passphrase"))
        // `unlock-key` accepts it with its passphrase and reports a wrong one.
        let client = try unlockingClient(in: home)
        func unlock(_ passphrase: String) throws -> (status: Int32, output: String, errors: String) {
            let input = try JSONEncoder().encode(["key": String(decoding: lockedKey, as: UTF8.self), "passphrase": passphrase])
            return try runTool(["unlock-key"], home: home, input: input, environment: ["PBS_MACKUP_CLIENT": client.path])
        }
        #expect(try unlock("wrong horse").errors == "The passphrase is wrong.\n")
        #expect(try runTool(["unlock-key"], home: home, input: lockedKey).errors.contains(#"{"key":"…","passphrase":"…"}"#))
        #expect(try unlock("correct horse").output.contains(#""fingerprint":"aa:bb:cc""#))
        #expect(try Keychain.get(.encryptionKey) == plainKey)
        #expect(try runTool(["set-key"], home: home, input: plainKey).output.contains(#""fingerprint":"aa:bb:cc""#))

        let copy = home.appendingPathComponent("recovery.json")
        #expect(try runTool(["export-key", copy.path], home: home).status == 0)
        #expect(try Data(contentsOf: copy) == plainKey)
        #expect(try mode(of: copy) == 0o600)
        let paper = try runTool(["paper-key"], home: home)
        #expect(paper.status == 0)
        #expect(paper.output.contains("-----BEGIN PROXMOX BACKUP KEY-----"))
    }
}
}
