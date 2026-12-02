import AppKit
import PBSMackupKit
import SwiftUI

/// Setup and settings: where to back up to, what to back up, the encryption key and its
/// recovery copy, and Full Disk Access. Nothing is saved before the server accepted the values.
@MainActor
final class SettingsModel: ObservableObject {
    struct SetupStatus: Decodable {
        let configured: Bool, token: Bool
        let key: KeyStore.Status
    }

    @Published var repository = ""
    @Published var namespace = ""
    @Published var backupID = SettingsModel.defaultBackupID
    /// Empty means: keep the token that is stored.
    @Published var token = ""
    @Published var sources: [String] = []
    /// What to leave out, as the client takes it; see `LeaveOut`.
    @Published var rules: [String] = [] { didSet { recount() } }
    @Published var intervalMinutes = 60
    /// The last measurement of each backed-up folder, and which are being measured now.
    @Published var measured: [String: FolderSizes] = [:] { didSet { recount() } }
    @Published var measuring: Set<String> = []
    /// What the rules make of the measurements; kept because the list is redrawn often.
    @Published private(set) var rows: [String: [LeaveOut.Item]] = [:]
    @Published private(set) var tally = LeaveOut.Tally()
    @Published private(set) var suggestions: [Suggestions.Suggestion] = []
    @Published var expanded: Set<String> = []
    @Published var tab = Tab.backup
    enum Tab { case backup, server, key, beta }
    @Published var status: SetupStatus?
    @Published var fullDiskAccess = FullDiskAccess.granted
    /// Beta features: the Mac Settings layer, see `Config.macSettings`.
    @Published var macSettings = false {
        didSet { if macSettings && loginItems == nil { Task { await checkLoginItems() } } }
    }
    /// Whether a run may read the "Open at Login" list; nil until it was checked.
    @Published var loginItems: LoginItems.Permission?
    @Published var busy = false
    @Published var message = ""
    /// Why the last action on the Encryption Key tab failed; that tab shows it, the others `message`.
    @Published var keyMessage = ""
    /// What the server was last asked about and accepted; Done needs it to be the current values.
    @Published var accepted: Connection?
    struct Connection: Equatable { var repository, namespace, backupID: String, fingerprint: String? }
    var connection: Connection {
        let config = config
        return Connection(repository: config.repository, namespace: config.namespace, backupID: config.backupID,
                          fingerprint: config.fingerprint)
    }
    /// A certificate the client does not accept by itself, waiting for the owner's yes.
    @Published var unconfirmed: ServerCertificate.Info?
    private var confirmedFingerprint: String?
    /// A key made in this window needs a recovery copy before setup can finish.
    @Published var keyIsNew = false
    @Published var recoveryExported = false
    @Published var recoveryConfirmed = false
    /// A key file to import that is locked with a passphrase, while the passphrase is asked
    /// for, and why the last try to unlock it failed. Only ever in memory.
    @Published var lockedKey: Data?
    @Published var passphrase = ""
    @Published var unlockError = ""

    private var stored: Config?
    /// The stored settings are not the ones this app saved: another program wrote config.json.
    @Published private(set) var changedOutside = false

    /// Whether the server takes `name` for a Mac's backups: the letters a to z, digits, `.`, `_`
    /// and `-`, the first neither `.` nor `-`.
    static func isBackupID(_ name: String) -> Bool { Client.isSnapshot("host/\(name)/2026-01-01T00:00:00Z") }

