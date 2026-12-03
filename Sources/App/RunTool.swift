import Foundation
import os
import PBSMackupKit

/// Anything that needs the token or the key goes through pbs-mackup-run, which owns the Keychain
/// items; the app never reads them. Calls go over the helper job's XPC connection, where macOS
/// checks both ends' code signatures.
enum RunTool {
    /// Calls in flight. An update isn't installed under one: the relaunch would end, for
    /// example, a restore of files from the Backups window.
    static var inFlight: Int { counter.withLock { $0 } }
    private static let counter = OSAllocatedUnfairLock(initialState: 0)

    /// Runs one run-tool command, with `input` as its stdin, and returns its output.
    static func call(_ arguments: [String], input: Data? = nil) async throws -> Data {
        counter.withLock { $0 += 1 }
        defer {
            counter.withLock { $0 -= 1 }
            DispatchQueue.main.async { Updater.shared.activityChanged() }
        }
        #if DEBUG
        return try await start(arguments, input: input)
        #else
        return try await ask(arguments, input: input)
        #endif
    }

    static func decode<T: Decodable>(_ type: T.Type, _ arguments: [String], input: Data? = nil) async throws -> T {
        try JSONDecoder.iso8601.decode(type, from: try await call(arguments, input: input))
    }

    /// Resumes the continuation at most once: both a reply and the connection error can arrive.
    private final class Answer: @unchecked Sendable {
        private var waiting: CheckedContinuation<Data, Error>?
        private let lock = NSLock()

        init(_ waiting: CheckedContinuation<Data, Error>) { self.waiting = waiting }

        func give(_ result: Result<Data, Error>) {
            lock.lock()
            let waiting = self.waiting
            self.waiting = nil
            lock.unlock()
            waiting?.resume(with: result)
        }
    }

    private static func ask(_ arguments: [String], input: Data?) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let answer = Answer(continuation)
            let connection = NSXPCConnection(machServiceName: Identity.helperLabel)
            connection.remoteObjectInterface = NSXPCInterface(with: HelperProtocol.self)
            guard HelperConnection.restrict(connection, to: Identity.toolIdentifier) else {
                return answer.give(.failure(Failure(description: "This app no longer matches its own signature. Install it again.")))
            }
            connection.resume()
            let helper = connection.remoteObjectProxyWithErrorHandler { error in
                answer.give(.failure(Failure(description: "The run tool did not answer: \(error.localizedDescription)")))
                connection.invalidate()
            } as? HelperProtocol
            guard let helper else {
                connection.invalidate()
                return answer.give(.failure(Failure(description: "The run tool cannot be asked.")))
            }
            helper.call(arguments, input: input) { data, error in
                if let data { answer.give(.success(data)) }
                else { answer.give(.failure(Failure(description: error ?? "The run tool gave no answer."))) }
                connection.invalidate()
            }
        }
    }

    /// Debug builds have no helper job, so they launch the run tool directly. `PBS_MACKUP_APP`
    /// tells it to skip its confirmation prompt; only a debug build of the tool honours it.
    private static func start(_ arguments: [String], input: Data?) async throws -> Data {
        guard let tool = Bundle.main.url(forAuxiliaryExecutable: "pbs-mackup-run") else {
            throw Failure(description: "pbs-mackup-run is missing from the app.")
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                // Not `Process`: it would re-normalize accented paths from the Backups window,
                // and the client would no longer find them.
                do {
                    let environment = ProcessInfo.processInfo.environment.merging(["PBS_MACKUP_APP": "1"]) { $1 }
                    let result = try Child(tool, arguments, environment: environment, input: input.map { [0: $0] } ?? [:]).finish()
                    if result.status == 0 { continuation.resume(returning: result.output) }
                    else {
                        let text = String(decoding: result.errors.isEmpty ? result.output : result.errors, as: UTF8.self)
                        continuation.resume(throwing: Failure(description: text.trimmingCharacters(in: .whitespacesAndNewlines)))
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}
