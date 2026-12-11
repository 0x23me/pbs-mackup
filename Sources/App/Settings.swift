import AppKit
import PBSMackupKit
import SwiftUI

/// Setup and settings: server, folders, encryption key and recovery copy, Full Disk Access.
/// Nothing is saved until the server accepts the connection.
@MainActor
final class SettingsModel: ObservableObject {
    struct SetupStatus: Decodable {
        let configured: Bool, token: Bool
        let key: KeyStore.Status
    }

    @Published var repository = ""
    @Published var namespace = ""
    @Published var backupID = SettingsModel.defaultBackupID
    /// Empty keeps the stored token.
    @Published var token = ""
    @Published var sources: [String] = []
    /// Exclude rules in client syntax; see `LeaveOut`.
    @Published var rules: [String] = [] { didSet { recount() } }
    @Published var intervalMinutes = 60
    /// Latest measurement per backed-up folder, and the folders being measured now.
    @Published var measured: [String: FolderSizes] = [:] { didSet { recount() } }
    @Published var measuring: Set<String> = []
    /// Rules applied to the measurements; cached because the list redraws often.
    @Published private(set) var rows: [String: [LeaveOut.Item]] = [:]
    @Published private(set) var tally = LeaveOut.Tally()
    @Published private(set) var suggestions: [Suggestions.Suggestion] = []
    @Published var expanded: Set<String> = []
    @Published var tab = Tab.backup
    enum Tab { case backup, server, key, beta, updates, about }
    @Published var status: SetupStatus?
    @Published var fullDiskAccess = FullDiskAccess.granted
    /// Beta: the Mac Settings layer, see `Config.macSettings`.
    @Published var macSettings = false {
        didSet { if macSettings && loginItems == nil { Task { await checkLoginItems() } } }
    }
    /// Whether a run may read the "Open at Login" list; nil until checked.
    @Published var loginItems: LoginItems.Permission?
    @Published var busy = false
    @Published var message = ""
    /// Error shown on the Encryption Key tab; other tabs use `message`.
    @Published var keyMessage = ""
    /// Last connection the server accepted; Done requires it to match the current values.
    @Published var accepted: Connection?
    struct Connection: Equatable { var repository, namespace, backupID: String, fingerprint: String? }
    var connection: Connection {
        let config = config
        return Connection(repository: config.repository, namespace: config.namespace, backupID: config.backupID,
                          fingerprint: config.fingerprint)
    }
    /// Untrusted server certificate awaiting the user's confirmation.
    @Published var unconfirmed: ServerCertificate.Info?
    private var confirmedFingerprint: String?
    /// Set once the server accepts a connection while this Mac has no key: asks the user to
    /// create or import one, which they could otherwise only find on the Encryption Key tab.
    @Published var offeringKey = false
    /// A key created here needs a recovery copy before setup can finish.
    @Published var keyIsNew = false
    @Published var recoveryExported = false
    @Published var recoveryConfirmed = false
    /// Passphrase-protected key file being imported, plus the passphrase prompt state and last
    /// unlock error. Memory only.
    @Published var lockedKey: Data?
    @Published var passphrase = ""
    @Published var unlockError = ""

    /// The app's own saved (sealed) config, which `config` builds on. It's the only source for
    /// settings the window doesn't show (e.g. sample-check count, running without a snapshot).
    /// Nil if another process wrote config.json, so Done never seals values the user didn't see.
    private var stored: Config?
    /// config.json was written by another process, not this app.
    @Published private(set) var changedOutside = false

    /// Valid backup ID: a–z, digits, `.`, `_`, `-`; must not start with `.` or `-`.
    static func isBackupID(_ name: String) -> Bool { Client.isSnapshot("host/\(name)/2026-01-01T00:00:00Z") }

    /// Default backup ID: the Mac's name, lowercased, spaces as dashes. If that's invalid, the
    /// name's ASCII words joined by dashes: “Felix’s MacBook Pro” becomes `felixs-macbook-pro`.
    static var defaultBackupID: String {
        let name = (Host.current().localizedName ?? "").lowercased()
        let plain = name.replacingOccurrences(of: " ", with: "-")
        if isBackupID(plain) { return plain }
        let words = name.folding(options: .diacriticInsensitive, locale: nil).filter { !"'’".contains($0) }
            .split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return words.isEmpty ? "mac" : words.joined(separator: "-")
    }

