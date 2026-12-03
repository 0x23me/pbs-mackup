import SwiftUI

/// The Updates tab of the settings window. The two switches are Sparkle's saved choices; the
/// app writes them only when the owner uses a switch here or answers Sparkle's prompt.
struct UpdatesTab: View {
    @ObservedObject var updater: Updater
    /// A full restore is under way: nothing is checked then.
    let restoring: Bool

    var body: some View {
        Form {
            if updater.enabled {
                Section {
                    Toggle("Check for updates automatically", isOn: Binding(
                        get: { updater.checksAutomatically }, set: { updater.setChecksAutomatically($0) }))
                        .accessibilityIdentifier("settings.updates.check")
                    Toggle("Download and install updates automatically", isOn: Binding(
                        get: { updater.checksAutomatically && updater.installsAutomatically }, set: { updater.setInstallsAutomatically($0) }))
                        .disabled(!updater.checksAutomatically)
                        .accessibilityIdentifier("settings.updates.install")
                } footer: {
                    Text("An update is never installed while a backup or a restore runs; it waits until that is done. PBS Mackup looks for updates only while it is open in the menu bar.")
                        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                Section {
                    LabeledContent("Last check", value: Self.lastCheck(updater.lastCheck))
                        .accessibilityIdentifier("settings.updates.lastCheck")
                    if let error = updater.lastError {
                        Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("settings.updates.error")
                    }
                    if let row = updater.row {
                        LabeledContent(row.title, value: row.trailing).accessibilityIdentifier("settings.updates.waiting")
                    }
                    Button("Check Now") { updater.check() }
                        .disabled(!updater.canCheck || restoring)
                        .accessibilityIdentifier("settings.updates.checkNow")
                } footer: {
                    if restoring {
                        Text("PBS Mackup doesn't check for updates while a restore is under way.")
                            .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else {
                Section {
                    Text(updater.problem ?? Self.unavailable).accessibilityIdentifier("settings.updates.unavailable")
                }
            }
        }
        .formStyle(.grouped)
    }

    static let unavailable = "Updates aren't available in this build."

    static func lastCheck(_ date: Date?) -> String {
        date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never"
    }
}
