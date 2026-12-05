import Darwin
import Foundation
import os

/// A child process started with `posix_spawn` rather than Foundation's `Process`, because:
/// - `Process` converts argv to decomposed (NFD) Unicode, but the client compares names byte for
///   byte.
/// - `Process` can only pass data on stdin; here the child can get data on extra fds.
///
/// argv and env vars are passed byte for byte. The child inherits none of our other open fds and
/// none of our ignored or blocked signals.
///
/// Sendable by hand: what changes after `init` (`inputs`, `status`) is only touched under `lock`.
public final class Child: @unchecked Sendable {
    public let pid: pid_t
    /// stdout, plus stderr with `mergingErrors`, in the order written.
    public let output: FileHandle
    /// stderr; nil with `mergingErrors`.
    public let errors: FileHandle?
    /// Our ends of the input pipes, with the data still to write to each.
    private var inputs: [(descriptor: Int32, data: Data)]
    /// Our side (primary) of the pty used as the child's stdin, with `terminal`.
    private let terminal: Int32?
    private var status: Int32?
    private let lock = NSLock()

    /// Starts `executable`, with our env vars unless `environment` is given.
    /// - `input`: data to feed the child, keyed by fd. 0 is stdin, which is /dev/null if absent.
    /// - `sendingInput: false`: nothing is written until `sendInput()`.
    /// - `terminal`: stdin is an idle pty, for programs that insist on a tty before reading
    ///   their real input from another fd.
    /// - `suspended`: the child executes no instruction until `resume()`, so it can be inspected
    ///   first.
    public init(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil,
                input: [Int32: Data] = [:], mergingErrors: Bool = false, sendingInput: Bool = true,
                terminal: Bool = false, suspended: Bool = false) throws {
        precondition(input.keys.allSatisfy { $0 == 0 || $0 > 2 }, "1 and 2 are the program's output")
        precondition(!terminal || input[0] == nil, "the terminal is the standard input")
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        var theirs: [Int32] = [], mine: [Int32] = []
        var started = false
        var primary: Int32 = -1
        defer {
            posix_spawn_file_actions_destroy(&actions)
            theirs.forEach { close($0) }
            if !started {
                mine.forEach { close($0) }
                if primary >= 0 { close(primary) }
            }
        }
        /// Makes a pipe, maps the child's end to fds `numbers` and returns our end.
        func pipe(childReads: Bool, at numbers: [Int32]) throws -> Int32 {
            var ends: [Int32] = [0, 0]
            guard Darwin.pipe(&ends) == 0 else { throw Child.failure(executable, errno) }
            let own = ends[childReads ? 1 : 0]
            mine.append(own)
            _ = fcntl(own, F_SETFD, FD_CLOEXEC)
            // Writing to an exited child returns EPIPE instead of killing us with SIGPIPE.
            if childReads { _ = fcntl(own, F_SETNOSIGPIPE, 1) }
            // Move the child's end above every target fd, so one dup2 can't clobber an fd that
            // another dup2 still needs.
            let end = fcntl(ends[childReads ? 0 : 1], F_DUPFD_CLOEXEC, max(3, (input.keys.max() ?? 0) + 1))
            close(ends[childReads ? 0 : 1])
            guard end >= 0 else { throw Child.failure(executable, errno) }
            theirs.append(end)
            for number in numbers { posix_spawn_file_actions_adddup2(&actions, end, number) }
            return own
        }
        if terminal {
            // Keep the primary open for the child's lifetime; closing it kills the pty.
            primary = posix_openpt(O_RDWR | O_NOCTTY)
            guard primary >= 0 else { throw Child.failure(executable, errno) }
            _ = fcntl(primary, F_SETFD, FD_CLOEXEC)
            guard grantpt(primary) == 0, unlockpt(primary) == 0, let name = ptsname(primary) else {
                throw Child.failure(executable, errno)
            }
            posix_spawn_file_actions_addopen(&actions, 0, name, O_RDWR | O_NOCTTY, 0)
        } else if input[0] == nil {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        }
        var inputs: [(descriptor: Int32, data: Data)] = []
        for (number, data) in input { inputs.append((try pipe(childReads: true, at: [number]), data)) }
        let out = try pipe(childReads: false, at: mergingErrors ? [1, 2] : [1])
        let err = mergingErrors ? nil : try pipe(childReads: false, at: [2])

        // Close all other fds in the child, and reset every signal to default and unblocked: we
        // may ignore the very signal used to stop the child. Own process group, as with
        // `Process`, so Ctrl-C in a terminal reaches only us, and we stop the child.
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setpgroup(&attributes, 0)
        // A suspended child doesn't outlive us if we exit before resuming it: macOS sends SIGHUP
        // to an orphaned, stopped process group.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
                                                    | POSIX_SPAWN_SETPGROUP | (suspended ? POSIX_SPAWN_START_SUSPENDED : 0)))

        // Raw UTF-8 bytes, no Unicode normalization.
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = (environment ?? ProcessInfo.processInfo.environment)
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let code = posix_spawn(&pid, executable.path, &actions, &attributes, argv, envp)
        guard code == 0 else { throw Child.failure(executable, code) }
        started = true
        self.pid = pid
        self.inputs = inputs
        self.terminal = terminal ? primary : nil
        output = FileHandle(fileDescriptor: out, closeOnDealloc: true)
        errors = err.map { FileHandle(fileDescriptor: $0, closeOnDealloc: true) }
        if sendingInput { sendInput() }
    }

    private static func failure(_ executable: URL, _ code: Int32) -> Client.Failure {
        Client.Failure(description: "\(executable.path) could not be started: \(String(cString: strerror(code)))")
    }

    deinit {
        closeInput()
        if let terminal { close(terminal) }
    }

    /// Writes each input, then closes its fd.
    public func sendInput() { endInput(writing: true) }

    /// Closes the input fds without writing; the child reads EOF.
    public func closeInput() { endInput(writing: false) }

    private func endInput(writing: Bool) {
        lock.lock()
        let pending = inputs
        inputs = []
        lock.unlock()
        for (descriptor, data) in pending {
            guard writing, !data.isEmpty else { close(descriptor); continue }
            // One thread per fd: if the child writes before reading, a blocking write here would
            // deadlock. Not a dispatch queue, whose threads may all be blocked on this write.
            Thread {
                data.withUnsafeBytes { bytes in
                    var sent = 0
                    while sent < bytes.count {
                        let count = write(descriptor, bytes.baseAddress! + sent, bytes.count - sent)
                        if count < 0 && errno == EINTR { continue }
                        // Child exited or closed the fd before reading everything.
                        guard count > 0 else { break }
                        sent += count
                    }
                }
                close(descriptor)
            }.start()
        }
    }

    /// Exit status, or nil while running. Call with the lock held.
    /// This is the only place the child is reaped, so while `status` is nil `pid` can't have been
    /// reused by another process.
    private func ended(wait options: Int32) -> Int32? {
        if let status { return status }
        var raw: Int32 = 0
        var result = waitpid(pid, &raw, options)
        while result < 0 && errno == EINTR { result = waitpid(pid, &raw, options) }
        if result == 0 { return nil }
        // Same as `Process.terminationStatus`: the exit code, or the (nonzero) signal number.
        let signal = raw & 0x7f
        status = result < 0 ? -1 : signal == 0 ? (raw >> 8) & 0xff : signal
        return status
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return ended(wait: WNOHANG) == nil
    }

    /// Sends a signal, unless the child has exited (its pid may be reused).
    public func signal(_ number: Int32) {
        lock.lock(); defer { lock.unlock() }
        if ended(wait: WNOHANG) == nil { kill(pid, number) }
    }

    /// Resumes a `suspended` child and waits until it has run user code or exited. Returns false
    /// if that hasn't happened after `seconds` (excluding sleep). Rarely, a resumed child stays
    /// stuck at its first instruction for minutes, even after more SIGCONTs; it has done nothing
    /// yet, so the caller can kill it and start again.
    @discardableResult
    public func resume(within seconds: Double = 10) -> Bool {
        let deadline = DispatchTime.now() + seconds
        var tick = 0
        while true {
            // Resend every 100 ms in case one got lost; harmless to a running process.
            if tick % 100 == 0 { signal(SIGCONT) }
            if hasRun { return true }
            if DispatchTime.now() >= deadline { return false }
            usleep(1_000)
            tick += 1
        }
    }

    /// Whether the child has run user code or exited. A `suspended` child has zero user CPU time
    /// until resumed.
    public var hasRun: Bool {
        lock.lock(); defer { lock.unlock() }
        if ended(wait: WNOHANG) != nil { return true }
        var usage = rusage_info_v2()
        let found = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return found == 0 && usage.ri_user_time > 0
    }

    public func interrupt() { signal(SIGINT) }

    /// Waits for exit and returns the exit code, or the signal number if killed by a signal.
    /// 0 only on success.
    @discardableResult
    public func wait() -> Int32 {
        // Wait without the lock so `signal` still works, and with WNOWAIT so the child is only
        // reaped in `ended`, under the lock.
        var information = siginfo_t()
        while waitid(P_PID, id_t(pid), &information, WEXITED | WNOWAIT) != 0 && errno == EINTR {}
        lock.lock(); defer { lock.unlock() }
        return ended(wait: 0) ?? -1
    }

    /// Reads all output, waits for exit and returns the status as `wait` does. stderr is read on
    /// a separate thread, or a child filling one pipe while we read the other would deadlock.
    public func finish() -> (status: Int32, output: Data, errors: Data) {
        var data = Data()
        let result = finish { data.append($0) }
        return (result.status, data, result.errors)
    }

    /// Like `finish()`, but streams stdout to `take` in chunks instead of buffering it.
    public func finish(output take: (Data) -> Void) -> (status: Int32, errors: Data) {
        let complaints = OSAllocatedUnfairLock(initialState: Data())
        // A dedicated thread, not a dispatch queue: the read blocks for the child's lifetime, and
        // if all queue threads are blocked by waiting callers (tests on few-core machines) the
        // block never starts and `finish` hangs.
        let done = DispatchSemaphore(value: 0)
        if let errors {
            let reader = Thread {
                let read = errors.readDataToEndOfFile()
                complaints.withLock { $0 = read }
                done.signal()
            }
            reader.start()
        } else { done.signal() }
        while case let piece = output.availableData, !piece.isEmpty { take(piece) }
        done.wait()
        return (wait(), complaints.withLock { $0 })
    }
}
