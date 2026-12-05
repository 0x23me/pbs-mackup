import Foundation
import os
import Testing
@testable import PBSMackupKit

// `Child`: what reaches a child process (argv, env, input on given fds) and what doesn't (anything
// else from this process), how its output is read, and how it ends. System tools stand in for
// the client.

private let shell = URL(fileURLWithPath: "/bin/sh")

private func text(_ data: Data) -> String { String(decoding: data, as: UTF8.self) }

@Test func argumentsAndEnvironmentArriveByteForByte() throws {
    // NFC vs NFD ü: equal as Swift Strings, different bytes.
    let whole = "Z\u{FC}rich", apart = "Zu\u{308}rich"
    #expect(whole == apart && Array(whole.utf8) != Array(apart.utf8))
    for given in [whole, apart, "", "-x", "--", "two words", "a\nb", "$HOME *"] {
        let result = try Child(shell, ["-c", #"printf '%s' "$1"; printf '%s' "$NAME" >&2"#, "sh", given], environment: ["NAME": given]).finish()
        #expect(Array(result.output) == Array(given.utf8), "\(given)")
        #expect(Array(result.errors) == Array(given.utf8), "\(given)")
    }
    // An explicit env replaces ours entirely; without one the child inherits ours.
    let env = URL(fileURLWithPath: "/usr/bin/env")
    #expect(text(try Child(env, [], environment: ["A": "1", "B": "two words"]).finish().output).split(separator: "\n").sorted() == ["A=1", "B=two words"])
    #expect(text(try Child(env, []).finish().output).contains("PATH=\(ProcessInfo.processInfo.environment["PATH"] ?? "")\n"))
}

@Test func aChildFindsItsInputOnTheDescriptorsNamedAndNoOtherOpen() throws {
    // An fd without FD_CLOEXEC, which a child would inherit, at the lowest free number.
    let mine = open("/dev/null", O_RDONLY)
    defer { close(mine) }
    #expect(mine > 2 && fcntl(mine, F_GETFD) & FD_CLOEXEC == 0)
    // The shell prints which of fds 0-9 it has open.
    let probe = #"exec 2>/dev/null; for n in 0 1 2 3 4 5 6 7 8 9; do (exec <&$n) && printf "$n "; done"#
    func openThere(with input: [Int32: Data]) throws -> String { text(try Child(shell, ["-c", probe], input: input).finish().output) }
    #expect(try openThere(with: [:]) == "0 1 2 ")
    #expect(try openThere(with: [0: Data("x".utf8), 4: Data("x".utf8), 9: Data("x".utf8)]) == "0 1 2 4 9 ")

    let read = try Child(shell, ["-c", "cat; cat <&3; cat <&7"], input: [0: Data("zero ".utf8), 3: Data("three ".utf8), 7: Data("seven".utf8)])
    #expect(text(read.finish().output) == "zero three seven")
    // stdin not given: empty, not inherited.
    #expect(try Child(URL(fileURLWithPath: "/bin/cat"), []).finish().output.isEmpty)
}

@Test func inputIsHeldBackUntilItIsSent() throws {
    let cat = URL(fileURLWithPath: "/bin/cat")
    let held = try Child(cat, [], input: [0: Data("the key".utf8)], sendingInput: false)
    usleep(200_000)
    #expect(held.isRunning)                             // waits for its input,
    held.sendInput()
    #expect(text(held.finish().output) == "the key")    // gets it once sent,
    let refused = try Child(cat, [], input: [0: Data("the key".utf8)], sendingInput: false)
    refused.closeInput()
    let result = refused.finish()
    #expect(result.status == 0 && result.output.isEmpty)        // or nothing at all
}

@Test func aChildStartedSuspendedDoesNothingUntilItIsLetRun() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-suspended-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let mark = folder.appendingPathComponent("ran")
    func started() throws -> Child { try Child(shell, ["-c", #"echo ran > "$0""#, mark.path], suspended: true) }

    let held = try started()
    usleep(200_000)
    #expect(held.isRunning && !FileManager.default.fileExists(atPath: mark.path))      // running but hasn't done anything
    #expect(!held.hasRun)
    #expect(held.resume())
    #expect(held.finish().status == 0)
    #expect(FileManager.default.fileExists(atPath: mark.path))                         // until resumed

    // Killed before resuming: it never ran.
    try FileManager.default.removeItem(at: mark)
    let refused = try started()
    refused.signal(SIGKILL)
    #expect(refused.wait() == SIGKILL)
    #expect(!FileManager.default.fileExists(atPath: mark.path))
}

@Test func everyChildStartedSuspendedRunsWhenItIsLetRun() throws {
    // Rarely, a resumed child never started and readers of its output hung forever.
    // `resume(within:)` reports that instead. Run many in parallel, as the test suite does.
    let problems = OSAllocatedUnfairLock(initialState: [String]()), group = DispatchGroup()
    for _ in 0..<4 {
        group.enter()
        Thread {
            defer { group.leave() }
            for _ in 0..<100 {
                do {
                    let child = try Child(shell, ["-c", "echo ran"], suspended: true)
                    let began = child.resume(within: 5)
                    if !began { child.signal(SIGKILL) }
                    let result = child.finish()
                    if !began || result.status != 0 || text(result.output) != "ran\n" {
                        problems.withLock { $0.append("began \(began), status \(result.status)") }
                    }
                } catch {
                    problems.withLock { $0.append("\(error)") }
                }
            }
        }.start()
    }
    group.wait()
    #expect(problems.withLock { $0 }.isEmpty)
}

@Test func aChildOfAParentThatIgnoresASignalStillEndsOnIt() throws {
    // The run tool ignores the signals it turns into a cancel. Ignored and blocked signals are
    // inherited, so the child must reset them or it couldn't be stopped.
    let before = Darwin.signal(SIGINT, SIG_IGN)
    defer { _ = Darwin.signal(SIGINT, before) }
    var blocked = sigset_t(), earlier = sigset_t()
    sigemptyset(&blocked)
    sigaddset(&blocked, SIGTERM)
    pthread_sigmask(SIG_BLOCK, &blocked, &earlier)
    defer { pthread_sigmask(SIG_SETMASK, &earlier, nil) }

    let sleep = URL(fileURLWithPath: "/bin/sleep"), started = Date()
    let interrupted = try Child(sleep, ["30"])
    #expect(interrupted.isRunning)
    interrupted.interrupt()
    #expect(interrupted.wait() == SIGINT)               // status reports the signal
    #expect(!interrupted.isRunning)
    let terminated = try Child(sleep, ["30"])
    terminated.signal(SIGTERM)
    #expect(terminated.wait() == SIGTERM)
    #expect(Date().timeIntervalSince(started) < 10)     // not the 30 s timeout
}

@Test func aChildThatWritesMuchAndReadsNothingIsReadToItsEnd() throws {
    // More than a pipe buffer, stderr first: reading the pipes sequentially would deadlock.
    // Same for input the child never reads.
    let much = Data(repeating: 0x61, count: 1_000_000)
    let result = try Child(shell, ["-c", "head -c 1000000 /dev/zero >&2; head -c 1000000 /dev/zero; exit 3"], input: [0: much, 3: much]).finish()
    #expect(result.status == 3 && result.output.count == much.count && result.errors.count == much.count)
    // Child exits immediately: writing its input must not kill us with SIGPIPE.
    #expect(try Child(URL(fileURLWithPath: "/usr/bin/true"), [], input: [0: much, 3: much]).finish().status == 0)
    #expect(try Child(URL(fileURLWithPath: "/bin/cat"), [], input: [0: much]).finish().output == much)
}

@Test func theStatusSaysHowAChildEnded() throws {
    #expect(try Child(shell, ["-c", "exit 0"]).wait() == 0)
    #expect(try Child(shell, ["-c", "exit 7"]).wait() == 7)
    #expect(try Child(shell, ["-c", "kill -KILL $$"]).wait() == SIGKILL)
    // `pid` is the real pid, and the child leads its own process group.
    let child = try Child(shell, ["-c", "echo $$; ps -o pgid= -p $$"])
    let numbers = text(child.finish().output).split(separator: "\n").map { Int32($0.trimmingCharacters(in: .whitespaces)) }
    #expect(numbers == [child.pid, child.pid])
    #expect(child.wait() == 0)                          // repeated wait returns the same

    // stdout and stderr merged in write order; last line without newline is kept.
    let merged = try Child(shell, ["-c", "echo out; echo err >&2; printf last"], mergingErrors: true)
    #expect(merged.errors == nil)
    #expect(text(merged.finish().output) == "out\nerr\nlast")

    // A missing executable throws an error naming it.
    let missing = "/nonexistent/program could not be started: No such file or directory"
    do {
        _ = try Child(URL(fileURLWithPath: "/nonexistent/program"), [])
        Issue.record("started a program that is not there")
    } catch { #expect("\(error)" == missing) }

    // `tool`: merged output, empty stdin, same error.
    #expect(tool("/bin/sh", ["-c", "echo out; echo err >&2; cat; exit 4"]) == (4, "out\nerr"))
    #expect(tool("/nonexistent/program", []) == (-1, missing))
}
