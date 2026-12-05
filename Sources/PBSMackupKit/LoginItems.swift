import AppKit
import CoreServices
import os

/// The user's "Open at Login" list, via Apple Events to System Events. This needs a one-time
/// Automation consent. Only the app prompts (`permission(ask: true)`); the grant also covers the
/// run tool, which macOS attributes to the app. Runs only check, so they never prompt.
public enum LoginItems {
    public enum Permission: Equatable, Sendable {
        case granted
        case notAsked
        /// Declined, or turned off in System Settings.
        case denied
        case unknown(OSStatus)
    }

    static let systemEvents = "com.apple.systemevents"
    private static let loginItem: DescType = 0x6C6F_6769     // 'logi'
    private static let name: DescType = 0x706E_616D          // 'pnam'
    private static let path: DescType = 0x7070_7468          // 'ppth'
    private static let properties: DescType = 0x7041_4C4C    // 'pALL'

    /// Whether we may send Apple Events to System Events. With `ask`, prompts if not yet asked
    /// and blocks until the user answers.
    public static func permission(ask: Bool) -> Permission {
        guard launchSystemEvents() else { return .unknown(OSStatus(procNotFound)) }
        let target = NSAppleEventDescriptor(bundleIdentifier: systemEvents)
        guard let address = target.aeDesc else { return .unknown(OSStatus(errAEEventFailed)) }
        switch AEDeterminePermissionToAutomateTarget(address, typeWildCard, typeWildCard, ask) {
        case noErr: return .granted
        case OSStatus(errAEEventWouldRequireUserConsent): return .notAsked
        case OSStatus(errAEEventNotPermitted): return .denied
        case let status: return .unknown(status)
        }
    }

    /// User-facing reason login items can't be read (for the manifest and Settings); nil if they can.
    public static func reason(_ permission: Permission) -> String? {
        switch permission {
        case .granted: return nil
        case .notAsked: return "PBS Mackup hasn't been allowed to read login items. Allow it in Settings, under Record login items."
        case .denied: return "PBS Mackup isn't allowed to control System Events. Turn it on in System Settings > Privacy & Security > Automation."
        case .unknown(let status): return "System Events didn't answer (error \(status))."
        }
    }

    /// Reads the list without prompting. Throws if not permitted or System Events takes longer
    /// than `timeout` seconds.
    public static func read(timeout: TimeInterval = 5) throws -> [LoginItem] {
        if let reason = reason(permission(ask: false)) { throw Failure(description: reason) }
        let every = specifier(want: loginItem, form: OSType(formAbsolutePosition),
                              key: NSAppleEventDescriptor(descriptorType: typeAbsoluteOrdinal, bytes: [kAEAll], length: 4)!,
                              from: .null())
        let event = self.event(AEEventID(kAEGetData))
        event.setParam(specifier(want: OSType(cProperty), form: OSType(formPropertyID),
                                 key: NSAppleEventDescriptor(typeCode: properties), from: every), forKeyword: keyDirectObject)
        return parse(try send(event, timeout: timeout))
    }

    public static func add(_ url: URL, timeout: TimeInterval = 5) throws {
        if let reason = reason(permission(ask: false)) { throw Failure(description: reason) }
        let event = self.event(AEEventID(kAECreateElement))
        event.setParam(NSAppleEventDescriptor(typeCode: loginItem), forKeyword: AEKeyword(keyAEObjectClass))
        let values = NSAppleEventDescriptor.record()
        values.setDescriptor(NSAppleEventDescriptor(string: url.path), forKeyword: path)
        event.setParam(values, forKeyword: AEKeyword(keyAEPropData))
        _ = try send(event, timeout: timeout)
    }

    /// What restoring a recorded login item on this Mac would take.
    public enum Restorable: Equatable {
        /// Already in the list.
        case done
        /// App is installed at this URL.
        case add(URL)
        case installFirst
    }

    public static func restorable(_ item: LoginItem, current: [LoginItem], installed: URL?) -> Restorable {
        if contains(current, item) { return .done }
        return installed.map(Restorable.add) ?? .installFirst
    }

    /// Locates the item's app by bundle ID, falling back to the recorded path.
    public static func installed(_ item: LoginItem) -> URL? {
        if let id = item.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return url }
        return FileManager.default.fileExists(atPath: item.path) ? URL(fileURLWithPath: item.path) : nil
    }

    /// Compares by bundle ID when both have one, otherwise by path.
    public static func contains(_ list: [LoginItem], _ item: LoginItem) -> Bool {
        list.contains { present in
            if let wanted = item.bundleID, let found = present.bundleID { return wanted == found }
            return present.path == item.path
        }
    }

    /// Parses the reply to `get properties of every login item` (a list of records). Bundle IDs
    /// are looked up from each path via `bundleID`.
    static func parse(_ reply: NSAppleEventDescriptor,
                      bundleID: (String) -> String? = { Bundle(path: $0)?.bundleIdentifier }) -> [LoginItem] {
        guard reply.numberOfItems > 0 else { return [] }
        return (1...reply.numberOfItems).compactMap { index in
            guard let record = reply.atIndex(index),
                  let path = record.forKeyword(path)?.stringValue, !path.isEmpty else { return nil }
            let name = record.forKeyword(name)?.stringValue ?? (path as NSString).lastPathComponent
            return LoginItem(name: name, bundleID: bundleID(path), path: path)
        }
    }

    // MARK: - Apple Events

    private static func event(_ id: AEEventID) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: AEEventClass(kAECoreSuite), eventID: id,
                               targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: systemEvents),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    private static func specifier(want: DescType, form: OSType, key: NSAppleEventDescriptor,
                                  from container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: want), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: form), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) ?? record
    }

    /// Returns the direct object of the reply; throws System Events' error, if any.
    private static func send(_ event: NSAppleEventDescriptor, timeout: TimeInterval) throws -> NSAppleEventDescriptor {
        let reply: NSAppleEventDescriptor
        do { reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout) } catch {
            throw Failure(description: "System Events didn't answer: \(error.localizedDescription)")
        }
        if let number = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value, number != noErr {
            let text = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString))?.stringValue
            throw Failure(description: "System Events refused: \(text ?? "error \(number)")")
        }
        return reply.paramDescriptor(forKeyword: keyDirectObject) ?? .list()
    }

    /// System Events must be running to reply; sending it an event doesn't launch it.
    private static func launchSystemEvents() -> Bool {
        if !NSRunningApplication.runningApplications(withBundleIdentifier: systemEvents).isEmpty { return true }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: systemEvents) else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        let done = DispatchSemaphore(value: 0)
        let launched = OSAllocatedUnfairLock(initialState: false)
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, _ in
            launched.withLock { $0 = app != nil }
            done.signal()
        }
        return done.wait(timeout: .now() + 5) == .success && launched.withLock { $0 }
    }
}
