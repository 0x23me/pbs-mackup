import CryptoKit
import Foundation

/// Digests of the config and encryption key that the app or run tool last wrote.
/// Any process of the user can rewrite config.json or replace a Keychain item. The seal lives
/// where only this developer's signed code can write (`Paths.seal`), so a run can detect a
/// config or key that came from elsewhere and refuse it.
public struct Seal: Codable, Equatable {
    /// SHA-256, see `digest(of:)`.
    var config: String?
    var key: String?

    public static let configChanged = "The settings were changed outside the app, so nothing is backed up or read until you have "
        + "looked at them: open Settings and click Done. (After editing config.json by hand: pbs-mackup-run seal.)"
    public static let keyChanged = "The encryption key in the Keychain is not the one this app put there, so it is not used. "
        + "Import the recovery copy of your key in Settings."

    public static func load() -> Seal {
        guard let data = try? Data(contentsOf: Paths.seal), let seal = try? JSONDecoder().decode(Seal.self, from: data) else {
            return Seal()
        }
        return seal
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: Paths.seal.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Paths.seal, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Paths.seal.path)
    }

    /// Digest of the config's content, independent of key order and whitespace in the file.
    static func digest(of config: Config) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: (try? encoder.encode(config)) ?? Data()).hex()
    }

    public static func set(config: Config) throws {
        var seal = load()
        seal.config = digest(of: config)
        try seal.save()
    }

    public static func set(key: Data) throws {
        var seal = load()
        seal.key = SHA256.hash(data: key).hex()
        try seal.save()
    }

    // Never trust-on-first-use: an attacker who deletes the seal, or writes first, would get
    // their config or key adopted. With no seal, the user confirms explicitly: Done in Settings
    // or `pbs-mackup-run seal` for the config, importing the recovery copy for the key.

    public static func holds(_ config: Config) -> Bool { load().config == digest(of: config) }

    public static func holds(key: Data) -> Bool { load().key == SHA256.hash(data: key).hex() }
}
