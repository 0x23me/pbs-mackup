import Foundation
import Testing
@testable import PBSMackupKit

// Runs the real pbs-mackup-run against a stub client in a private home (`PBS_MACKUP_HOME`).
// RunToolTests take and mount real APFS snapshots, so they need PBS_MACKUP_SNAPSHOT_TESTS=1
// (`just test-snapshots`) and Full Disk Access for the terminal. No PBS, Keychain or real state.

private let token = "TOKEN-SECRET-7f3a", key = "KEY-SECRET-91bc"

/// Stub client, compiled per test. It must be a real binary named `proxmox-backup-client`: orphan
/// cleanup only kills processes with that name. PBS_MACKUP_STUB selects its behaviour.
private let stub = #"""
    #include <copyfile.h>
    #include <dirent.h>
    #include <fcntl.h>
    #include <libgen.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <sys/mount.h>
    #include <sys/stat.h>
    #include <sys/time.h>
    #include <unistd.h>

    /* Deletes the local snapshot mounted where `path` is, as macOS does when the disk is nearly
       full: the mount goes with it. Only a snapshot whose date is found in the mount's name. */
    static void remove_snapshot(const char *path) {
        struct statfs info;
        char date[32] = "", command[256];
        if (statfs(path, &info) != 0) return;
        const char *start = strstr(info.f_mntfromname, "com.apple.TimeMachine.");
        if (!start || sscanf(start, "com.apple.TimeMachine.%17[0-9-].local", date) != 1 || strlen(date) != 17) return;
        snprintf(command, sizeof command, "/usr/bin/tmutil deletelocalsnapshots %s >/dev/null 2>&1", date);
        system(command);
    }

    static void touch(const char *home, const char *name) {
        char path[4096];
        snprintf(path, sizeof path, "%s/%s", home, name);
        FILE *file = fopen(path, "w");
        if (file) fclose(file);
    }

    /* Whether the folder has an entry of exactly this name. The client compares names byte by
       byte; the file system also finds a name whose accents are written another way. */
    static int holds(const char *folder, const char *name) {
        DIR *entries = opendir(folder);
        struct dirent *entry;
        int found = 0;
        while (entries && (entry = readdir(entries))) if (!strcmp(entry->d_name, name)) found = 1;
        if (entries) closedir(entries);
        return found;
    }

    /* The first name, byte by byte, that the folder has for this file. */
    static void first_name(const char *folder, const struct stat *file, char *first, size_t size) {
        DIR *entries = opendir(folder);
        struct dirent *entry;
        struct stat info;
        char path[4096];
        *first = 0;
        while (entries && (entry = readdir(entries))) {
            snprintf(path, sizeof path, "%s/%s", folder, entry->d_name);
            if (lstat(path, &info) == 0 && info.st_dev == file->st_dev && info.st_ino == file->st_ino
                && (!*first || strcmp(entry->d_name, first) < 0)) snprintf(first, size, "%s", entry->d_name);
        }
        if (entries) closedir(entries);
    }

    int main(int argc, char **argv) {
        const char *home = getenv("PBS_MACKUP_HOME"), *mode = getenv("PBS_MACKUP_STUB");
        char path[4096], buffer[4096], mounted[4096] = "";
        ssize_t count;
        while (read(0, buffer, sizeof buffer) > 0) {}        /* the key, on standard input */
        /* The token, on descriptor 3; kept to look at. */
        snprintf(path, sizeof path, "%s/client-token", home);
        int token = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        while ((count = read(3, buffer, sizeof buffer)) > 0) write(token, buffer, count);
        close(token);

        /* catalog extract <snapshot> <archive> <path> <target>: a copy of the source file, with
           all metadata; PBS_MACKUP_STUB_EXTRACT=alter changes its first byte and nothing else,
           refuse-tagged fails on tagged.txt the way the client failed on a tracked document. */
        if (argc > 6 && !strcmp(argv[1], "catalog") && !strcmp(argv[2], "extract")) {
            char restored[4096];
            const char *alter = getenv("PBS_MACKUP_STUB_EXTRACT");
            struct stat info;
            /* The path comes with a slash in front (Client.pathArgument), which the client drops. */
            char *item = argv[5];
            while (*item == '/') item++;
            if (alter && !strcmp(alter, "refuse-tagged") && !strcmp(item, "tagged.txt")) {
                fprintf(stderr, "Error: error extracting %s - Darwin flags 0x40 require an explicit restore policy\n", item);
                return 255;
            }
            snprintf(path, sizeof path, "%s/Source/%s", home, item);
            snprintf(restored, sizeof restored, "%s/%s", argv[6], basename(item));
            mkdir(argv[6], 0700);
            char folder[4096];
            snprintf(folder, sizeof folder, "%s", path);
            *strrchr(folder, '/') = 0;
            if (!holds(folder, basename(item)) || stat(path, &info) != 0) {
                fprintf(stderr, "Error: no such path in %s: %s\n", argv[4], item);
                return 255;
            }
            /* A file with several names is stored under the first of its folder; each later name
               is a link to that path below the target, which only works when it was restored there. */
            char first[1024], linked[4096], dir[4096];
            first_name(folder, &info, first, sizeof first);
            if (info.st_nlink > 1 && strcmp(first, basename(item))) {
                snprintf(dir, sizeof dir, "%s", item);
                char *slash = strrchr(dir, '/');
                if (slash) *slash = 0; else *dir = 0;
                snprintf(linked, sizeof linked, "%s/%s%s%s", argv[6], dir, *dir ? "/" : "", first);
                if (link(linked, restored) == 0) return 0;
                snprintf(linked, sizeof linked, "%s/%s", argv[6], dir);
                if (*dir && stat(linked, &info) != 0)
                    fprintf(stderr, "Error: error extracting %s - failed to open hardlink target directory \"%s\": ENOENT: No such file or directory\n", item, dir);
                else
                    fprintf(stderr, "Error: error extracting %s - ENOENT: No such file or directory\n", item);
                return 255;
            }
            if (copyfile(path, restored, NULL, COPYFILE_ALL) != 0) {
                fprintf(stderr, "Error: no such path in %s: %s\n", argv[4], item);
                return 255;
            }
            if (alter && !strcmp(alter, "alter")) {
                int file = open(restored, O_WRONLY);
                write(file, "X", 1);
                close(file);
                struct timeval times[2] = {{info.st_atimespec.tv_sec, 0}, {info.st_mtimespec.tv_sec, 0}};
                utimes(restored, times);
            }
            return 0;
        }

        snprintf(path, sizeof path, "%s/client-arguments", home);
        FILE *arguments = fopen(path, "w");
        for (int i = 1; i < argc; i++) {
            fprintf(arguments, "%s\n", argv[i]);
            char *source = strstr(argv[i], ".pxar:");
            struct stat info;
            if (source && stat(source + 6, &info) == 0 && S_ISDIR(info.st_mode)) {
                touch(home, "source-visible");
                snprintf(mounted, sizeof mounted, "%s", source + 6);
            }
            /* The list of changed folders is gone after the run; keep a copy to look at. */
            if (!strcmp(argv[i], "--changed-dirs") && i + 1 < argc) {
                snprintf(path, sizeof path, "%s/changed-list", home);
                copyfile(argv[i + 1], path, NULL, COPYFILE_DATA);
            }
        }
        fclose(arguments);
        if (mode && !strcmp(mode, "hang")) { touch(home, "client-started"); sleep(300); return 0; }
        /* The last line the client writes, without a newline at its end. */
        if (mode && !strcmp(mode, "fail")) { fprintf(stderr, "Error: the datastore is full"); return 255; }
        /* macOS takes the snapshot away mid-backup; the client fails at the file it was at. */
        if (mode && !strcmp(mode, "snapshot-gone")) {
            remove_snapshot(mounted);
            fprintf(stderr, "Error: upload failed: error at \"a.txt\": EBADF: Bad file number");
            return 255;
        }
        /* The same once the backup is through, before the run checks it. */
        if (mode && !strcmp(mode, "snapshot-gone-late")) remove_snapshot(mounted);
        /* A backup that lacks a.txt: the snapshot the run reads from still has it, a restore finds nothing. */
        if (mode && !strcmp(mode, "lose")) { snprintf(path, sizeof path, "%s/Source/a.txt", home); unlink(path); }
        fprintf(stderr, "Starting backup: [test]:host/test-mac/2026-01-02T03:04:05Z\n");
        puts("{\"type\":\"progress\",\"entries\":2,\"bytes_processed\":10,\"bytes_read\":4,\"bytes_reused\":6,\"bytes_uploaded\":4,\"path\":\"a.txt\",\"elapsed\":0.1}");
        puts("{\"type\":\"result\",\"ok\":true,\"snapshot\":\"host/test-mac/2026-01-02T03:04:05Z\",\"namespace\":\"test\",\"entries\":2,\"bytes_processed\":10,\"bytes_reused\":6,\"bytes_uploaded\":4,\"skipped_placeholders\":[],\"skipped_placeholder_count\":0,\"time_machine_excluded\":0,\"warnings\":[],\"duration\":0.1}");
        return 0;
    }
    """#

private final class Fixture {
    let home: URL
    private let listener: Int32
    private var environment: [String: String]

    /// `reachable: false` names a port nothing listens on.
    init(reachable: Bool = true) throws {
        // Real temp dir: it's on the Data volume, so it ends up in the snapshot.
        home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pbs-mackup-test-\(UUID().uuidString)")
        let source = home.appendingPathComponent("Source"), bin = home.appendingPathComponent("bin")
        for folder in [source, bin] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // Two files to verify, one with an xattr. An old mtime also pulls the creation date back,
        // so a faithful copy can match both.
        for name in ["a.txt", "tagged.txt"] {
            let file = source.appendingPathComponent(name)
            try Data("hello \(name)".utf8).write(to: file)
            // Not com.apple.quarantine: macOS rewrites that one when the stub copies the file.
            if name == "tagged.txt" { setxattr(file.path, "org.example.note", "kept", 4, 0, 0) }
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: file.path)
        }
        let client = bin.appendingPathComponent("proxmox-backup-client")
        let code = home.appendingPathComponent("stub.c")
        try Data(stub.utf8).write(to: code)
        let compiled = tool("/usr/bin/cc", ["-o", client.path, code.path])
        try #require(compiled.status == 0, "\(compiled.output)")

        // Fake server: a run only checks that it can connect.
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        self.listener = listener
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                _ = bind(listener, $0, length)
                _ = getsockname(listener, $0, &length)
            }
        }
        if reachable { listen(listener, 8) }
        let port = Int(UInt16(bigEndian: address.sin_port))

        environment = ProcessInfo.processInfo.environment
        environment["PBS_MACKUP_HOME"] = home.path
        setenv("PBS_MACKUP_HOME", home.path, 1)     // for Paths and State in this process
        try Config(repository: "test@pbs!mac@127.0.0.1:\(port):store", namespace: "test", backupID: "test-mac",
                   sources: [source.path], excludes: ["*.tmp"], frozenSnapshot: .required, clientPath: client.path).save()
        try Keychain.set(.token, Data(token.utf8))
        try Keychain.set(.encryptionKey, Data(key.utf8))
    }

    deinit {
        close(listener)
        LocalSnapshot.unmount(Paths.mount)
        try? FileManager.default.removeItem(at: home)
    }

    private var runTool: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/pbs-mackup-run")
    }

    /// Stub restore behaviour: nil for a faithful copy, "alter" for a modified one,
    /// "refuse-tagged" for a client error on tagged.txt.
    var extract: String?

    /// `adding`: extra env vars, e.g. `PBS_MACKUP_APP`.
    func start(_ mode: String, _ arguments: [String] = ["--manual"], adding: [String: String] = [:]) throws -> (process: Process, output: Pipe) {
        let process = Process(), output = Pipe()
        process.executableURL = runTool
        process.arguments = arguments
        environment["PBS_MACKUP_STUB"] = mode
        environment["PBS_MACKUP_STUB_EXTRACT"] = extract
        process.environment = environment.merging(adding) { $1 }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        return (process, output)
    }

    func run(_ mode: String, _ arguments: [String] = ["--manual"], adding: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let (process, output) = try start(mode, arguments, adding: adding)
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, text)
    }

    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path) }

    func waitFor(_ name: String) throws {
        for _ in 0..<300 where !exists(name) { usleep(100_000) }
        try #require(exists(name), "the client never started")
    }

    var state: State { State.load() }
    var mounted: Bool { LocalSnapshot.isMounted(Paths.mount) }
}

private func localSnapshots() -> Set<String> {
    Set(tool("/usr/bin/tmutil", ["listlocalsnapshots", "/"]).output.split(separator: "\n")
        .filter { $0.hasPrefix("com.apple.TimeMachine.") }.map(String.init))
}

/// Serialized: these tests share the PBS_MACKUP_HOME env var.
@Suite(.serialized)
struct PrivateHomeTests {
@Test func aMeasurementIsKeptForItsFolder() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-sizes-\(UUID().uuidString)")
    setenv("PBS_MACKUP_HOME", home.path, 1)
    defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
    try FileManager.default.createDirectory(at: home.appendingPathComponent("data/sub"), withIntermediateDirectories: true)
    try Data(count: 100).write(to: home.appendingPathComponent("data/sub/file"))
    let folder = home.appendingPathComponent("data").path
    #expect(FolderSizes.load(for: folder) == nil)
    let sizes = try FolderSizes.measure(folder, smallest: 0)
    let file = try sizes.save()
    #expect(file.path.hasPrefix(Paths.sizes.path) && Paths.sizes.path.hasPrefix(Paths.guarded.path))
    // In a signed build this folder lives in the home folder; keep it out of backups.
    #expect(getxattr(Paths.sizes.path, SampleCheck.timeMachineExclusion, nil, 0, 0, XATTR_NOFOLLOW) >= 0)
    #expect(FolderSizes.load(for: folder)?.root == sizes.root)
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
}

@Test func aPaperKeyTypedBackInIsTheKey() throws {
    // With PBS_MACKUP_HOME the key is a file, not a Keychain item.
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("pbs-mackup-key-\(UUID().uuidString)")
    setenv("PBS_MACKUP_HOME", home.path, 1)
    defer { unsetenv("PBS_MACKUP_HOME"); try? FileManager.default.removeItem(at: home) }
    let key = Data(#"{"kdf":null,"created":"2026-01-02T03:04:05+01:00","data":"bm90IGEgcmVhbCBrZXk=","fingerprint":"aa:bb:cc"}"#.utf8)
    #expect(try KeyStore.status().present == false)
    #expect(throws: KeyStore.Failure.self) { try KeyStore.importKey(Data("not a key".utf8)) }
    #expect(try KeyStore.importKey(key).fingerprint == "aa:bb:cc")

    let paper = try KeyStore.paperKey(subject: "test-mac")
    #expect(paper.contains("Fingerprint: aa:bb:cc"))
    try Keychain.set(.encryptionKey, Data())                       // lose the key,
    #expect(try KeyStore.status().present == false)
    #expect(try KeyStore.importKey(Data(paper.utf8)).fingerprint == "aa:bb:cc")   // and restore it from paper
    #expect(try Keychain.get(.encryptionKey) == key)

    let copy = home.appendingPathComponent("recovery.json")
    try KeyStore.export(to: copy)
    #expect(try Data(contentsOf: copy) == key)
    #expect(try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int == 0o600)
}

@Test func anExistingItemIsOnlyReplacedWhenAskedTo() throws {
    let fixture = try Fixture()                     // the stub restores copies from Source
    let client = try Client(config: Config.load())
    let folder = fixture.home.appendingPathComponent("Restored")
    func restore(_ conflict: Client.Conflict) throws -> String? {
        try client.restore(snapshot: "host/test-mac/2026-01-02T03:04:05Z", archive: "Source.pxar", path: "a.txt",
                           into: folder, conflict: conflict)?.lastPathComponent
    }
    func contents(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }

    #expect(try restore(.skip) == "a.txt")          // no conflict yet: any choice restores
    #expect(contents("a.txt") == "hello a.txt")
    try Data("my newer text".utf8).write(to: folder.appendingPathComponent("a.txt"))

    #expect(try restore(.skip) == nil)
    #expect(contents("a.txt") == "my newer text")
    #expect(try restore(.keepBoth) == "a 2.txt")
    #expect(contents("a.txt") == "my newer text")
    #expect(contents("a 2.txt") == "hello a.txt")
    #expect(try restore(.replace) == "a.txt")
    #expect(contents("a.txt") == "hello a.txt")
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["a 2.txt", "a.txt"])   // no staging folder left
}

@Test func aSampledLaterNameOfAHardLinkIsRestoredWithTheNameItLinksTo() throws {
    let fixture = try Fixture()                     // like the client, the stub stores later names as hard links
    let source = fixture.home.appendingPathComponent("Source")
    let folder = source.appendingPathComponent("RestoreTest")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let first = folder.appendingPathComponent("hardlink-a.txt"), later = folder.appendingPathComponent("hardlink-b.txt")
    try Data("one file, two names".utf8).write(to: first)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: first.path)
    #expect(link(first.path, later.path) == 0)
    let client = try Client(config: Config.load())
    let snapshot = "host/test-mac/2026-01-02T03:04:05Z"
    var asked: [String] = []
    func extract(_ item: String, _ into: URL) throws {
        asked.append(item)
        _ = try client.capture(["catalog", "extract", snapshot, "Source.pxar", Client.pathArgument(item), into.path])
    }

    // Alone, the second name can't be restored: its link target is missing.
    let alone = fixture.home.appendingPathComponent("alone")
    #expect {
        try extract("RestoreTest/hardlink-b.txt", alone)
    } throws: { SampleCheck.hardLinkFolder(in: "\($0)") == "RestoreTest" }

    // The check restores the target too and compares real content.
    asked = []
    let target = fixture.home.appendingPathComponent("check")
    try SampleCheck.restore("RestoreTest/hardlink-b.txt", in: source, into: target, extract: extract)
    #expect(asked == ["RestoreTest/hardlink-b.txt", "RestoreTest/hardlink-a.txt", "RestoreTest/hardlink-b.txt"])
    #expect(SampleCheck.differences(original: later, restored: target.appendingPathComponent("hardlink-b.txt")) == [])

    // The target alone needs nothing else.
    asked = []
    try SampleCheck.restore("RestoreTest/hardlink-a.txt", in: source, into: fixture.home.appendingPathComponent("check-a"), extract: extract)
    #expect(asked == ["RestoreTest/hardlink-a.txt"])

    // A link whose target is missing from the snapshot fails, with a reason.
    func losing(_ item: String, _ into: URL) throws {
        if item == "RestoreTest/hardlink-a.txt" { throw Client.Failure(description: "no such path in Source.pxar: \(item)") }
        try extract(item, into)
    }
    #expect {
        try SampleCheck.restore("RestoreTest/hardlink-b.txt", in: source, into: fixture.home.appendingPathComponent("lost"), extract: losing)
    } throws: { "\($0)".contains("failed to open hardlink target directory \"RestoreTest\"") }
}

@Test func theFolderAHardLinkPointsIntoIsReadAsRustWritesIt() {
    let message = #"error extracting x - failed to open hardlink target directory "Bu\u{308}cher/\"a\"\\b\'c/\xc3\xbc": ENOENT"#
    #expect(SampleCheck.hardLinkFolder(in: message) == "Bu\u{308}cher/\"a\"\\b'c/\u{FC}")
    #expect(SampleCheck.hardLinkFolder(in: "error extracting x - ENOENT: No such file or directory") == nil)
}

@Test func aRunningClientShowsItsSecretsToNoOtherProgram() throws {
    let fixture = try Fixture()
    setenv("PBS_MACKUP_STUB", "hang", 1)            // keep running, like a client mid-backup
    defer { unsetenv("PBS_MACKUP_STUB") }
    let client = try Client(config: Config.load()).start(["backup"], mergingErrors: true)
    defer { client.signal(SIGKILL); client.wait() }
    try fixture.waitFor("client-started")
    // Any process of the same user can read argv and env vars.
    let shown = tool("/bin/ps", ["-E", "-ww", "-o", "command=", "-p", "\(client.pid)"]).output
    try #require(shown.contains("PBS_PASSWORD_FD=3"), "ps did not show the environment: \(shown)")
    #expect(!shown.contains(token) && !shown.contains(key))
    // Token arrived on fd 3 as one line.
    #expect(try String(contentsOf: fixture.home.appendingPathComponent("client-token"), encoding: .utf8) == token + "\n")
    // SIGINT ends the client; that's how a run is cancelled.
    client.interrupt()
    #expect(client.wait() == SIGINT)
}

@Test func theQuestionSaysFirstWhenItIsNotTheAppThatAsks() throws {
    let fixture = try Fixture()
    // The user refuses; the error carries the prompt text (what follows "PBS Mackup is trying to").
    // This test process is the caller, so it's the one named.
    let saysNo = ["PBS_MACKUP_CONFIRM": "refuse"]
    let asApp = saysNo.merging(["PBS_MACKUP_APP": "1"]) { $1 }
    let notTheApp = "Not confirmed: act for a program other than the PBS Mackup app, one that calls itself “\(callersName())”, and "

    // From the app: the prompt says what and where.
    let export = ["export-key", "/tmp/recovery.json"]
    #expect(try fixture.run("ok", export, adding: asApp).output
            == "Not confirmed: export the encryption key of your backups to “/tmp/recovery.json”\n")
    // Any other caller: the prompt first says it isn't the app.
    #expect(try fixture.run("ok", export, adding: saysNo).output
            == notTheApp + "export the encryption key of your backups to “/tmp/recovery.json”\n")
    // Relative paths are resolved; long ones are truncated in the middle.
    let relative = try fixture.run("ok", ["export-key", "recovery.json"], adding: saysNo).output
    #expect(relative.hasSuffix("/recovery.json”\n") && !relative.contains("“recovery.json”"), "\(relative)")
    let long = "/tmp/" + String(repeating: "folder/", count: 20) + "recovery.json"
    #expect(try fixture.run("ok", ["export-key", long], adding: asApp).output
            == "Not confirmed: export the encryption key of your backups to “/tmp/folder/folder/folder/fol…er/folder/folder/recovery.json”\n")
    // A path can't inject newlines or close the quotes.
    #expect(try fixture.run("ok", ["export-key", "/tmp/a”\nb"], adding: asApp).output
            == "Not confirmed: export the encryption key of your backups to “/tmp/a' b”\n")
    // Restore names the destination; from the app there's no prompt at all.
    let restore = ["restore", "host/test-mac/2026-01-02T03:04:05Z", "Source.pxar", "a.txt", "/tmp/restored"]
    #expect(try fixture.run("ok", restore, adding: saysNo).output
            == notTheApp + "restore files from your backups into “/tmp/restored”\n")
    #expect(!FileManager.default.fileExists(atPath: "/tmp/restored/a.txt"))
    #expect(try fixture.run("ok", ["paper-key"], adding: saysNo).output == notTheApp + "print the encryption key of your backups\n")
    #expect(try fixture.run("ok", ["paper-key"], adding: asApp).output == "Not confirmed: print the encryption key of your backups\n")
}

@Test func theProgramThatAsksIsNamedByItsAppOrItsPath() {
    #expect(Asker.name(path: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal") == "Terminal")
    // A nested helper app is named after the outer app.
    #expect(Asker.name(path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper")
            == "Google Chrome")
    #expect(Asker.name(path: "/bin/zsh") == "/bin/zsh")
    #expect(Asker.name(path: NSHomeDirectory() + "/bin/tool") == "~/bin/tool")
    #expect(Asker.name(of: 1) == nil)                   // launchd starts processes for anyone
    #expect(Asker.name(of: getpid()) != nil)
}

@Suite(.enabled(if: ProcessInfo.processInfo.environment["PBS_MACKUP_SNAPSHOT_TESTS"] == "1"))
struct RunToolTests {
    @Test func aRunReadsFromItsSnapshotAndLeavesNothingBehind() throws {
        let before = localSnapshots()
        let fixture = try Fixture()
        // File and rule with a precomposed ü (NFC), as git, unzip or browsers write it. Created
        // with open(2), which keeps the bytes; Foundation would decompose it.
        let named = "Z\u{FC}rich.txt", rule = "B\u{FC}cher"
        let file = open(fixture.home.path + "/Source/" + named, O_CREAT | O_WRONLY, 0o600)
        #expect(file >= 0 && write(file, "hello", 5) == 5 && close(file) == 0)
        var times = [timeval(tv_sec: 1_600_000_000, tv_usec: 0), timeval(tv_sec: 1_600_000_000, tv_usec: 0)]
        #expect(utimes(fixture.home.path + "/Source/" + named, &times) == 0)
        var config = try Config.load()
        config.excludes += [rule, "-dash"]
        config.macSettings = true
        try config.save()

        let result = try fixture.run("ok")
        #expect(result.status == 0, "\(result.output)")
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .success)
        #expect(record.frozen)
        #expect(record.snapshot == "host/test-mac/2026-01-02T03:04:05Z")
        #expect(record.result.entries == 2)
        #expect(record.result.bytesUploaded == 4)
        // All three files restored and compared. Like the client, the stub only matches names
        // byte for byte.
        #expect(record.checkedFiles == 3)
        #expect(record.mismatches == nil)
        #expect(fixture.exists("source-visible"))        // client got an existing folder inside the mount
        let noted = try Data(contentsOf: fixture.home.appendingPathComponent("client-arguments"))
        let arguments = String(decoding: noted, as: UTF8.self)
        #expect(arguments.contains("Source.pxar:\(Paths.mount.path)/"))
        // Settings manifest is uploaded, whether or not login items could be read.
        #expect(arguments.contains("settings.conf:\(Paths.settingsManifest.path)"))
        #expect(!FileManager.default.fileExists(atPath: Paths.settingsManifest.path))      // and removed from the cache
        // Default and user exclusions, encryption, change detection, stable group.
        // `--exclude=` joined to its value, so a pattern starting with - isn't parsed as a flag.
        for expected in ["--exclude=.DS_Store\n", "--exclude=/Library/Caches\n", "--exclude=*.tmp\n", "--exclude=-dash\n", "--crypt-mode\nencrypt\n",
                         "--change-detection-mode=metadata\n", "--backup-id\ntest-mac\n", "--ns\ntest\n", "--skip-tm-excluded\ntrue\n"] {
            #expect(arguments.contains(expected), "missing \(expected)")
        }
        #expect(noted.range(of: Data("--exclude=\(rule)\n".utf8)) != nil)     // exact bytes, not normalized
        #expect(!fixture.mounted)
        #expect(fixture.state.localSnapshot == nil)
        #expect(fixture.state.running == nil)
        #expect(localSnapshots() == before)               // ours deleted, Time Machine's untouched

        // No secret in argv or the log; the token came over fd 3.
        let log = try String(contentsOfFile: try #require(record.log), encoding: .utf8)
        for secret in [token, key] {
            #expect(!arguments.contains(secret))
            #expect(!log.contains(secret))
        }
        #expect(try String(contentsOf: fixture.home.appendingPathComponent("client-token"), encoding: .utf8) == token + "\n")
    }

    @Test func aLaterRunHandsTheClientOnlyWhatChanged() throws {
        let fixture = try Fixture()
        func arguments() throws -> String {
            try String(contentsOf: fixture.home.appendingPathComponent("client-arguments"), encoding: .utf8)
        }
        var result = try fixture.run("ok")
        #expect(result.status == 0, "\(result.output)")
        #expect(try !arguments().contains("--changed-dirs"))
        #expect(fixture.state.last?.changes == "everything read: no earlier backup to build on")
        #expect(fixture.state.changeBase?.snapshot == "host/test-mac/2026-01-02T03:04:05Z")

        // Edit one file, create one folder.
        let source = fixture.home.appendingPathComponent("Source")
        let real = try #require(realpath(source.path, nil).map { pointer -> String in defer { free(pointer) }; return String(cString: pointer) })
        try Data("changed".utf8).write(to: source.appendingPathComponent("a.txt"))
        try FileManager.default.createDirectory(at: source.appendingPathComponent("new folder"), withIntermediateDirectories: false)
        try Data("new".utf8).write(to: source.appendingPathComponent("new folder/b.txt"))
        // Old mtime, as in the fixture, so the stub's copy can match the creation date.
        for name in ["a.txt", "new folder/b.txt"] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)],
                                                  ofItemAtPath: source.appendingPathComponent(name).path)
        }
        result = try fixture.run("ok")
        #expect(result.status == 0, "\(result.output)")
        #expect(try arguments().contains("--changed-dirs\n\(Paths.changedFolders.path)\n--changed-dirs-base\n2026-01-02T03:04:05Z\n"))
        let list = try String(contentsOf: fixture.home.appendingPathComponent("changed-list"), encoding: .utf8)
        #expect(list.split(separator: "\0").map(String.init)
                == ["r\(Paths.mount.path)\(real)/new folder", "d\(Paths.mount.path)\(real)"])
        #expect(fixture.state.last?.changes == "2 changed folders read, the rest taken over from host/test-mac/2026-01-02T03:04:05Z")
        #expect(!fixture.exists("cache/changed-folders"))

        // Exclusions changed: the reused metadata may be wrong, so read everything.
        var config = try Config.load()
        config.excludes.append("*.bak")
        try config.save()
        result = try fixture.run("ok")
        #expect(try !arguments().contains("--changed-dirs"))
        #expect(fixture.state.last?.changes == "everything read: folders, exclusions or the client changed")
        result = try fixture.run("ok", ["--full"])
        #expect(try !arguments().contains("--changed-dirs"))
        #expect(fixture.state.last?.changes == "everything read: asked to")
        // Nothing changed: an empty list is still passed.
        result = try fixture.run("ok")
        #expect(try arguments().contains("--changed-dirs\n"))
        #expect(fixture.state.last?.changes == "0 changed folders read, the rest taken over from host/test-mac/2026-01-02T03:04:05Z")
    }

    @Test func theNextRunCleansUpAfterAKilledOne() throws {
        let before = localSnapshots()
        let fixture = try Fixture()
        let (first, _) = try fixture.start("hang")
        try fixture.waitFor("client-started")
        let client = try #require(fixture.state.running?.clientPID)
        kill(first.processIdentifier, SIGKILL)
        first.waitUntilExit()
        #expect(fixture.mounted)                          // the killed run left a mount,
        #expect(localSnapshots().count == before.count + 1)   // its snapshot,
        #expect(kill(client, 0) == 0)                     // and its client

        let result = try fixture.run("ok")
        #expect(result.status == 0, "\(result.output)")
        #expect(fixture.state.last?.outcome == .success)
        #expect(!fixture.mounted)
        #expect(localSnapshots() == before)
        #expect(kill(client, 0) != 0)
    }

    @Test func aSecondStartDoesNotRunAndCancellingCleansUp() throws {
        let before = localSnapshots()
        let fixture = try Fixture()
        let (first, _) = try fixture.start("hang")
        try fixture.waitFor("client-started")

        let second = try fixture.run("ok")
        #expect(second.status == Runner.Exit.alreadyRunning.rawValue)
        #expect(second.output.contains("already running"))
        #expect(fixture.state.running?.pid == first.processIdentifier)   // first run untouched

        let cancelled = Date()
        kill(first.processIdentifier, SIGTERM)
        first.waitUntilExit()
        #expect(Date().timeIntervalSince(cancelled) < 10)
        #expect(fixture.state.last?.outcome == .cancelled)
        #expect(fixture.state.last?.snapshot == nil)
        #expect(!fixture.mounted)
        #expect(localSnapshots() == before)
    }

    @Test func anUnreachableServerIsASkipNotAFailure() throws {
        let before = localSnapshots()
        let fixture = try Fixture(reachable: false)
        let result = try fixture.run("ok", [])            // a scheduled run
        #expect(result.status == 0)
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .skipped)
        #expect(record.trigger == .scheduled)
        #expect(record.reason?.contains("not reachable") == true)
        #expect(fixture.state.consecutiveFailures == 0)
        #expect(!fixture.exists("client-arguments"))      // no client started,
        #expect(localSnapshots() == before)               // and no snapshot was taken
    }

    @Test func aRestoredSampleThatDiffersFailsTheRunAndNamesTheFile() throws {
        let before = localSnapshots()
        let fixture = try Fixture()
        fixture.extract = "alter"
        let result = try fixture.run("ok")
        #expect(result.status == Runner.Exit.failed.rawValue)
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .failed)
        #expect(record.step == .verify)
        #expect(record.checkedFiles == 2)
        #expect(record.mismatches?.sorted() == ["a.txt (contents)", "tagged.txt (contents)"])
        #expect(record.reason?.contains("a.txt (contents)") == true)
        #expect(record.snapshot == "host/test-mac/2026-01-02T03:04:05Z")   // the snapshot exists and is recorded
        #expect(fixture.state.changeBase == nil)          // but isn't used as a change base
        #expect(fixture.state.consecutiveFailures == 1)
        #expect(fixture.state.lastSuccess == nil)
        #expect(!fixture.mounted)
        #expect(localSnapshots() == before)
    }

    /// #7: a file the client failed to restore was reported as one that differs, and the next
    /// backup read everything.
    @Test func aSampleThatCannotBeRestoredFailsTheRunButNothingIsSaidToDiffer() throws {
        let fixture = try Fixture()
        fixture.extract = "refuse-tagged"
        let result = try fixture.run("ok")
        #expect(result.status == Runner.Exit.failed.rawValue)
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .failed)
        #expect(record.step == .verify)
        #expect(record.checkedFiles == 2)
        #expect(record.mismatches == nil)
        #expect(record.unrestored == ["tagged.txt (error extracting tagged.txt - Darwin flags 0x40 require an explicit restore policy)"])
        #expect(record.reason == "1 of 2 files could not be restored from the new backup to check them: tagged.txt "
                + "(error extracting tagged.txt - Darwin flags 0x40 require an explicit restore policy). "
                + "The other file was restored and is identical.")
        #expect(fixture.state.consecutiveFailures == 1)
        #expect(fixture.state.lastSuccess == nil)
        // No file differs, so the next backup builds on this one.
        #expect(fixture.state.changeBase?.snapshot == "host/test-mac/2026-01-02T03:04:05Z")
        #expect(!fixture.mounted)
    }

    @Test func aFileTheBackupLostFailsTheRunWhateverTheOwnerLeavesOut() throws {
        let fixture = try Fixture()                       // excludes *.tmp, which doesn't match a.txt
        var result = try fixture.run("ok")
        #expect(result.status == 0, "\(result.output)")
        #expect(fixture.state.changeBase != nil)
        result = try fixture.run("lose")
        #expect(result.status == Runner.Exit.failed.rawValue)
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .failed)
        #expect(record.step == .verify)
        #expect(record.checkedFiles == 2)
        #expect(record.mismatches == ["a.txt (cannot be restored: no such path in Source.pxar: a.txt)"])
        #expect(fixture.state.changeBase == nil)          // old change base dropped: next run reads everything
    }

    @Test func aMissingFileIsForgivenUnderARuleTheCheckCannotJudge() throws {
        let fixture = try Fixture()
        var config = try Config.load()
        config.excludes = ["**/drafts"]                   // the check can't rule out that this excludes a.txt
        try config.save()
        let result = try fixture.run("lose")
        #expect(result.status == 0, "\(result.output)")
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .success)
        #expect(record.checkedFiles == 1)
        #expect(record.mismatches == nil)
    }

    @Test func aSnapshotMacOSRemovesMidBackupIsTheReasonGiven() throws {
        let before = localSnapshots()
        let fixture = try Fixture()
        let result = try fixture.run("snapshot-gone")
        #expect(result.status == Runner.Exit.failed.rawValue)
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .failed)
        #expect(record.step == .backup)
        #expect(record.snapshotRemoved == true)
        // Not the client's error, which names only the file it was at.
        let reason = try #require(record.reason)
        #expect(reason.hasPrefix("macOS removed the snapshot of the disk this backup was reading from, which it does when the disk is nearly full"))
        #expect(reason.hasSuffix("Make room on this Mac; the next backup tries again."))
        let log = try String(contentsOfFile: try #require(record.log), encoding: .utf8)
        #expect(log.contains("Error: upload failed: error at \"a.txt\": EBADF"))      // still in the log
        #expect(log.contains("is gone: macOS removed it"))
        var notices = Notices()
        #expect(notices.check(fixture.state) == Notices.Notice(title: "The backup was interrupted", body: reason))
        #expect(!fixture.mounted)
        #expect(localSnapshots() == before)
    }

    @Test func aSnapshotMacOSRemovesBeforeTheCheckLeavesTheBackupUnchecked() throws {
        let before = localSnapshots()
        let fixture = try Fixture()
        let result = try fixture.run("snapshot-gone-late")
        #expect(result.status == Runner.Exit.failed.rawValue)
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .failed)
        #expect(record.step == .verify)
        #expect(record.snapshotRemoved == true)
        #expect(record.snapshot == "host/test-mac/2026-01-02T03:04:05Z")      // the backup is there
        #expect(record.mismatches == nil)                                       // and nothing is said to differ
        #expect(record.reason?.hasPrefix("macOS removed the snapshot of the disk before the backup could be checked against it") == true)
        #expect(record.reason?.contains("The backup is on the server, unchecked.") == true)
        #expect(fixture.state.changeBase == nil)
        #expect(!fixture.mounted)
        #expect(localSnapshots() == before)
    }

    @Test func aFailingClientIsRecordedWithItsError() throws {
        let before = localSnapshots()
        let fixture = try Fixture()
        let result = try fixture.run("fail")
        #expect(result.status == Runner.Exit.failed.rawValue)
        let record = try #require(fixture.state.last)
        #expect(record.outcome == .failed)
        #expect(record.step == .backup)
        #expect(record.reason == "the datastore is full")
        #expect(record.snapshotRemoved == nil)
        #expect(fixture.state.consecutiveFailures == 1)
        #expect(fixture.state.lastSuccess == nil)
        let log = try String(contentsOfFile: try #require(record.log), encoding: .utf8)
        #expect(log.contains("Error: the datastore is full"))
        #expect(!fixture.mounted)
        #expect(localSnapshots() == before)
    }
}
}