    var config: Config {
        var config = stored ?? Config(repository: "", namespace: "", backupID: "", sources: [])
        config.repository = repository.trimmingCharacters(in: .whitespaces)
        config.namespace = namespace.trimmingCharacters(in: .whitespaces)
        config.backupID = backupID.trimmingCharacters(in: .whitespaces)
        config.sources = sources
        config.excludes = rules
        config.intervalMinutes = intervalMinutes == 60 ? nil : intervalMinutes
        config.fingerprint = confirmedFingerprint
        config.macSettings = macSettings ? true : nil
        return config
    }

    var canFinish: Bool {
        accepted == connection && token.isEmpty && status?.key.present == true && status?.key.foreign != true && !sources.isEmpty
            && (!keyIsNew || (recoveryExported && recoveryConfirmed))
    }

    func load() async {
        if let config = try? Config.load() {
            repository = config.repository
            namespace = config.namespace
            backupID = config.backupID
            sources = config.sources
            rules = config.excludes
            intervalMinutes = config.interval
            macSettings = config.macSettingsOn
            // A config written by another process is shown for review but trusted for nothing:
            // not its fingerprint, not as server-accepted, and hidden settings start at defaults.
            changedOutside = !Seal.holds(config)
            stored = changedOutside ? nil : config
            confirmedFingerprint = stored?.fingerprint
        } else {
            // First setup backs up the whole home folder; the user trims it from there.
            sources = [NSHomeDirectory()]
        }
        expanded = Set(sources)
        #if DEBUG
        // Screenshot overrides (see `Render`): folders, expanded rows, initial tab.
        if let override = ProcessInfo.processInfo.environment["PBS_MACKUP_RENDER_SOURCES"] {
            sources = override.components(separatedBy: ":")
            expanded = Set(sources)
        }
        for path in ProcessInfo.processInfo.environment["PBS_MACKUP_RENDER_EXPAND"]?.components(separatedBy: ":") ?? [] {
            expanded.insert(sources[0] + "\u{0}" + path)
        }
        switch CommandLine.arguments.last {
        case "server": tab = .server
        case "key": tab = .key
        case "beta": tab = .beta
        case "beta-on": tab = .beta; macSettings = true; loginItems = .granted
        case "updates": tab = .updates
        case "about": tab = .about
        default: break
        }
        #endif
        await refreshStatus()
        // A stored config already passed the server check (see `testConnection`).
        if stored != nil, status?.token == true, !changedOutside { accepted = connection }
        if changedOutside {
            tab = .server
            message = "These settings were changed outside the app. Look through all the tabs, test the connection, then click Done."
        }
        for source in sources {
            if let known = FolderSizes.load(for: source) { measured[source] = known }
            // Re-measure if older than a day.
            if measured[source].map({ $0.measured < Date().addingTimeInterval(-86400) }) ?? true { measure(source) }
        }
    }

    func refreshStatus() async {
        #if DEBUG
        if Render.active { return }
        #endif
        status = try? await RunTool.decode(SetupStatus.self, ["setup-status"])
        fullDiskAccess = FullDiskAccess.granted
        if macSettings { await checkLoginItems() }
    }

    /// Only call while Mac Settings is on: checking launches System Events.
    func checkLoginItems() async {
        #if DEBUG
        if Render.active { return }
        #endif
        loginItems = await Task.detached { LoginItems.permission(ask: false) }.value
    }

    /// Prompts once for permission to control System Events. The grant also covers the run
    /// tool, which only checks it.
    func allowLoginItems() async {
        loginItems = await Task.detached { LoginItems.permission(ask: true) }.value
    }

