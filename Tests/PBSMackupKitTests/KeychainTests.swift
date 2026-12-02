import Foundation
import Security
import Testing
@testable import PBSMackupKit

// Keychain storage, keychain selection and migration from the login keychain, against a fake
// store (no real Keychain is touched). Also: locating the app from the run tool, and which log
// the menu opens.

/// Fake Keychain item that records the calls made on it.
private final class Slot {
    var value: Data?
    /// Created by another program; deleting it fails.
    var foreign = false
    /// Statuses returned by the next `add` calls, before it stores again.
    var refusals: [OSStatus] = []
    /// Reading would need a user prompt, which isn't allowed.
    var unreadable = false
    var calls: [String] = []

    init(_ value: String? = nil, foreign: Bool = false) {
        self.value = value.map { Data($0.utf8) }
        self.foreign = foreign
    }

    var store: Keychain.Store {
        Keychain.Store(
            delete: {
                self.calls.append("delete")
                guard self.value != nil else { return errSecItemNotFound }
                guard !self.foreign else { return errSecInvalidOwnerEdit }
                self.value = nil
                return errSecSuccess
            },
            add: { value in
                self.calls.append("add")
                if !self.refusals.isEmpty { return self.refusals.removeFirst() }
                guard self.value == nil else { return errSecDuplicateItem }
                self.value = value
                return errSecSuccess
            },
            read: {
                self.calls.append("read")
                if self.unreadable { throw Keychain.Failure(status: errSecAuthFailed) }
                return self.value
            })
    }

    var text: String? { value.map { String(decoding: $0, as: UTF8.self) } }
}

private func failure(_ work: () throws -> Void) -> String? {
    do { try work(); return nil } catch { return "\(error)" }
}

@Test func aSecretGoesIntoAKeychainItemThatIsMadeAnew() throws {
    // No existing item.
    var slot = Slot()
    try Keychain.replace(.token, with: Data("new".utf8), in: slot.store)
    #expect(slot.text == "new")
    // An existing item (ours, or another program's with an open ACL) is deleted and re-added,
    // never updated in place.
    slot = Slot("old")
    try Keychain.replace(.token, with: Data("new".utf8), in: slot.store)
    #expect(slot.text == "new")
    #expect(slot.calls == ["delete", "add"])
}

@Test func aKeychainItemOfAnotherProgramTakesNoSecret() {
    // Another program created the item first, to capture the secret.
    let slot = Slot("planted", foreign: true)
    let said = failure { try Keychain.replace(.encryptionKey, with: Data("the key".utf8), in: slot.store) }
    #expect(said?.hasPrefix("Another program holds a Keychain item named \(Keychain.service) (account encryption-key)") == true, "\(said ?? "")")
    #expect(said?.hasSuffix("Delete that item in Keychain Access, then try again.") == true)
    #expect(slot.text == "planted")
    #expect(slot.calls == ["delete"])

    // Same error if it re-creates the item between our delete and add.
    let raced = Slot("old")
    raced.refusals = [errSecDuplicateItem]
    let again = failure { try Keychain.replace(.token, with: Data("new".utf8), in: raced.store) }
    #expect(again?.hasPrefix("Another program holds a Keychain item named \(Keychain.service) (account token)") == true, "\(again ?? "")")

    // Other failures are reported as the Keychain's own error.
    let broken = Slot()
    broken.refusals = [errSecIO]
    let plain = failure { try Keychain.replace(.token, with: Data("new".utf8), in: broken.store) }
    #expect(plain == Keychain.Failure(status: errSecIO).description && plain?.contains("Another program") == false)
}

@Test func theKeychainIsChosenByWhatMacOSSaysTheProgramMayUse() {
    let group = "33C888LZ98.me.0x23.pbs-mackup"
    // Run tool from a build with a provisioning profile: macOS reports the access group.
    #expect(Keychain.place(groups: [group], team: "33C888LZ98", bundleID: "me.0x23.pbs-mackup") == .guarded(group: group))
    // No profile, no group: ad-hoc builds, third-party builds, the app, the tests.
    #expect(Keychain.place(groups: nil, team: "33C888LZ98", bundleID: "me.0x23.pbs-mackup") == .login)
    #expect(Keychain.place(groups: [], team: "33C888LZ98", bundleID: "me.0x23.pbs-mackup") == .login)
    #expect(Keychain.place(groups: nil, team: nil, bundleID: "me.0x23.pbs-mackup") == .login)
    // Ignore groups of another app or another team.
    #expect(Keychain.place(groups: ["33C888LZ98.com.example.other"], team: "33C888LZ98", bundleID: "me.0x23.pbs-mackup") == .login)
    #expect(Keychain.place(groups: [group], team: "ABCDE12345", bundleID: "me.0x23.pbs-mackup") == .login)
    #expect(Keychain.place(groups: [group], team: nil, bundleID: "me.0x23.pbs-mackup") == .login)
    #expect(Keychain.place == .login)
}

