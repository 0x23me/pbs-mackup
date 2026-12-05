import Foundation

public struct Config: Codable, Equatable, Sendable {
    /// What to do if the APFS snapshot can't be mounted (e.g. no Full Disk Access).
    public enum FrozenSnapshot: String, Codable, Sendable {
        /// Fail the run, so everything backed up comes from a snapshot.
        case required
        /// Read the live folders and record `frozen: false`. The default.
        case whenPermitted
    }

    /// Client format: `user@realm!token@host[:port]:datastore`.
    public var repository: String
    public var namespace: String
    /// The backup group is `host/<backupID>`.
    public var backupID: String
    /// Absolute folders on the Data volume, one archive each, named after the folder. See
    /// `objection(toAdding:to:)` for what's allowed.
    public var sources: [String]
    /// User exclusions, `.pxarexclude` patterns. `defaultExcludes` always apply too.
    public var excludes: [String]
    public var frozenSnapshot: FrozenSnapshot
    /// Overrides the bundled client. Development builds only; release builds ignore it.
    public var clientPath: String?
    /// Files to restore and verify after each backup; default 20, 0 disables.
    public var sampleFiles: Int?
    /// Pinned server certificate fingerprint, confirmed at setup. Only set if the client doesn't
    /// trust the certificate on its own; pinning a trusted one would break at every renewal.
    public var fingerprint: String?
    /// Backup interval in minutes; default 60, minimum 5.
    public var intervalMinutes: Int?
    public var interval: Int { max(5, intervalMinutes ?? 60) }
    /// Beta: the Mac Settings layer, which also records settings outside the backed-up folders
    /// (currently login items). Nil means off. Never written as false, so older configs keep
    /// their seal.
    public var macSettings: Bool?
    public var macSettingsOn: Bool { macSettings == true }

    public init(repository: String, namespace: String, backupID: String, sources: [String],
                excludes: [String] = [], frozenSnapshot: FrozenSnapshot = .whenPermitted, clientPath: String? = nil) {
        self.repository = repository
        self.namespace = namespace
        self.backupID = backupID
        self.sources = sources
        self.excludes = excludes
        self.frozenSnapshot = frozenSnapshot
        self.clientPath = clientPath
    }

    public static func load(from url: URL = Paths.config) throws -> Config {
        try JSONDecoder().decode(Config.self, from: Data(contentsOf: url))
    }

    /// The stored config if the app or run tool saved it; nil if missing, unreadable, or
    /// written by something else. Use this for anything that acts on the config (not just
    /// displays it): any process of the user can rewrite config.json with its own server or
    /// folders. The file is read once and that same data is checked against the seal, so
    /// swapping the file in between doesn't work.
    public static func sealed() -> Config? {
        guard let config = try? load(), Seal.holds(config) else { return nil }
        return config
    }

    /// Saving to `Paths.config` also updates the seal. Only the app and the run tool call this.
    public func save(to url: URL = Paths.config) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
        if url.standardizedFileURL == Paths.config.standardizedFileURL { try Seal.set(config: self) }
    }

    /// Always excluded: macOS metadata folders, the trash, and home folder caches. Names without
    /// a slash match at any depth; `/Library/Caches` only at the top of a backed-up folder, so it
    /// only matters when that folder is a home folder.
    public static let defaultExcludes = [".DS_Store", ".Trash", ".Trashes", ".TemporaryItems", ".Spotlight-V100",
                                         ".fseventsd", ".DocumentRevisions-V100", "/Library/Caches"]

    /// Host and port parsed from `repository`.
    public var server: (host: String, port: Int)? {
        guard let at = repository.lastIndex(of: "@") else { return nil }
        var rest = String(repository[repository.index(after: at)...])
        var host: String
        if rest.hasPrefix("[") {                       // [v6-address]:port:datastore
            guard let close = rest.firstIndex(of: "]") else { return nil }
            host = String(rest[rest.index(after: rest.startIndex)..<close])
            rest = String(rest[rest.index(after: close)...])
            if rest.hasPrefix(":") { rest.removeFirst() }
        } else {
            let parts = rest.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            host = String(parts[0])
            rest = String(parts[1])
        }
        let tail = rest.split(separator: ":", omittingEmptySubsequences: false)
        if tail.count == 2, let port = Int(tail[0]) { return (host, port) }
        return host.isEmpty ? nil : (host, 8007)
    }

    /// Archive name for a source: its last path component, restricted to the client's allowed
    /// chars (ASCII letters, digits, `-`, `_`). No leading `-`, which the client would parse as
    /// an option.
    public static func archiveName(for source: String) -> String {
        let name = URL(fileURLWithPath: source).lastPathComponent
        var allowed = String(name.map { $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) ? $0 : "_" })
        if allowed.hasPrefix("-") { allowed = "_" + allowed.dropFirst() }
        return allowed + ".pxar"
    }

    /// Resolves symlinks: inside the snapshot there's no /var or /tmp symlink, only /private/var.
    public static func realPath(_ source: String) -> String {
        let expanded = (source as NSString).expandingTildeInPath
        return PBSMackupKit.realPath(expanded) ?? expanded
    }

    /// User-facing reason `folder` can't be added to `sources`, or nil.
    /// - Must be on the Data volume, since runs read from its snapshot.
    /// - Archive names must be unique, case-insensitively: the client fails on duplicates, and
    ///   the per-archive files kept on this Mac would collide.
    public static func objection(toAdding folder: String, to sources: [String]) -> String? {
        let path = realPath(folder), name = (folder as NSString).lastPathComponent
        var info = stat(), disk = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return "“\(name)” is not a folder." }
        if stat("/System/Volumes/Data", &disk) == 0, info.st_dev != disk.st_dev {
            return "“\(name)” is on another disk. Only folders on this Mac's own disk can be backed up."
        }
        for source in sources {
            if realPath(source) == path { return "“\(name)” is already in the list." }
            if archiveName(for: realPath(source)).lowercased() == archiveName(for: path).lowercased() {
                return "“\(name)” would get the same name in the backup as \(source). To back up both, rename one of the two folders."
            }
        }
        return nil
    }
}
