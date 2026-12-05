import Foundation
import os

/// Mac settings that live outside the backed-up folders, recorded with every backup
/// (`settings.json`, uploaded as `settings.conf`). One section per kind of setting. Readers
/// ignore unknown sections, so older apps can open newer manifests; bump `format` only for
/// incompatible section changes.
public struct SettingsManifest: Codable, Equatable {
    public static let currentFormat = 1

    public var format: Int
    public var taken: Date
    public var macOS: String
    public var loginItems: Section<LoginItem>

    public init(format: Int = SettingsManifest.currentFormat, taken: Date = Date(),
                macOS: String = SettingsManifest.systemVersion, loginItems: Section<LoginItem>) {
        self.format = format
        self.taken = taken
        self.macOS = macOS
        self.loginItems = loginItems
    }

    /// E.g. `27.2` or `27.2.1`.
    public static var systemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion)" + (version.patchVersion > 0 ? ".\(version.patchVersion)" : "")
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder.iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> SettingsManifest {
        try JSONDecoder.iso8601.decode(SettingsManifest.self, from: data)
    }
}

/// One kind of setting: its items, or why they couldn't be read.
public struct Section<Item: Codable & Equatable>: Codable, Equatable {
    public enum Status: String, Codable, Sendable { case ok, unavailable }

    public var status: Status
    public var reason: String?
    public var items: [Item]

    public static func ok(_ items: [Item]) -> Section { Section(status: .ok, reason: nil, items: items) }
    public static func unavailable(_ reason: String) -> Section { Section(status: .unavailable, reason: reason, items: []) }
}

extension Section: Sendable where Item: Sendable {}

/// An app in the user's "Open at Login" list. The "hidden" flag isn't recorded: macOS ignores
/// it since 13, and System Events always reports false.
public struct LoginItem: Codable, Equatable, Hashable, Sendable {
    public var name: String
    /// Read from the app at `path` when recorded; nil if it had none.
    public var bundleID: String?
    public var path: String

    public init(name: String, bundleID: String?, path: String) {
        self.name = name
        self.bundleID = bundleID
        self.path = path
    }
}

extension SettingsManifest {
    /// Never throws and never prompts for permission. A section that fails or takes longer than
    /// `timeout` seconds is recorded as unavailable with the reason.
    public static func capture(timeout: TimeInterval = 5,
                               loginItems read: @escaping @Sendable () throws -> [LoginItem] = { try LoginItems.read() }) -> SettingsManifest {
        let done = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: Section<LoginItem>.unavailable("System Events didn't answer within \(Int(timeout)) seconds."))
        // Separate thread, so a hung System Events delays the backup by at most `timeout`.
        Thread.detachNewThread {
            let section: Section<LoginItem>
            do { section = .ok(try read()) } catch { section = .unavailable("\(error)") }
            result.withLock { $0 = section }
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
        return SettingsManifest(loginItems: result.withLock { $0 })
    }
}