@Test func theItemsOfAnEarlierVersionAreTakenOutOfTheLoginKeychain() throws {
    // Token is moved and deleted from the login keychain, so an older run tool finds nothing.
    var new = Slot(), old = Slot("the token")
    #expect(try Keychain.get(.token, in: new.store, before: old.store, holds: { _ in false }) == Data("the token".utf8))
    #expect(new.text == "the token" && old.value == nil)
    #expect(old.calls == ["read", "delete"])
    // After that the login keychain is never read, only cleaned: whatever another program puts
    // there, or an earlier run failed to delete.
    old = Slot("planted")
    #expect(try Keychain.get(.token, in: new.store, before: old.store, holds: { _ in false }) == Data("the token".utf8))
    #expect(old.calls == ["delete"] && old.value == nil)

    // Same for a key the seal matches.
    new = Slot(); old = Slot("the key")
    #expect(try Keychain.get(.encryptionKey, in: new.store, before: old.store, holds: { $0 == Data("the key".utf8) }) == Data("the key".utf8))
    #expect(new.text == "the key" && old.value == nil)

    // Neither has it.
    new = Slot(); old = Slot()
    #expect(try Keychain.get(.encryptionKey, in: new.store, before: old.store, holds: { _ in true }) == nil)
    #expect(new.value == nil)
}

@Test func aKeyInTheLoginKeychainThatTheSealDoesNotHoldIsNotTakenOver() throws {
    // Another program planted or swapped the key. It's still returned, so the user gets told it
    // isn't theirs, but it's not migrated: it stays put and the new store stays empty.
    let new = Slot(), old = Slot("planted")
    #expect(try Keychain.get(.encryptionKey, in: new.store, before: old.store, holds: { _ in false }) == Data("planted".utf8))
    #expect(new.value == nil && new.calls == ["read"])
    #expect(old.text == "planted" && old.calls == ["read"])

    // An item that would trigger a prompt belongs to another program: treat it as absent.
    let asked = Slot("planted")
    asked.unreadable = true
    #expect(try Keychain.get(.token, in: new.store, before: asked.store, holds: { _ in true }) == nil)
    #expect(new.value == nil && asked.text == "planted" && asked.calls == ["read"])

    // If the new store refuses the add, the old item is still used and kept for the next try.
    let full = Slot(), kept = Slot("the token")
    full.refusals = [errSecIO]
    #expect(try Keychain.get(.token, in: full.store, before: kept.store, holds: { _ in false }) == Data("the token".utf8))
    #expect(full.value == nil && kept.text == "the token")
    #expect(try Keychain.get(.token, in: full.store, before: kept.store, holds: { _ in false }) == Data("the token".utf8))
    #expect(full.text == "the token" && kept.value == nil)
}

