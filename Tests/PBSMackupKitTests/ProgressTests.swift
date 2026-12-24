import Foundation
import Testing
@testable import PBSMackupKit

/// A folder with files of 1000 bytes and up, so each file's share of a sum can be told.
private struct Tree {
    let root: String
    init(_ files: [String: Int]) throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-changed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = Config.realPath(made.path)
        for (path, size) in files { try write(path, size) }
    }
    func write(_ path: String, _ size: Int) throws {
        let file = URL(fileURLWithPath: root + "/" + path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: size).write(to: file)
    }
    func size(since: Date? = nil, changes: ChangeLog.Changes? = nil, prefix: String = "", excludes: [String] = []) -> Int64? {
        ChangedSize([.init(folder: root, since: since)], changes: changes, prefix: prefix, excludes: excludes).wait()
    }
    func remove() { try? FileManager.default.removeItem(atPath: root) }
}

@Test func onlyWhatABackupReadsIsCounted() throws {
    let tree = try Tree(["a": 1000, "sub/b": 2000, "sub/deep/c": 4000, "skip/d": 8000, "sub/x.tmp": 16000,
                         "Library/Caches/e": 32000, ".Trash/f": 64000, "cache/g": 128_000])
    defer { tree.remove() }
    try FileManager.default.linkItem(atPath: tree.root + "/a", toPath: tree.root + "/sub/a again")
    #expect(setxattr(tree.root + "/cache", SampleCheck.timeMachineExclusion, "x", 1, 0, 0) == 0)
    #expect(tree.size(excludes: ["/skip", "*.tmp"]) == 7000)
}

@Test func filesOfTheLastBackupAreNotCountedAgain() throws {
    let tree = try Tree(["old": 1000, "sub/old": 2000])
    defer { tree.remove() }
    Thread.sleep(forTimeInterval: 0.05)
    let last = Date()
    Thread.sleep(forTimeInterval: 0.05)
    #expect(tree.size(since: last) == 0)
    try tree.write("sub/new", 4000)
    // Moved in with an old modification date, as from an archive.
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: tree.root + "/sub/new")
    #expect(tree.size(since: last) == 4000)
}

@Test func onlyTheFoldersTheChangeLogNamesAreCounted() throws {
    let tree = try Tree(["a": 1000, "flat/b": 2000, "flat/below/c": 4000, "whole/d": 8000, "whole/below/e": 16000,
                         "skip/below/f": 32000, "elsewhere/g": 64000])
    defer { tree.remove() }
    // Paths as the change log has them; the part before is where the snapshot is mounted.
    let prefix = (tree.root as NSString).deletingLastPathComponent
    let root = "/" + (tree.root as NSString).lastPathComponent
    let changes = ChangeLog.Changes(folders: ["\(root)/flat", "\(root)/whole/below", "\(root)/skip/below", "\(root)/gone", "/other"],
                                    subtrees: ["\(root)/whole"])
    #expect(tree.size(changes: changes, prefix: prefix, excludes: ["/skip"]) == 26000)
    #expect(tree.size(changes: .init(folders: [root]), prefix: prefix) == 1000)
    #expect(tree.size(changes: .init(), prefix: prefix) == 0)
}

@Test func aStoppedCountGivesNoSize() throws {
    let tree = try Tree(Dictionary(uniqueKeysWithValues: (0..<500).map { ("\($0 % 20)/\($0)", 10) }))
    defer { tree.remove() }
    let size = ChangedSize([.init(folder: tree.root, since: nil)], changes: nil, prefix: "", excludes: [])
    size.stop()
    #expect(size.bytes == nil || size.bytes == 5000)      // it may have been faster
}

@Test func theBarGoesByWhatHasToBeReadNotByTheWholeBackup() {
    var progress = Progress(step: .backingUp, processed: "7 GB", uploaded: "1 GB", elapsed: "73 min",
                            bytesProcessed: 7_000_000_000, updated: Date())
    #expect(progress.fraction == nil)                     // nothing counted yet
    #expect(progress.amounts == "7 GB processed, 1 GB uploaded in 73 min")
    progress.bytesDone = 1_000_000_000
    progress.bytesToRead = 4_000_000_000
    #expect(progress.fraction == 0.25)
    #expect(progress.amounts == "\(Progress.text(1_000_000_000)) of about \(Progress.text(4_000_000_000)) done, 1 GB uploaded in 73 min")
    progress.bytesDone = 4_000_000_001                    // more than estimated: no full bar
    #expect(progress.fraction == nil)
    progress.bytesToRead = 0
    #expect(progress.fraction == nil)
    #expect(Progress(step: .preparing, updated: Date()).amounts == nil)
}

@Test func whatIsStillOnItsWayToTheServerIsNotDone() {
    var output = ClientOutput()
    output.read(#"{"type":"progress","entries":3,"bytes_processed":1000,"bytes_read":500,"bytes_reused":450,"bytes_uploaded":100,"path":"a","elapsed":1.0}"#)
    #expect(output.progress?.bytesDone == 50)             // 500 read, 450 of the 550 new bytes not there yet
    output.read(#"{"type":"progress","entries":3,"bytes_processed":1000,"bytes_read":500,"bytes_reused":450,"bytes_uploaded":550,"path":"a","elapsed":2.0}"#)
    #expect(output.progress?.bytesDone == 500)
    output.read(#"{"type":"progress","entries":3,"bytes_processed":1000,"bytes_uploaded":100,"path":"a","elapsed":3.0}"#)
    #expect(output.progress?.bytesDone == nil)            // a client that doesn't report it
}

@Test func aFolderIsComparedWithTheBackupThatHasIt() throws {
    func record(_ outcome: Outcome, _ start: Double, snapshot: String?) -> RunRecord {
        var result = BackupResult()
        result.archives = [.init(name: "me.mpxar", total: "1 KiB", uploaded: "1 KiB"), .init(name: "me.ppxar", total: "1 KiB", uploaded: "1 KiB")]
        return RunRecord(start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: start + 1), trigger: .manual,
                         outcome: outcome, snapshot: snapshot, frozen: true, result: result)
    }
    var state = State()
    #expect(state.previousBackup(of: "me.pxar") == nil)
    state.finish(record(.success, 100, snapshot: "host/mac/1"))
    state.finish(record(.cancelled, 200, snapshot: nil))
    #expect(state.previousBackup(of: "me.pxar") == Date(timeIntervalSince1970: 100))
    #expect(state.previousBackup(of: "Added.pxar") == nil)
    state.finish(record(.failed, 300, snapshot: "host/mac/2"))      // failed its check, but is on the server
    #expect(state.previousBackup(of: "me.pxar") == Date(timeIntervalSince1970: 300))
}
