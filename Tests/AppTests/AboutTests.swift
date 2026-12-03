import Foundation
import Testing
@testable import App

// The About tab: what it says of the app and of the client inside, from the Info.plist.

private let commit = "80733e721221adb128ce9bce8bb2f7a285608554"

@Test func aboutNamesTheAppAndTheClient() {
    let info = AboutInfo(["CFBundleShortVersionString": "0.8.1", "PBSMackupClientVersion": "4.2.15", "PBSMackupClientCommit": commit])
    #expect(info.app == "0.8.1")
    #expect(info.client == "4.2.15 (80733e7)")
    #expect(info.clientSource == URL(string: "https://github.com/0x23me/proxmox-backup-macos/tree/\(commit)"))
}

@Test func aClientBuiltFromChangedFilesSaysSoAndHasNoSourceLink() {
    let info = AboutInfo(["PBSMackupClientVersion": "4.2.15", "PBSMackupClientCommit": commit + "-dirty"])
    #expect(info.client == "4.2.15 (80733e7, with local changes)")
    #expect(info.clientSource == nil)
}

@Test func aboutSaysWhatItDoesNotKnow() {
    // Run without a bundle, as the tests and `swift run` do.
    #expect(AboutInfo([:]).app == "Development build")
    #expect(AboutInfo([:]).client == "Unknown")
    #expect(AboutInfo([:]).clientSource == nil)
    #expect(AboutInfo(["PBSMackupClientVersion": "4.2.15"]).client == "4.2.15")
    #expect(AboutInfo(["PBSMackupClientCommit": commit]).client == "80733e7")
    #expect(AboutInfo(["CFBundleShortVersionString": "", "PBSMackupClientVersion": ""]) == AboutInfo([:]))
    // Only a full commit ID becomes a link.
    for wrong in ["80733e7", "main", commit + "/../..", String(repeating: "z", count: 40)] {
        #expect(AboutInfo(["PBSMackupClientCommit": wrong]).clientSource == nil, "\(wrong)")
    }
}

@Test func aboutIsATabOfItsOwn() {
    #expect(SettingsModel.Tab.about != SettingsModel.Tab.updates)
}
