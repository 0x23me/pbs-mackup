import CryptoKit
import Darwin
import Foundation

/// After each backup, restores a few files from the new snapshot and compares them with the
/// originals, proving the snapshot can actually be read back.
public enum SampleCheck {
    /// xattrs macOS manages itself; a restore can't set them.
    static let unrestorableAttributes: Set<String> = ["com.apple.macl", "com.apple.provenance"]
    /// Flags the system sets itself: compressed (restored files are written uncompressed) and tracked.
    static let systemFlags: UInt32 = UInt32(UF_COMPRESSED) | UInt32(UF_TRACKED)
    static let timeMachineExclusion = "com.apple.metadata:com_apple_backup_excludeItem"

    /// Picks up to `count` regular files under `root` (`maxBytes` total) via random walks,
    /// preferring the most recently modified. Skips whatever the backup skips: default and user
    /// excludes, dataless placeholders, Time Machine exclusions, other volumes, unopenable files.
    public static func pick(in root: URL, count: Int, maxBytes: Int64, excludes: [String] = []) -> [String] {
        let rules = Config.defaultExcludes + excludes
        var top = stat()
        guard stat(root.path, &top) == 0 else { return [] }
        var found: [String: (size: Int64, modified: timespec)] = [:]
        for _ in 0..<(count * 6) {
            var relative: [String] = []
            for _ in 0..<64 {
                let folder = relative.reduce(root) { $0.appendingPathComponent($1) }
                guard let name = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.randomElement() else { break }
                relative.append(name)
                // Checked at every level, so a rule excluding a folder covers its contents.
                let below = relative.joined(separator: "/")
                if rules.contains(where: { LeaveOut.matches($0, relative: below) }) { break }
                // The client stores its CLI excludes under this name at the root and never backs
                // up a real file of that name.
                if below == ".pxarexclude-cli" { break }
                let path = folder.appendingPathComponent(name).path
                var info = stat()
                guard lstat(path, &info) == 0, info.st_dev == top.st_dev, info.st_flags & UInt32(SF_DATALESS) == 0,
                      getxattr(path, timeMachineExclusion, nil, 0, 0, XATTR_NOFOLLOW) < 0 else { break }
                if info.st_mode & S_IFMT == S_IFDIR { continue }
                if info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes {
                    let file = open(path, O_RDONLY)
                    guard file >= 0 else { break }      // the backup skips it with a warning
                    close(file)
                    found[relative.joined(separator: "/")] = (info.st_size, info.st_mtimespec)
                }
                break
            }
        }
        var picked: [String] = []
        var bytes: Int64 = 0
        for (path, file) in found.sorted(by: { ($0.value.modified.tv_sec, $0.key) > ($1.value.modified.tv_sec, $1.key) })
        where picked.count < count && bytes + file.size <= maxBytes {
            picked.append(path)
            bytes += file.size
        }
        return picked
    }

    /// Whether `LeaveOut.matches` excludes at least what the client excludes for `rule`.
    /// Not for `**` (matched loosely), `[…]` (client-specific syntax), or rules the client
    /// normalizes first (`./name`, `a//b`, `..`). `!` rules only include more, which is harmless.
    static func canJudge(_ rule: String) -> Bool {
        if rule.hasPrefix("!") { return true }
        // A backslash-escaped character is literal.
        var plain = "", escaped = false
        for character in rule {
            if escaped { plain.append("x"); escaped = false }
            else if character == "\\" { escaped = true }
            else { plain.append(character) }
        }
        let parts = plain.split(separator: "/", omittingEmptySubsequences: false)
        return !plain.contains("**") && !plain.contains("[")
            && !parts.contains(".") && !parts.contains("..") && !parts.dropFirst().dropLast().contains("")
    }

    /// Whether the snapshot may legitimately lack a picked file that no known rule excludes:
    /// - below a folder with a `.pxarexclude` file, which the client obeys;
    /// - when live folders were read (`liveSince` = run start), if the file or a parent folder
    ///   appeared after the start; the client may have passed that spot earlier.
    static func mayBeAbsent(_ relative: String, in root: URL, liveSince start: Date?) -> Bool {
        func isSince(_ time: timespec) -> Bool {
            start.map { Double(time.tv_sec) + Double(time.tv_nsec) / 1e9 >= $0.timeIntervalSince1970 } ?? false
        }
        var item = root, info = stat()
        // Whether an entry was added to or removed from the current folder since the start.
        var folderChanged = lstat(root.path, &info) == 0 && isSince(info.st_mtimespec)
        for name in relative.split(separator: "/") {
            if FileManager.default.fileExists(atPath: item.appendingPathComponent(".pxarexclude").path) { return true }
            item.appendPathComponent(String(name))
            guard lstat(item.path, &info) == 0 else { return start != nil }     // deleted since
            // Creating, moving or renaming an item bumps its ctime (even if mtime stays old)
            // and its parent folder's mtime.
            if folderChanged && isSince(info.st_ctimespec) { return true }
            folderChanged = isSince(info.st_mtimespec)
        }
        return false
    }

