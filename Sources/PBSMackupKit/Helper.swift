import Darwin
import Foundation

/// XPC interface the app uses for anything that needs the token or key.
/// The run tool listens as a launchd job (`Identity.helperLabel`) and accepts messages only from
/// the app, verified by macOS via code signature, so other processes can't use it to reach the
/// backups. Run from a terminal, or in an unsigned build (no signature to check), it asks the
/// user for Touch ID or the password instead; see `HelperConnection.checksCaller`.
@objc public protocol HelperProtocol {
    /// Runs one run-tool command with `arguments` as argv and `input` as stdin.
    /// Replies with its stdout, or with the error message.
    func call(_ arguments: [String], input: Data?, reply: @escaping (Data?, String?) -> Void)
}

public enum HelperConnection {
    /// Restricts `connection` to a peer signed by our team as `identifier`, at least
    /// `Signature.lowestVersion` if it has a version; macOS drops anything else.
    /// Returns false if this process no longer matches its own signature; don't use the
    /// connection then.
    /// Unsigned builds have no team to require and accept any peer.
    public static func restrict(_ connection: NSXPCConnection, to identifier: String) -> Bool {
        switch Signature.own {
        case .team(let team):
            guard let requirement = Signature.requirementText(team: team, identifier: identifier,
                                                              fromVersion: Signature.lowestVersion(of: identifier)) else { return false }
            connection.setCodeSigningRequirement(requirement)
            return true
        case .nobody:
            return true
        case .unknown:
            return false
        }
    }

    /// Whether macOS verifies the peer (signed builds only). If not, any process of the user
    /// can connect, so the receiver must ask the user to confirm.
    public static var checksCaller: Bool { checksCaller(signedBy: Signature.own) }

    static func checksCaller(signedBy signer: Signature.Signer) -> Bool {
        if case .team = signer { return true }
        return false
    }
}

/// Display name of the calling process, for the confirmation prompt.
/// The name is chosen by whoever built the program, so it proves nothing; the prompt only
/// establishes that the caller is not the app.
public enum Asker {
    /// Nil for launchd (pid 1, parent of everything, names nobody) and for exited processes.
    public static func name(of pid: pid_t) -> String? {
        guard pid > 1 else { return nil }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return name(path: String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self))
    }

    /// The outermost enclosing `.app` name (as shown in Finder and the Dock), since a nested
    /// helper app belongs to its parent. Otherwise the path, with ~ for home.
    public static func name(path: String) -> String {
        if let app = path.split(separator: "/").first(where: { $0.hasSuffix(".app") && $0.count > 4 }) {
            return String(app.dropLast(4))
        }
        return (path as NSString).abbreviatingWithTildeInPath
    }
}

/// Processes the user has already confirmed in an unsigned build's helper, so the app isn't
/// asked about on every call. Keyed by pid plus start time, since pids are reused.
public struct ConfirmedCallers {
    private struct Process: Hashable { let pid: pid_t, seconds: UInt64, microseconds: UInt64 }
    private var confirmed: Set<Process> = []

    public init() {}

    private static func process(_ pid: pid_t) -> Process? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Process(pid: pid, seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }

    public func holds(_ pid: pid_t) -> Bool {
        ConfirmedCallers.process(pid).map(confirmed.contains) ?? false
    }

    /// Marks `pid` as confirmed and drops entries for exited processes.
    public mutating func note(_ pid: pid_t) {
        confirmed = confirmed.filter { ConfirmedCallers.process($0.pid) == $0 }
        if let process = ConfirmedCallers.process(pid) { confirmed.insert(process) }
    }
}
