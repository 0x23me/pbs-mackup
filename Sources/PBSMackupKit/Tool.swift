import Darwin
import Foundation

/// An error whose description is a user-facing sentence. Also used as `Client.Failure` and
/// `KeyStore.Failure`.
public struct Failure: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(description: String) { self.description = description }
    public var errorDescription: String? { description }
}

/// Runs a tool to completion; returns exit status and combined stdout/stderr, trimmed.
/// Stdin is empty. A nil `environment` inherits ours.
@discardableResult
public func tool(_ path: String, _ arguments: [String], environment: [String: String]? = nil) -> (status: Int32, output: String) {
    do {
        let result = try Child(URL(fileURLWithPath: path), arguments, environment: environment, mergingErrors: true).finish()
        return (result.status, String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    } catch { return (-1, "\(error.localizedDescription)") }
}

/// `realpath(3)`; nil if the item doesn't exist. Not `resolvingSymlinksInPath`, which strips
/// /private from /private/var, and a snapshot has no /var link.
func realPath(_ path: String) -> String? {
    guard let pointer = realpath(path, nil) else { return nil }
    defer { free(pointer) }
    return String(cString: pointer)
}

/// `lstat`-based: a dangling symlink counts as existing.
func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
}

/// Deletes a folder of restored items. Restored metadata can block deletion: the uchg flag
/// (Finder's Locked), a deny-delete ACL (as on ~/Downloads), or a read-only folder. We clear
/// these ourselves rather than via `chflags`/`chmod`: the folder may be in the group container
/// (`Paths.guarded`), where macOS prompts before letting other programs in.
///
/// Everything below `folder` is handled by fd, never by path (see `Tree`), so symlinks are
/// removed, not followed, even if planted mid-run. Root should still only use this where no one
/// else can write (`HomeRestore.Places.staging`): clearing a lock on a hard link also clears it
/// on someone else's file. Returns what couldn't be removed.
@discardableResult
func removeRestored(_ folder: URL) -> Leftovers {
    var left = Leftovers()
    guard exists(folder) else { return left }
    guard let (parent, name) = Tree.parent(of: folder) else {
        left.add(folder.path)
        return left
    }
    defer { close(parent) }
    Tree.remove(name, in: parent, at: folder.path, left: &left)
    return left
}

/// Atomically writes `data` to `url` with mode 0600: writes a freshly created (O_EXCL) temp
/// file next to it, then renames it over. Readers see old or new contents, never a partial
/// write. With `replacing: false`, an existing item is left alone and this returns false.
@discardableResult
func writePrivately(_ data: Data, to url: URL, replacing: Bool = true) throws -> Bool {
    let folder = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let temporary = folder.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
    let file = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard file >= 0 else { throw Failure(description: "\(temporary.path) cannot be made: \(String(cString: strerror(errno))).") }
    var written = true
    data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = write(file, bytes.baseAddress! + offset, bytes.count - offset)
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { written = false; return }
            offset += count
        }
    }
    let closed = close(file) == 0
    guard written, closed else {
        unlink(temporary.path)
        throw Failure(description: "\(url.path) cannot be written.")
    }
    if renamex_np(temporary.path, url.path, replacing ? 0 : UInt32(RENAME_EXCL)) != 0 {
        let reason = errno
        unlink(temporary.path)
        if !replacing && reason == EEXIST { return false }
        throw Failure(description: "\(url.path) cannot be written: \(String(cString: strerror(reason))).")
    }
    return true
}

/// Contents of a regular file, or nil. Doesn't follow symlinks and refuses devices and FIFOs,
/// which could block forever. Nil if larger than `limit`.
func readRegularFile(_ url: URL, limit: Int = 64 << 20) -> Data? {
    let file = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard file >= 0 else { return nil }
    defer { close(file) }
    var info = stat()
    guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return nil }
    return try? FileHandle(fileDescriptor: file, closeOnDealloc: false).readToEnd() ?? Data()
}

extension Sequence where Element == UInt8 {
    func hex(separator: String = "") -> String {
        map { String(format: "%02x", $0) }.joined(separator: separator)
    }
}

extension JSONEncoder {
    public static var iso8601: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    public static var iso8601: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