    private func recount() {
        var rows: [String: [LeaveOut.Item]] = [:]
        var tally = LeaveOut.Tally()
        var suggestions: [Suggestions.Suggestion] = []
        for (source, sizes) in measured where sources.contains(source) {
            rows[source] = LeaveOut.items(sizes, rules: rules)
            let one = LeaveOut.tally(sizes, rules: rules)
            tally.backedUp += one.backedUp; tally.byRules += one.byRules
            tally.automatic += one.automatic; tally.shared += one.shared
            for suggestion in Suggestions.find(in: sizes, rules: rules) where !suggestions.contains(where: { $0.rule == suggestion.rule }) {
                suggestions.append(suggestion)
            }
        }
        self.rows = rows
        self.tally = tally
        self.suggestions = suggestions.sorted { $0.bytes > $1.bytes }
    }

    /// Excludes an item, or re-includes it if its own rule excluded it.
    func toggle(_ item: LeaveOut.Item) {
        switch item.state {
        case .included, .partly:
            let rule = LeaveOut.rule(forPath: item.relative)
            // Drop path rules below it; they're now redundant.
            rules = rules.filter { LeaveOut.path(of: $0).map { !$0.hasPrefix(item.relative + "/") } ?? true } + [rule]
        case .leftOut(let rule, own: true):
            rules.removeAll { $0 == rule }
        default:
            break
        }
    }

    func add(rule: String) {
        let rule = rule.trimmingCharacters(in: .whitespaces)
        if !rule.isEmpty, !rules.contains(rule) { rules.append(rule) }
    }