    /// Restores a picked file into `target` under its own name. `extract` restores one archive
    /// path into a folder, like `catalog extract`.
    ///
    /// Hard links: pxar stores the data once under the first name seen; later names are links to
    /// that path, which the client can only create once the target is restored too. So if the
    /// file fails alone, restore its sibling names in the link's target folder first, then retry.
    /// The content compared is the first name's, which is the same data.
    static func restore(_ relative: String, in folder: URL, into target: URL,
                        extract: (_ path: String, _ into: URL) throws -> Void) throws {
        do {
            try extract(relative, target)
        } catch let failure {
            var file = stat()
            guard !Client.isMissingPath(failure), lstat(folder.appendingPathComponent(relative).path, &file) == 0,
                  file.st_mode & S_IFMT == S_IFREG, file.st_nlink > 1 else { throw failure }
            // The client's error names the link target's folder; none if it's at the archive root.
            let linked = hardLinkFolder(in: "\(failure)") ?? ""
            let place = linked.isEmpty ? folder : folder.appendingPathComponent(linked)
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: place.path)) ?? [])
                .sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
            for name in names {
                let path = linked.isEmpty ? name : linked + "/" + name
                var info = stat()
                guard path != relative, lstat(place.appendingPathComponent(name).path, &info) == 0,
                      info.st_dev == file.st_dev, info.st_ino == file.st_ino else { continue }
                do {
                    let into = linked.isEmpty ? target : target.appendingPathComponent(linked)
                    try FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
                    try extract(path, into)
                    try extract(relative, target)
                    return
                } catch {
                    continue        // not the link target, or not restorable either
                }
            }
            throw failure
        }
    }

    /// Parses the folder out of `failed to open hardlink target directory "<folder>"`, unescaping
    /// Rust's Debug path format (`\"`, `\\`, `\'`, `\n`, `\u{308}`, `\xff`, ...). Nil if absent.
    static func hardLinkFolder(in message: String) -> String? {
        guard let start = message.range(of: "failed to open hardlink target directory \"") else { return nil }
        var scalars = message[start.upperBound...].unicodeScalars.makeIterator()
        var bytes: [UInt8] = []
        func hex(until end: Unicode.Scalar?, count: Int?) -> UInt32? {
            var digits = ""
            while count.map({ digits.count < $0 }) ?? true, let scalar = scalars.next(), scalar != end { digits.unicodeScalars.append(scalar) }
            return UInt32(digits, radix: 16)
        }
        while let scalar = scalars.next() {
            switch scalar {
            case "\"":
                return String(decoding: bytes, as: UTF8.self)
            case "\\":
                switch scalars.next() {
                case "t": bytes.append(9)
                case "n": bytes.append(10)
                case "r": bytes.append(13)
                case "0": bytes.append(0)
                case "x":
                    guard let byte = hex(until: nil, count: 2), byte <= 0xFF else { return nil }
                    bytes.append(UInt8(byte))
                case "u":
                    guard scalars.next() == "{", let value = hex(until: "}", count: nil),
                          let decoded = Unicode.Scalar(value) else { return nil }
                    bytes += Array(String(decoded).utf8)
                case let other?:
                    bytes += Array(String(other).utf8)
                case nil:
                    return nil
                }
            default:
                bytes += Array(String(scalar).utf8)
            }
        }
        return nil
    }

    /// Human-readable list of what differs between a file and its restored copy.
    public static func differences(original: URL, restored: URL) -> [String] {
        guard let a = Fingerprint(original), let b = Fingerprint(restored) else { return ["cannot be read"] }
        var differences: [String] = []
        if a.size != b.size || a.contents != b.contents { differences.append("contents") }
        if a.modified != b.modified { differences.append("modification date") }
        if a.created != b.created { differences.append("creation date") }
        if a.mode != b.mode { differences.append("permissions") }
        if a.flags != b.flags { differences.append("flags") }
        if a.acl != b.acl { differences.append("access control list") }
        for name in Set(a.attributes.keys).union(b.attributes.keys).sorted() where a.attributes[name] != b.attributes[name] {
            differences.append("attribute \(name)")
        }
        return differences
    }

    struct Fingerprint {
        let size: Int64, mode: mode_t, flags: UInt32
        let modified: [Int], created: [Int]
        let contents: Data
        let attributes: [String: Data]
        let acl: String

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, let file = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? file.close() }
            size = Int64(info.st_size)
            mode = info.st_mode
            flags = info.st_flags & ~SampleCheck.systemFlags
            modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
            created = [info.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec]
            var hash = SHA256()
            while let block = try? file.read(upToCount: 1 << 20), !block.isEmpty { hash.update(data: block) }
            contents = Data(hash.finalize())

            var found: [String: Data] = [:]
            let length = listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
            if length > 0 {
                var names = [CChar](repeating: 0, count: length)
                let used = listxattr(url.path, &names, length, XATTR_NOFOLLOW)
                for name in names.prefix(max(used, 0)).split(separator: 0).map({ String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) })
                where !SampleCheck.unrestorableAttributes.contains(name) {
                    // Hashed in chunks: resource forks can be large and support offset reads.
                    var hash = SHA256(), offset = 0
                    var piece = [UInt8](repeating: 0, count: 1 << 20)
                    let total = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
                    while offset < total {
                        let position = name == XATTR_RESOURCEFORK_NAME ? UInt32(offset) : 0
                        let got = getxattr(url.path, name, &piece, piece.count, position, XATTR_NOFOLLOW)
                        guard got > 0 else { break }
                        hash.update(data: piece.prefix(got))
                        offset += got
                        if name != XATTR_RESOURCEFORK_NAME { break }
                    }
                    found[name] = Data(hash.finalize()) + withUnsafeBytes(of: total) { Data($0) }
                }
            }
            attributes = found

            if let list = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) {
                let text = acl_to_text(list, nil)
                acl = text.map { String(cString: $0) } ?? ""
                acl_free(UnsafeMutableRawPointer(text))
                acl_free(UnsafeMutableRawPointer(list))
            } else {
                acl = ""
            }
        }
    }
}