@Test func theAppIsFoundFromWhereverTheRunToolLiesInIt() {
    func app(_ path: String) -> String? { Identity.app(of: URL(fileURLWithPath: path))?.path }
    func client(_ path: String) -> String { Client.bundled(for: URL(fileURLWithPath: path)).path }
    // The app binary, and the run tool next to it.
    #expect(app("/Applications/PBSMackup.app/Contents/MacOS/PBSMackup") == "/Applications/PBSMackup.app")
    #expect(app("/Applications/PBSMackup.app/Contents/MacOS/pbs-mackup-run") == "/Applications/PBSMackup.app")
    #expect(client("/Applications/PBSMackup.app/Contents/MacOS/pbs-mackup-run") == "/Applications/PBSMackup.app/Contents/Helpers/proxmox-backup-client")
    // Run tool in its own nested bundle: the outer app, not that bundle.
    let nested = "/Applications/PBSMackup.app/Contents/Helpers/PBSMackupRun.app/Contents/MacOS/pbs-mackup-run"
    #expect(app(nested) == "/Applications/PBSMackup.app")
    #expect(client(nested) == "/Applications/PBSMackup.app/Contents/Helpers/proxmox-backup-client")
    // Any location, even inside a folder named like an app.
    #expect(app("/Users/me/Old.app/PBSMackup.app/Contents/Helpers/PBSMackupRun.app/Contents/MacOS/pbs-mackup-run") == "/Users/me/Old.app/PBSMackup.app")
    #expect(app("/Users/me/pbs-mackup/.build/PBSMackup.app/Contents/Helpers/PBSMackupRun.app/Contents/MacOS/pbs-mackup-run")
        == "/Users/me/pbs-mackup/.build/PBSMackup.app")
    // No bundle: dev builds, and xctest (inside Xcode.app).
    #expect(app("/Users/me/pbs-mackup/.build/debug/pbs-mackup-run") == nil)
    #expect(app("/Applications/Xcode.app/Contents/Developer/usr/bin/xctest") == nil)
    #expect(app("/Applications/PBSMackup.app/Contents/Helpers/proxmox-backup-client") == nil)
    #expect(client("/Users/me/pbs-mackup/.build/debug/pbs-mackup-run") == "/Users/me/pbs-mackup/.build/Helpers/proxmox-backup-client")
    #expect(Identity.app == nil && Identity.bundleID == "me.0x23.pbs-mackup")
}

extension PrivateHomeTests {
@Test func onlyALogInTheLogsFolderIsOpened() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-logs-\(UUID().uuidString)")
    setenv("PBS_MACKUP_HOME", home.path, 1)
    defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
    try Paths.createFolders()
    let folder = Paths.logs
    func opened(_ named: String?) -> String? { Paths.logToOpen(named)?.path }
    func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    // The log named in a run record.
    let log = folder.appendingPathComponent("2026-11-12T140005.log")
    try Data("run success\n".utf8).write(to: log)
    #expect(opened(log.path) == resolved(log))
    // No record, or a log already pruned after 30 days.
    #expect(opened(nil) == nil)
    #expect(opened(folder.appendingPathComponent("2026-10-01T080000.log").path) == nil)

    // A path another program wrote into the state file isn't opened, wherever it points:
    let script = home.appendingPathComponent("elsewhere/run-me.command")
    try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\n".utf8).write(to: script)
    #expect(opened(script.path) == nil)
    #expect(opened("/System/Applications/Calculator.app") == nil)
    #expect(opened(folder.path + "/../../elsewhere/run-me.command") == nil)
    // not a non-log file in the logs folder, a symlink there, or a file in a subfolder,
    try FileManager.default.copyItem(at: script, to: folder.appendingPathComponent("run-me.command"))
    #expect(opened(folder.appendingPathComponent("run-me.command").path) == nil)
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("linked.log"), withDestinationURL: script)
    #expect(opened(folder.appendingPathComponent("linked.log").path) == nil)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("deeper"), withIntermediateDirectories: true)
    try Data().write(to: folder.appendingPathComponent("deeper/a.log"))
    #expect(opened(folder.appendingPathComponent("deeper/a.log").path) == nil)
    // nor a folder named like a log.
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder.log"), withIntermediateDirectories: true)
    #expect(opened(folder.appendingPathComponent("folder.log").path) == nil)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("2026-11-12T150000.log"), withIntermediateDirectories: true)
    #expect(opened(folder.appendingPathComponent("2026-11-12T150000.log").path) == nil)

    // What's opened is a 0600 copy in the preview folder, cleared along with restored previews.
    // Symlinks aren't followed when copying.
    let copy = try Paths.copyToLookAt(log)
    #expect(copy.path.hasPrefix(Paths.preview.path + "/") && copy.lastPathComponent == log.lastPathComponent)
    #expect(try Data(contentsOf: copy) == Data("run success\n".utf8))
    #expect(try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int == 0o600)
    #expect(throws: (any Error).self) { try Paths.copyToLookAt(folder.appendingPathComponent("linked.log")) }
    Paths.emptyPreview()
    #expect(!FileManager.default.fileExists(atPath: copy.path))
}
}