    /// Excludes items picked in an open panel; they must be inside a backed-up folder.
    func leaveOutChosen() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = "Leave Out"
        panel.directoryURL = sources.first.map { URL(fileURLWithPath: $0) }
        guard panel.runModal() == .OK else { return }
        message = ""
        for url in panel.urls {
            guard let source = sources.first(where: { url.path.hasPrefix($0 + "/") }) else {
                message = "\(url.lastPathComponent) is not inside a folder that is backed up."
                continue
            }
            add(rule: LeaveOut.rule(forPath: String(url.path.dropFirst(source.count + 1))))
        }
    }

    func remove(source: String) {
        sources.removeAll { $0 == source }
        measured[source] = nil
    }

    /// Runs `body`, putting any error in `message`, or in `keyMessage` (cleared first) if `onKey`.
    private func work(onKey: Bool = false, _ body: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        if onKey { keyMessage = "" }
        do { try await body() } catch {
            if onKey { keyMessage = "\(error)" } else { message = "\(error)" }
        }
    }

    /// Checks the certificate, then has the server validate repository, namespace and token.
    /// The run tool stores token and config only if the server accepts them.
    func testConnection() async {
        accepted = nil
        message = ""
        let candidate = config
        guard let server = candidate.server else { message = "The repository should look like user@realm!token@host:datastore."; return }
        guard SettingsModel.isBackupID(candidate.backupID) else {
            message = "The name of this Mac's backups can only have the letters a to z, digits, “.”, “_” and “-”, and cannot begin with “.” or “-”."
            return
        }
        await work {
            guard let certificate = await ServerCertificate.fetch(host: server.host, port: server.port) else {
                throw Failure(description: "The server \(server.host) is not reachable.")
            }
            if !certificate.trusted && certificate.fingerprint != confirmedFingerprint {
                unconfirmed = certificate      // shows the alert; confirming retries
                return
            }
            if certificate.trusted { confirmedFingerprint = nil }
            // Input format of `pbs-mackup-run accept`; `token` only if one was entered.
            struct Candidate: Encodable { let config: Config, token: String? }
            let asked = connection, checked = config
            _ = try await RunTool.call(["accept"], input: JSONEncoder().encode(Candidate(config: checked, token: token.isEmpty ? nil : token)))
            token = ""
            stored = checked
            changedOutside = false
            accepted = asked
            message = "The server accepted the connection."
            await refreshStatus()
            if status?.key.present == false { offeringKey = true }
        }
    }

    /// Must run inside the alert button's action: the alert clears `unconfirmed` right after it.
    func confirmCertificate() {
        confirmedFingerprint = unconfirmed?.fingerprint
        unconfirmed = nil
        Task { await testConnection() }
    }

    func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Back Up"
        guard panel.runModal() == .OK else { return }
        add(sources: panel.urls.map(\.path))
    }

    func add(source: String) { add(sources: [source]) }

    /// Adds folders to back up; reports why any that a run couldn't back up were rejected.
    private func add(sources added: [String]) {
        var objections: [String] = []
        for source in added {
            // Check against `sources` one at a time: two picked folders may conflict (e.g. nested).
            if let objection = Config.objection(toAdding: source, to: sources) { objections.append(objection); continue }
            sources.append(source)
            expanded.insert(source)
            if let known = FolderSizes.load(for: source) { measured[source] = known }
            measure(source)
        }
        message = objections.joined(separator: " ")
    }

    /// Measures a folder via the run tool, which has Full Disk Access and can read every folder;
    /// the app can't.
    func measure(_ source: String) {
        guard !measuring.contains(source) else { return }
        #if DEBUG
        if Render.active { return }
        #endif
        measuring.insert(source)
        Task {
            do {
                _ = try await RunTool.call(["sizes", source])
                if sources.contains(source), let sizes = FolderSizes.load(for: source) { measured[source] = sizes }
            } catch { message = "\(error)" }
            measuring.remove(source)
        }
    }

    @Published var confirmingReplacement = false

    /// With `replacing`, earlier backups then need the old key's recovery copy.
    func createKey(replacing: Bool = false) async {
        await work(onKey: true) {
            _ = try await RunTool.call(["create-key"] + (replacing ? ["--replace"] : []))
            keyIsNew = true
            recoveryExported = false
            recoveryConfirmed = false
            await refreshStatus()
        }
    }

    func importKey() async {
        let panel = NSOpenPanel()
        panel.message = "Choose the recovery copy of your encryption key."
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else { return }
        if KeyStore.isLocked(data) {
            lockedKey = data        // shows the passphrase sheet
            passphrase = ""
            unlockError = ""
            return
        }
        await work(onKey: true) {
            _ = try await RunTool.call(["set-key"], input: data)
            keyIsNew = false
            await refreshStatus()
        }
    }

    /// Has the run tool decrypt the key file and store the key without a passphrase.
    func unlockKey() async {
        guard let key = lockedKey, !passphrase.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            // Input format of `pbs-mackup-run unlock-key`.
            struct Locked: Encodable { let key: String, passphrase: String }
            let input = try JSONEncoder().encode(Locked(key: String(decoding: key, as: UTF8.self), passphrase: passphrase))
            _ = try await RunTool.call(["unlock-key"], input: input)
            cancelUnlock()
            keyIsNew = false
            await refreshStatus()
        } catch {
            unlockError = "\(error)"
            passphrase = ""
        }
    }

    func cancelUnlock() {
        lockedKey = nil
        passphrase = ""
        unlockError = ""
    }

    func saveRecoveryFile() async {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "pbs-backup-key-\(backupID).json"
        panel.message = "Keep this file somewhere other than this Mac, for example in your password manager."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        await work(onKey: true) {
            _ = try await RunTool.call(["export-key", url.path])
            recoveryExported = true
        }
    }

    func printPaperKey() async {
        await work(onKey: true) {
            let text = try await RunTool.decode([String: String].self, ["paper-key"])["text"] ?? ""
            let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 720))
            view.font = .monospacedSystemFont(ofSize: 9, weight: .regular)
            view.string = text
            if NSPrintOperation(view: view).run() { recoveryExported = true }
        }
    }

    func finish() -> Bool {
        do { try config.save(); return true } catch { message = "\(error)"; return false }
    }
}

