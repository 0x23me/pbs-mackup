import Darwin
import Foundation

/// A private (0700) temp folder in `Paths.guarded` for one command: a key on its way into the
/// Keychain (`key-…`) or files restored for the post-backup check (`check-…`). Removed when done.
///
/// A killed process or power loss leaves the folder behind, with an unencrypted key or copies
/// of user files in it, so `removeLeftovers` cleans up. To tell abandoned folders from live
/// ones, the creator holds an `flock` on the folder while using it; the kernel drops it when the
/// process exits, however it exits. Age is no good signal: a check over a slow link can take
/// arbitrarily long, and clocks change. (`Paths.lock` doesn't help: key creation doesn't take it.)
public final class Scratch {
    enum Kind: String, CaseIterable { case key, check }

    let folder: URL
    /// fd of the folder; holds the lock.
    private var descriptor: Int32

    init(_ kind: Kind) throws {
        try FileManager.default.createDirectory(at: Paths.guarded, withIntermediateDirectories: true)
        // `removeLeftovers` may delete the folder between mkdir and flock. Then the locked fd
        // no longer matches the path, so retry with a new name.
        for _ in 0..<5 {
            let folder = Paths.guarded.appendingPathComponent("\(kind.rawValue)-\(UUID().uuidString)")
            guard mkdir(folder.path, 0o700) == 0 else { break }
            let descriptor = Scratch.open(folder)
            // On a file system without flock we go unlocked; `removeLeftovers` can't lock it
            // either, so it won't delete it.
            if descriptor >= 0 { while flock(descriptor, LOCK_EX) != 0 && errno == EINTR {} }
            var held = stat(), named = stat()
            if descriptor >= 0, fstat(descriptor, &held) == 0, lstat(folder.path, &named) == 0,
               held.st_dev == named.st_dev, held.st_ino == named.st_ino {
                self.folder = folder
                self.descriptor = descriptor
                return
            }
            if descriptor >= 0 { close(descriptor) }
        }
        throw Failure(description: "No \(kind.rawValue) folder could be made in \(Paths.guarded.path): \(String(cString: strerror(errno))).")
    }

    deinit { if descriptor >= 0 { close(descriptor) } }

    /// O_NOFOLLOW: in a dev build `guarded` is the cache, where any process of the user could
    /// plant a symlink.
    private static func open(_ folder: URL) -> Int32 {
        Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    /// Deletes the folder, then releases the lock. Uses `removeRestored` since restored items may
    /// resist deletion.
    func remove() {
        removeRestored(folder)
        if descriptor >= 0 { close(descriptor) }
        descriptor = -1
    }

    /// Deletes scratch folders whose lock is free, i.e. whose creator has exited.
    public static func removeLeftovers() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Paths.guarded.path)) ?? []
        for name in names where Kind.allCases.contains(where: { name.hasPrefix($0.rawValue + "-") }) {
            let folder = Paths.guarded.appendingPathComponent(name)
            let descriptor = open(folder)
            guard descriptor >= 0 else { continue }
            defer { close(descriptor) }
            // Keep the lock while deleting: a creator that just made this folder blocks on its
            // flock, then sees the inode mismatch in `init` and retries.
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { continue }
            removeRestored(folder)
        }
    }
}
