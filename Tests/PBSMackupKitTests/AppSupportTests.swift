import Foundation
import Testing
@testable import PBSMackupKit

// FolderWatcher on the support folder, and clearing files opened for preview from a backup.

/// Folder contents seen by each watcher callback.
private final class Sightings: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [String] = []

    func add(_ sighting: String) { lock.withLock { seen.append(sighting) } }
    var count: Int { lock.withLock { seen.count } }

    /// Waits until a callback after the first `count` sees `expected`.
    func arrives(_ expected: String, after count: Int) async throws -> Bool {
        for _ in 0..<100 {
            if lock.withLock({ seen.dropFirst(count).contains(expected) }) { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

@Test func aWatchedFolderTellsWhenAFileInItIsMadeReplacedOrRemoved() async throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-watch-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: home) }
    // Watch a folder two levels below an existing one: the app starts watching before setup
    // creates it.
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let folder = home.appendingPathComponent("Application Support/pbs-mackup")
    let state = folder.appendingPathComponent("state.json"), paused = folder.appendingPathComponent("paused")

    func look() -> String {
        guard let names = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        else { return "no folder" }
        let text = (try? String(contentsOf: state, encoding: .utf8)) ?? ""
        return names.map(\.lastPathComponent).sorted().joined(separator: ",") + ": " + text
    }
    let sightings = Sightings()
    let watcher = FolderWatcher(folder, queue: DispatchQueue(label: "watcher")) { sightings.add(look()) }
    defer { withExtendedLifetime(watcher) {} }            // watches only while retained

    func after(_ change: () throws -> Void, sees expected: String) async throws -> Bool {
        let before = sightings.count
        try change()
        return try await sightings.arrives(expected, after: before)
    }

    #expect(try await after({ try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }, sees: ": "))
    // Created/removed like the pause file, atomically replaced like the state file.
    #expect(try await after({ try Data().write(to: paused) }, sees: "paused: "))
    #expect(try await after({ try Data("one".utf8).write(to: state, options: .atomic) }, sees: "paused,state.json: one"))
    #expect(try await after({ try Data("two".utf8).write(to: state, options: .atomic) }, sees: "paused,state.json: two"))
    #expect(try await after({ try FileManager.default.removeItem(at: paused) }, sees: "state.json: two"))

    // Folder deleted and re-created: both reported, and the new folder is watched.
    #expect(try await after({ try FileManager.default.removeItem(at: folder) }, sees: "no folder"))
    #expect(try await after({ try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }, sees: ": "))
    #expect(try await after({ try Data("three".utf8).write(to: state, options: .atomic) }, sees: "state.json: three"))

    // No changes, no callbacks.
    let quiet = sightings.count
    try await Task.sleep(for: .milliseconds(500))
    #expect(sightings.count == quiet)
}

extension PrivateHomeTests {
@Test func theFilesOpenedFromABackupAreClearedAwayWhateverTheirPermissions() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-preview-\(UUID().uuidString)")
    setenv("PBS_MACKUP_HOME", home.path, 1)
    defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
    Paths.emptyPreview()                                  // no-op when nothing exists
    #expect(!FileManager.default.fileExists(atPath: Paths.cache.path))

    // Laid out like a preview restore: a folder per item. Both have a deny-delete ACL and the
    // file is also locked (uchg), as restored items can be.
    let opened = Paths.preview.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: opened, withIntermediateDirectories: true)
    let file = opened.appendingPathComponent("letter.txt")
    try Data("from the backup".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
    #expect(tool("/bin/chmod", ["+a", "everyone deny delete", file.path]).status == 0)
    #expect(tool("/bin/chmod", ["+a", "everyone deny delete,delete_child", opened.path]).status == 0)
    #expect(tool("/usr/bin/chflags", ["uchg", file.path]).status == 0)
    #expect(throws: (any Error).self) { try FileManager.default.removeItem(at: Paths.preview) }
    #expect(FileManager.default.fileExists(atPath: file.path))

    Paths.emptyPreview()
    #expect(!FileManager.default.fileExists(atPath: Paths.preview.path))
    #expect(FileManager.default.fileExists(atPath: Paths.cache.path))          // only the preview folder is removed
}
}
