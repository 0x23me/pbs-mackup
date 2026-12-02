import Foundation
import Testing
@testable import PBSMackupKit

// `accept` (used by the settings window to test the connection) stores the config and token only
// after the server accepts them. A script fakes client and server; no real client, server or
// Keychain needed.

/// Records the token it reads from fd 3 and accepts tokens starting with `right`.
private let script = #"""
    #!/bin/sh
    token="$(cat <&3)"
    printf '%s' "$token" > "$PBS_MACKUP_HOME/client-token"
    case "$token" in
        right*) echo "[]" ;;
        *) echo "Error: permission check failed" >&2; exit 255 ;;
    esac
    """#

/// Runs the debug build of pbs-mackup-run in a private home. Must be the debug build: only it keeps
/// secrets under PBS_MACKUP_HOME and runs the client named in the config.
private func runTool(_ arguments: [String], home: URL, input: Data) throws -> (status: Int32, output: String, errors: String) {
    let process = Process(), output = Pipe(), errors = Pipe(), standardInput = Pipe()
    process.executableURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build/debug/pbs-mackup-run")
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(["PBS_MACKUP_HOME": home.path]) { $1 }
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

extension PrivateHomeTests {
@Test func theRunToolStoresSettingsOnlyOnceTheServerAcceptedThem() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-settings-\(UUID().uuidString)")
    let client = home.appendingPathComponent("bin/proxmox-backup-client")
    try FileManager.default.createDirectory(at: client.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(script.utf8).write(to: client)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: client.path)
    setenv("PBS_MACKUP_HOME", home.path, 1)         // for Keychain and Config in this process
    defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
    // Nothing listens on port 1, in case the real client is ever started.
    let config = Config(repository: "test@pbs!mac@127.0.0.1:1:store", namespace: "test", backupID: "test-mac",
                        sources: ["/Users/me/Documents"], excludes: ["*.tmp"], clientPath: client.path)
    /// Token the stub last received; nil if it never ran.
    var tried: String? { try? String(contentsOf: home.appendingPathComponent("client-token"), encoding: .utf8) }
    /// Sends settings like the app: the config, plus the token if one was entered.
    func accept(_ config: Config, token: String? = nil) throws -> (status: Int32, output: String, errors: String) {
        let config = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        let token = token.map { #","token":"\#($0)""# } ?? ""
        return try runTool(["accept"], home: home, input: Data(#"{"config":\#(config)\#(token)}"#.utf8))
    }

    // Malformed input: error, client never started.
    for nonsense in ["", "not json", #"{"token":"right-token"}"#, #"{"config":{"repository":"x"},"token":"right-token"}"#] {
        let refused = try runTool(["accept"], home: home, input: Data(nonsense.utf8))
        #expect(refused.status == 1, "\(nonsense)")
        #expect(refused.errors.contains(#"Standard input should be {"config":{…},"token":"…"}"#), "\(refused.errors)")
    }
    #expect(tried == nil)
    #expect(try Keychain.get(.token) == nil)
    #expect((try? Config.load()) == nil)

    // Rejected token, or no token and none stored: nothing is saved.
    let wrong = try accept(config, token: "wrong-token")
    #expect(wrong.status == 1)
    #expect(wrong.errors == "permission check failed\n")
    #expect(tried == "wrong-token")                 // the new token was the one tried
    #expect(try accept(config).errors == "The API token is not in the Keychain.\n")
    #expect(try Keychain.get(.token) == nil)
    #expect((try? Config.load()) == nil)

    // Accepted: token and config are stored.
    let accepted = try accept(config, token: "right-token")
    #expect(accepted.status == 0, "\(accepted.errors)")
    #expect(accepted.output == "{\"ok\":true}\n")
    #expect(try Keychain.get(.token) == Data("right-token".utf8))
    #expect(try Config.load() == config)

    // A rejected change leaves both untouched.
    var changed = config
    changed.namespace = "other"
    #expect(try accept(changed, token: "wrong-again").status == 1)
    #expect(tried == "wrong-again")
    #expect(try Keychain.get(.token) == Data("right-token".utf8))
    #expect(try Config.load() == config)

    // Without a token the stored one is used and kept.
    #expect(try accept(changed).status == 0)
    #expect(tried == "right-token")
    #expect(try Keychain.get(.token) == Data("right-token".utf8))
    #expect(try Config.load() == changed)
}

@Test func onlyAConfigurationTheAppSavedIsGoneBy() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-sealed-\(UUID().uuidString)")
    setenv("PBS_MACKUP_HOME", home.path, 1)
    defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
    let config = Config(repository: "test@pbs!mac@pbs.example:store", namespace: "test", backupID: "test-mac",
                        sources: ["/Users/me/Documents"])
    #expect(Config.sealed() == nil)

    try config.save()
    #expect(Config.sealed() == config)
    // Same settings with different JSON formatting/key order still match the seal.
    try Data(#"""
        { "sources": ["/Users/me/Documents"], "excludes": [], "backupID": "test-mac", "namespace": "test",
          "frozenSnapshot": "whenPermitted", "repository": "test@pbs!mac@pbs.example:store" }
        """#.utf8).write(to: Paths.config)
    #expect(Config.sealed() == config)

    // Another program changes the server and its cert fingerprint, a source folder (a target for
    // Restore to Original Location), or disables the post-backup check: the file still loads,
    // but none of it is trusted.
    var server = config
    server.repository = "test@pbs!mac@elsewhere.example:store"
    server.fingerprint = "aa:bb:cc"
    var folder = config
    folder.sources = ["/Users/me/Library/Mail"]
    var unchecked = config
    unchecked.sampleFiles = 0
    for written in [server, folder, unchecked] {
        try JSONEncoder().encode(written).write(to: Paths.config)
        #expect(try Config.load() == written)
        #expect(Config.sealed() == nil)
    }

    // Unreadable config, or config without a seal: not trusted.
    try Data("not json".utf8).write(to: Paths.config)
    #expect(Config.sealed() == nil)
    try config.save()
    #expect(Config.sealed() == config)
    try FileManager.default.removeItem(at: Paths.seal)
    #expect(Config.sealed() == nil)
}
}
