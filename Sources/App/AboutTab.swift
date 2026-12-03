import AppKit
import SwiftUI

/// What the About tab shows: this app's version and the client it carries. `Scripts/bundle.sh`
/// writes both into the app's Info.plist, the client's as the client itself reports it, so
/// nothing is started to show them. A build run without a bundle has neither.
struct AboutInfo: Equatable {
    /// CFBundleShortVersionString.
    var version: String?
    /// The client's version, like "4.2.15".
    var clientVersion: String?
    /// The commit of 0x23me/proxmox-backup-macos the client says it was built from, with
    /// "-dirty" at the end when files differed from it.
    var clientCommit: String?

    static let current = AboutInfo(Bundle.main.infoDictionary ?? [:])

    init(_ info: [String: Any]) {
        func plain(_ key: String) -> String? {
            (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        version = plain("CFBundleShortVersionString")
        clientVersion = plain("PBSMackupClientVersion")
        clientCommit = plain("PBSMackupClientCommit")
    }

    var app: String { version ?? "Development build" }

    /// "4.2.15 (80733e7)"; the commit alone, or the version alone, when that is all there is.
    var client: String {
        let commit = clientCommit.map { commit in
            let changed = commit.hasSuffix("-dirty")
            return String(commit.prefix(7)) + (changed ? ", with local changes" : "")
        }
        switch (clientVersion, commit) {
        case (let version?, let commit?): return "\(version) (\(commit))"
        case (let version?, nil): return version
        case (nil, let commit?): return commit
        case (nil, nil): return "Unknown"
        }
    }

    /// The client's source at the commit it was built from; none for a commit with local changes
    /// or anything that isn't a full commit ID.
    var clientSource: URL? {
        guard let commit = clientCommit, commit.count == 40, commit.allSatisfy({ $0.isHexDigit }) else { return nil }
        return URL(string: "https://github.com/0x23me/proxmox-backup-macos/tree/\(commit)")
    }

    static let project = URL(string: "https://github.com/0x23me/pbs-mackup")!
    /// THIRD_PARTY.md as the bundle carries it.
    static var licenses: URL? { Bundle.main.url(forResource: "THIRD_PARTY", withExtension: "md") }
}

/// The About tab of the settings window.
struct AboutTab: View {
    var info = AboutInfo.current

    var body: some View {
        Form {
            Section {
                LabeledContent("PBS Mackup", value: info.app)
                    .accessibilityIdentifier("settings.about.version")
                LabeledContent("Proxmox Backup client", value: info.client)
                    .accessibilityIdentifier("settings.about.client")
            } footer: {
                Text("The client is the program inside PBS Mackup that talks to the server. It is Proxmox's backup client with changes for macOS. PBS Mackup is not a Proxmox product.")
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                Link("PBS Mackup on GitHub", destination: AboutInfo.project)
                    .accessibilityIdentifier("settings.about.project")
                if let source = info.clientSource {
                    Link("Source of this client", destination: source)
                        .accessibilityIdentifier("settings.about.clientSource")
                }
                if let licenses = AboutInfo.licenses {
                    Button("Licenses") { NSWorkspace.shared.open(licenses) }
                        .buttonStyle(.link)
                        .accessibilityIdentifier("settings.about.licenses")
                }
            }
        }
        .formStyle(.grouped)
        .textSelection(.enabled)
    }
}
