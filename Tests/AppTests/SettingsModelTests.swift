@testable import PBSMackupKit
import Testing
@testable import App

// What the settings window's model does with the answers its alerts give it. Nothing here needs
// a server: no repository is entered, so a connection test ends before it asks for one.

/// SwiftUI ends an alert by setting its binding to false right after the action of the button
/// that was clicked. For this alert that empties `unconfirmed`, and whatever the action started
/// as a task only runs afterwards. A fingerprint taken in such a task is gone, and the alert
/// comes back on every click.
@MainActor @Test func trustingAServerKeepsItsFingerprintThoughTheAlertClearsItRightAfter() async {
    let model = SettingsModel()
    let fingerprint = "aa:bb:cc"
    model.unconfirmed = ServerCertificate.Info(fingerprint: fingerprint, trusted: false)

    model.confirmCertificate()      // the action of "Trust This Server"
    model.unconfirmed = nil         // the alert's binding, set to false
    await Task.yield()              // what the action started gets to run

    #expect(model.config.fingerprint == fingerprint)
}
