// A small app for Scripts/update-test/run: it updates itself through Sparkle with nobody at the
// screen. Every launch appends "launched <version>" to probe.log next to the app. A copy whose
// Info.plist says ProbeChecks then checks for an update, agrees to everything Sparkle asks,
// and logs what happens; the copy it turns into only logs its launch and quits.
import AppKit
import Sparkle

let log = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("probe.log")

func note(_ text: String) {
    let line = Data((text + "\n").utf8)
    if let file = try? FileHandle(forWritingTo: log) {
        _ = try? file.seekToEnd()
        try? file.write(contentsOf: line)
        try? file.close()
    } else {
        try? line.write(to: log)
    }
}

/// Sparkle's questions, answered the way an owner would who installs every update.
final class Driver: NSObject, SPUUserDriver {
    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {}

    func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        note("found \(appcastItem.displayVersionString)")
        reply(.install)
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        note("nothing newer: \(error.localizedDescription)")
        acknowledgement()
        NSApp.terminate(nil)
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        let error = error as NSError
        let cause = (error.userInfo[NSUnderlyingErrorKey] as? NSError).map { " (\($0.localizedDescription))" } ?? ""
        note("refused: \(error.localizedDescription)\(cause)")
        acknowledgement()
        NSApp.terminate(nil)
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {}
    func showDownloadDidReceiveExpectedContentLength(_ expectedContentLength: UInt64) {}
    func showDownloadDidReceiveData(ofLength length: UInt64) {}
    func showDownloadDidStartExtractingUpdate() { note("downloaded") }
    func showExtractionReceivedProgress(_ progress: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        note("ready to install")
        reply(.install)
    }

    func showInstallingUpdate(withApplicationTerminated applicationTerminated: Bool, retryTerminatingApplication: @escaping () -> Void) {}

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) { acknowledgement() }
    func dismissUpdateInstallation() {}
    func showUpdateInFocus() {}
}

let app = NSApplication.shared
let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
note("launched \(version)")
guard Bundle.main.object(forInfoDictionaryKey: "ProbeChecks") as? Bool == true else { exit(0) }

let driver = Driver()
let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: nil)
do {
    try updater.start()
} catch {
    note("refused: Sparkle did not start: \(error.localizedDescription)")
    exit(1)
}
DispatchQueue.main.async { updater.checkForUpdates() }
// A stuck update ends the probe instead of leaving it running.
DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
    note("refused: nothing happened for two minutes")
    exit(1)
}
app.run()