struct SettingsView: View {
    @StateObject private var model = SettingsModel()
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        TabView(selection: $model.tab) {
            WhatToBackUpView(model: model)
                .tabItem { Text("What to Back Up") }.tag(SettingsModel.Tab.backup)
            serverTab
                .tabItem { Text("Server") }.tag(SettingsModel.Tab.server)
            keyTab
                .tabItem { Text("Encryption Key") }.tag(SettingsModel.Tab.key)
            betaTab
                .tabItem { Text("Beta Features") }.tag(SettingsModel.Tab.beta)
            UpdatesTab(updater: .shared, restoring: FullRestore.underWay)
                .tabItem { Text("Updates") }.tag(SettingsModel.Tab.updates)
            AboutTab()
                .tabItem { Text("About") }.tag(SettingsModel.Tab.about)
        }
        .padding(.top, 10)
        .frame(minWidth: 900, idealWidth: 940, minHeight: 620, idealHeight: 700)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text(finishHint).font(.callout).foregroundStyle(.secondary).accessibilityIdentifier("settings.finishHint")
                Spacer()
                Button("Done") { if model.finish() { dismissWindow(id: "settings") } }
                    .keyboardShortcut(.defaultAction).disabled(!model.canFinish)
                    .accessibilityIdentifier("settings.done")
            }
            .padding(12)
            .background(.bar)
        }
        .alert("This server's certificate needs your confirmation", isPresented: Binding(
            get: { model.unconfirmed != nil }, set: { if !$0 { model.unconfirmed = nil } })) {
            Button("Trust This Server") { model.confirmCertificate() }.accessibilityIdentifier("trustServer")
            Button("Cancel", role: .cancel) { model.unconfirmed = nil }
        } message: {
            Text("PBS Mackup cannot verify it with the certificate authorities that macOS ships with. That is so for a certificate the server made for itself, and for one from an authority of your own, even one your Keychain trusts. Compare this fingerprint with the one on the server's dashboard:\n\n\(model.unconfirmed?.fingerprint ?? "")")
        }
        .alert("Create an encryption key?", isPresented: $model.offeringKey) {
            Button("Create New Key") { model.tab = .key; Task { await model.createKey() } }
                .accessibilityIdentifier("keyPrompt.create")
            Button("Import Existing Key…") { model.tab = .key; Task { await model.importKey() } }
            Button("Not Now", role: .cancel) {}
        } message: {
            Text("Backups are encrypted on this Mac, and it has no key yet. Create a new one, or import the recovery copy of the key that this Mac's backups already use.")
        }
        .task { await model.load() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshStatus() }      // back from System Settings
        }
    }

    private var serverTab: some View {
        Form {
            Section("Server") {
                TextField("Repository", text: $model.repository, prompt: Text("user@realm!token@host:datastore"))
                    .accessibilityIdentifier("settings.repository")
                TextField("Namespace", text: $model.namespace).accessibilityIdentifier("settings.namespace")
                TextField("Name of this Mac's backups", text: $model.backupID).accessibilityIdentifier("settings.backupName")
                SecureField("API token secret", text: $model.token,
                            prompt: Text(model.status?.token == true ? "stored in the Keychain; type to replace" : "paste the secret"))
                    .accessibilityIdentifier("settings.token")
                HStack {
                    Button("Test Connection") { Task { await model.testConnection() } }
                        .disabled(model.busy || model.repository.isEmpty)
                        .accessibilityIdentifier("settings.testConnection")
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(model.message).foregroundStyle(model.accepted == nil ? .red : .secondary)
                        .font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.message")
                }
            }

            Section {
                LabeledContent("Full Disk Access", value: model.fullDiskAccess ? "On" : "Off")
                if !model.fullDiskAccess {
                    Button("Open Full Disk Access Settings") { StatusModel.openFullDiskAccess() }
                }
            } header: {
                Text("Permission")
            } footer: {
                Text("A backup reads from a frozen snapshot of the disk, so files cannot change halfway through. macOS only lets an app mount that snapshot, and read Mail, Messages or Photos, with Full Disk Access. Without it the folders are read as they are.")
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    private var betaTab: some View {
        Form {
            Section {
                Toggle("Mac Settings", isOn: $model.macSettings)
            } footer: {
                Text("Features still being tried out. Backing up and restoring your files works the same whether they are on or off.\n\nMac Settings records settings that live outside your home folder with each backup, so a restored or new Mac can get them back. So far that's the apps that open at login: the Backups window shows them under Mac Settings…, and after a home restore the app offers to add them back.")
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.macSettings {
                Section {
                    LabeledContent("Record login items", value: loginItemsText)
                    switch model.loginItems {
                    case .notAsked?: Button("Allow…") { Task { await model.allowLoginItems() } }
                    case .denied?: Button("Open Automation Settings") { StatusModel.openAutomation() }
                    default: EmptyView()
                    }
                } header: {
                    Text("Permission")
                } footer: {
                    Text("Login items are read through System Events, which macOS lets PBS Mackup control only once you agree. Without it, backups go on without the list.")
                        .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var loginItemsText: String {
        switch model.loginItems {
        case nil: return "Checking…"
        case .granted?: return "On"
        case .notAsked?: return "Not allowed yet"
        case .denied?: return "Off"
        case .unknown(let status)?: return "Unknown (error \(status))"
        }
    }

    private var keyTab: some View {
        Form {
            Section {
                if let key = model.status?.key, key.present {
                    LabeledContent("Key", value: key.fingerprint.map { String($0.prefix(23)) } ?? "stored")
                    if key.foreign {
                        Text("This key was not put into the Keychain by this app, so no backup uses it. Import the recovery copy of your own key.")
                            .foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        Button("Import Existing Key…") { Task { await model.importKey() } }
                    }
                    HStack {
                        Button("Save Recovery File…") { Task { await model.saveRecoveryFile() } }
                            .accessibilityIdentifier("settings.saveRecoveryFile")
                        Button("Print Paper Key…") { Task { await model.printPaperKey() } }
                        Spacer()
                        // Offered even with a key present (e.g. to restore an earlier key). The
                        // run tool asks for confirmation before replacing a key.
                        if !key.foreign { Button("Import Existing Key…") { Task { await model.importKey() } } }
                        Button("Replace Key…", role: .destructive) { model.confirmingReplacement = true }
                    }
                    .confirmationDialog("Replace the encryption key?", isPresented: $model.confirmingReplacement) {
                        Button("Replace Key", role: .destructive) { Task { await model.createKey(replacing: true) } }
                    } message: {
                        Text("New backups will use a new key. Earlier backups can then only be read with the recovery copy of the current key, so save that first if you still want them.")
                    }
                    if model.keyIsNew {
                        Toggle("I stored the recovery copy somewhere other than this Mac", isOn: $model.recoveryConfirmed)
                            .disabled(!model.recoveryExported)
                            .accessibilityIdentifier("settings.recoveryStored")
                    }
                } else {
                    HStack {
                        Button("Create New Key") { Task { await model.createKey() } }.accessibilityIdentifier("settings.createKey")
                        Button("Import Existing Key…") { Task { await model.importKey() } }
                    }
                }
                if !model.keyMessage.isEmpty {
                    Text(model.keyMessage).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("settings.keyMessage")
                }
            } header: {
                Text("Encryption key")
            } footer: {
                Text("Backups are encrypted on this Mac. The key is random, not a password: the app makes it and keeps it in your Keychain, so backups run without asking. The recovery copy is the only other copy. Without the key or that copy nobody can read the backups, you included. On a new Mac, import the recovery copy.")
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: Binding(get: { model.lockedKey != nil }, set: { if !$0 { model.cancelUnlock() } })) {
            passphraseSheet
        }
    }

    private var passphraseSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This key file has a passphrase").font(.headline)
            Text("Type it once. The key is then stored without it and the Keychain protects it, so that a backup that runs by itself can use it. The file keeps its passphrase.")
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Passphrase", text: $model.passphrase)
                .onSubmit { Task { await model.unlockKey() } }
            if !model.unlockError.isEmpty {
                Text(model.unlockError).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel", role: .cancel) { model.cancelUnlock() }.keyboardShortcut(.cancelAction)
                Button("Import Key") { Task { await model.unlockKey() } }
                    .keyboardShortcut(.defaultAction).disabled(model.busy || model.passphrase.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private var finishHint: String {
        if model.sources.isEmpty { return "Add at least one folder to back up." }
        if model.status?.key.present != true { return "Create or import an encryption key, under Encryption Key." }
        if model.status?.key.foreign == true { return "Import the recovery copy of your own key, under Encryption Key." }
        if model.keyIsNew && !model.recoveryExported { return "Save or print the recovery copy of the new key, under Encryption Key." }
        if model.keyIsNew && !model.recoveryConfirmed { return "Confirm that the recovery copy is stored, under Encryption Key." }
        if !model.token.isEmpty || model.accepted != model.connection { return "Test the connection, under Server." }
        return ""
    }
}