    /// What a first setup calls this Mac's backups: the Mac's name in lower case with dashes for
    /// spaces. Where the server would not take that, it is the words of the name with dashes
    /// between them, so “Felix’s MacBook Pro” is `felixs-macbook-pro`.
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
            stored = config
            repository = config.repository
            namespace = config.namespace
            backupID = config.backupID
            sources = config.sources
            rules = config.excludes
            intervalMinutes = config.interval
            macSettings = config.macSettingsOn
            // Settings that another program wrote are shown, to be looked at, and count for
            // nothing: not the certificate they vouch for, and not as accepted by the server.
            changedOutside = !Seal.holds(config)
            confirmedFingerprint = changedOutside ? nil : config.fingerprint
        } else {
            // A first setup starts with the whole home folder; the list below is for thinning it out.
            sources = [NSHomeDirectory()]
        }
        expanded = Set(sources)
        #if DEBUG
        // For pictures of the window during development, see `Render`: other folders, opened rows, a tab.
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
        default: break
        }
        #endif
        await refreshStatus()
        // What is stored went through the server check before it was saved; see `testConnection`.
        if stored != nil, status?.token == true, !changedOutside { accepted = connection }
        if changedOutside {
            tab = .server
            message = "These settings were changed outside the app. Look through all the tabs, test the connection, then click Done."
        }
        for source in sources {
            if let known = FolderSizes.load(for: source) { measured[source] = known }
            // Sizes drift; a day-old measurement is still good enough to open with.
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

    /// Only while Mac Settings is on: asking launches System Events.
    func checkLoginItems() async {
        #if DEBUG
        if Render.active { return }
        #endif
        loginItems = await Task.detached { LoginItems.permission(ask: false) }.value
    }

    /// Asks the owner, once, to let the app control System Events. The grant also covers the
    /// run tool, which only ever checks it.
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

    /// Leaves an item out, or takes it back in when a rule of its own left it out.
    func toggle(_ item: LeaveOut.Item) {
        switch item.state {
        case .included, .partly:
            let rule = LeaveOut.rule(forPath: item.relative)
            // Rules for single items below it have nothing left to do.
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

    /// Leaves out items picked in an open panel; they have to be inside a backed-up folder.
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

    /// Runs an action and puts why it failed in `message`, or for an action on the key in
    /// `keyMessage`, which is cleared first.
    private func work(onKey: Bool = false, _ body: () async throws -> Void) async {
        busy = true
        defer { busy = false }
        if onKey { keyMessage = "" }
        do { try await body() } catch {
            if onKey { keyMessage = "\(error)" } else { message = "\(error)" }
        }
    }

    /// Checks the certificate, then lets the server judge repository, namespace and token. The
    /// run tool stores the token and the configuration once the server accepted them, and
    /// nothing when it did not.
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
                unconfirmed = certificate      // the alert calls back with the answer
                return
            }
            if certificate.trusted { confirmedFingerprint = nil }
            // As `pbs-mackup-run accept` takes it; `token` only when one was typed in.
            struct Candidate: Encodable { let config: Config, token: String? }
            let asked = connection, checked = config
            _ = try await RunTool.call(["accept"], input: JSONEncoder().encode(Candidate(config: checked, token: token.isEmpty ? nil : token)))
            token = ""
            stored = checked
            changedOutside = false
            accepted = asked
            message = "The server accepted the connection."
            await refreshStatus()
        }
    }

    /// The owner's yes to the certificate in the alert. It has to take the fingerprint before it
    /// returns: the alert empties `unconfirmed` right after its button's action, ahead of any task.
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

    /// Adds folders to back up, and says of each one a run could not back up why it was not added.
    private func add(sources added: [String]) {
        var objections: [String] = []
        for source in added {
            // One at a time: two folders picked together can be in each other's way.
            if let objection = Config.objection(toAdding: source, to: sources) { objections.append(objection); continue }
            sources.append(source)
            expanded.insert(source)
            if let known = FolderSizes.load(for: source) { measured[source] = known }
            measure(source)
        }
        message = objections.joined(separator: " ")
    }

    /// Measures a folder and what is in it. The run tool does it: with Full Disk Access it
    /// can read every folder, which the app itself cannot.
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

    /// `replacing` an existing key: earlier backups then need the old key's recovery copy.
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
            lockedKey = data        // the sheet asks for the passphrase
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

    /// Has the run tool take the passphrase off the key file and store the key without it.
    func unlockKey() async {
        guard let key = lockedKey, !passphrase.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            // As `pbs-mackup-run unlock-key` takes it.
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
        }
        .padding(.top, 10)
        .frame(minWidth: 900, idealWidth: 940, minHeight: 620, idealHeight: 700)
        .safeAreaInset(edge: .bottom) {
            HStack {
                Text(finishHint).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { if model.finish() { dismissWindow(id: "settings") } }
                    .keyboardShortcut(.defaultAction).disabled(!model.canFinish)
            }
            .padding(12)
            .background(.bar)
        }
        .alert("This server's certificate needs your confirmation", isPresented: Binding(
            get: { model.unconfirmed != nil }, set: { if !$0 { model.unconfirmed = nil } })) {
            Button("Trust This Server") { model.confirmCertificate() }
            Button("Cancel", role: .cancel) { model.unconfirmed = nil }
        } message: {
            Text("PBS Mackup cannot verify it with the certificate authorities that macOS ships with. That is so for a certificate the server made for itself, and for one from an authority of your own, even one your Keychain trusts. Compare this fingerprint with the one on the server's dashboard:\n\n\(model.unconfirmed?.fingerprint ?? "")")
        }
        .task { await model.load() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await model.refreshStatus() }      // coming back from System Settings
        }
    }

    private var serverTab: some View {
        Form {
            Section("Server") {
                TextField("Repository", text: $model.repository, prompt: Text("user@realm!token@host:datastore"))
                TextField("Namespace", text: $model.namespace)
                TextField("Name of this Mac's backups", text: $model.backupID)
                SecureField("API token secret", text: $model.token,
                            prompt: Text(model.status?.token == true ? "stored in the Keychain; type to replace" : "paste the secret"))
                HStack {
                    Button("Test Connection") { Task { await model.testConnection() } }
                        .disabled(model.busy || model.repository.isEmpty)
                    if model.busy { ProgressView().controlSize(.small) }
                    Text(model.message).foregroundStyle(model.accepted == nil ? .red : .secondary)
                        .font(.callout).lineLimit(3).fixedSize(horizontal: false, vertical: true)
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
                        Button("Print Paper Key…") { Task { await model.printPaperKey() } }
                        Spacer()
                        // Also with a key in place: putting an earlier key back, say. The run tool
                        // has the owner confirm before one key takes the place of another.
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
                    }
                } else {
                    HStack {
                        Button("Create New Key") { Task { await model.createKey() } }
                        Button("Import Existing Key…") { Task { await model.importKey() } }
                    }
                }
                if !model.keyMessage.isEmpty {
                    Text(model.keyMessage).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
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
