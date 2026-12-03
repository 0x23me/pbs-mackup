import CryptoKit
import Foundation
import Testing

// Scripts/appcast.swift, which makes the key for updates and signs and checks the feed. The
// script is compiled once and run as the release does. What Sparkle itself makes of such a
// feed is `just update-test`.

private struct Output { let status: Int32, text: String }

/// A folder with the compiled script, a small zip of an "app" and a key pair.
private final class Bench {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("appcast-\(UUID().uuidString)")
    let tool: URL
    let zip: URL
    let privateKey: URL
    var publicKey = ""

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        tool = folder.appendingPathComponent("appcast")
        zip = folder.appendingPathComponent("PBSMackup-9.8.7.zip")
        privateKey = folder.appendingPathComponent("private-key")
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Scripts/appcast.swift")
        let compiled = try Bench.run(URL(fileURLWithPath: "/usr/bin/xcrun"), ["swiftc", "-o", tool.path, script.path])
        guard compiled.status == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: compiled.text]) }

        let contents = folder.appendingPathComponent("PBSMackup.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleName": "PBS Mackup", "CFBundleVersion": "9.8.7", "CFBundleShortVersionString": "9.8.7",
                                   "LSMinimumSystemVersion": "15.0"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        // The way release.sh zips the app.
        #expect(try Bench.run(URL(fileURLWithPath: "/usr/bin/ditto"), ["-c", "-k", "--sequesterRsrc", "--keepParent",
                                                                        folder.appendingPathComponent("PBSMackup.app").path, zip.path]).status == 0)

        let made = try run(["key", "--output", privateKey.path])
        #expect(made.status == 0)
        publicKey = String(made.text.split(separator: "\n")[0].split(separator: " ").last ?? "")
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    static func run(_ program: URL, _ arguments: [String], input: Data? = nil) throws -> Output {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        let out = Pipe(), into = Pipe()
        process.standardOutput = out
        process.standardError = out
        process.standardInput = into
        try process.run()
        if let input { into.fileHandleForWriting.write(input) }
        try into.fileHandleForWriting.close()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return Output(status: process.terminationStatus, text: text)
    }

    func run(_ arguments: [String], input: Data? = nil) throws -> Output { try Bench.run(tool, arguments, input: input) }

    func sign(notes: String, to feed: URL, key: URL? = nil, publicKey: String? = nil) throws -> Output {
        let file = folder.appendingPathComponent("notes.md")
        try Data(notes.utf8).write(to: file)
        return try run(["sign", "--zip", zip.path, "--url", "https://example.org/dl/PBSMackup-9.8.7.zip", "--notes", file.path,
                        "--public-key", publicKey ?? self.publicKey, "--output", feed.path], input: try Data(contentsOf: key ?? privateKey))
    }

    func check(_ feed: URL, zip: URL? = nil) throws -> Output {
        try run(["check", "--feed", feed.path, "--zip", (zip ?? self.zip).path, "--public-key", publicKey])
    }
}

@Test func theKeyFileIsNewPrivateAndNeverOverwritten() throws {
    let bench = try Bench()
    let seed = try #require(Data(base64Encoded: String(decoding: try Data(contentsOf: bench.privateKey), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(seed.count == 32)
    // The public key printed is the one that goes with the file.
    #expect(try Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation.base64EncodedString() == bench.publicKey)
    let mode = try #require(FileManager.default.attributesOfItem(atPath: bench.privateKey.path)[.posixPermissions] as? Int)
    #expect(mode == 0o600)

    let again = try bench.run(["key", "--output", bench.privateKey.path])
    #expect(again.status != 0)
    #expect(Data(base64Encoded: String(decoding: try Data(contentsOf: bench.privateKey), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) == seed)
}

@Test func aSignedFeedNamesTheReleaseAndCarriesBothSignatures() throws {
    let bench = try Bench()
    let feed = bench.folder.appendingPathComponent("appcast.xml")
    let notes = "Fixes & <changes> with \"quotes\".\n\n- one\n- the end of a CDATA section: ]]> and on"
    let signed = try bench.sign(notes: notes, to: feed)
    #expect(signed.status == 0, "\(signed.text)")
    // The private key is not echoed.
    #expect(!signed.text.contains(String(decoding: try Data(contentsOf: bench.privateKey), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))

    let data = try Data(contentsOf: feed)
    let key = try Curve25519.Signing.PublicKey(rawRepresentation: try #require(Data(base64Encoded: bench.publicKey)))

    // The feed's own signature: a trailing comment, and what is signed ends exactly where the
    // comment begins. That is the part Sparkle hashes and the only part it parses.
    let prefix = try #require(data.range(of: Data("<!-- sparkle-signatures:\n".utf8), options: .backwards))
    let content = data[data.startIndex..<prefix.lowerBound]
    let block = String(decoding: data[prefix.upperBound...], as: UTF8.self)
    #expect(block.hasSuffix("-->\n"))
    let lines = block.split(separator: "\n")
    let signatureLine = try #require(lines.first { $0.hasPrefix("edSignature: ") })
    let signature = try #require(Data(base64Encoded: String(signatureLine.dropFirst("edSignature: ".count))))
    #expect(key.isValidSignature(signature, for: content))
    #expect(lines.contains("length: \(content.count)"))

    // The item, read from the signed part alone.
    let document = try XMLDocument(data: Data(content))
    let item = try #require(try document.nodes(forXPath: "/rss/channel/item").first as? XMLElement)
    func text(_ name: String) -> String? { item.elements(forName: name).first?.stringValue }
    #expect(text("sparkle:version") == "9.8.7")
    #expect(text("sparkle:shortVersionString") == "9.8.7")
    #expect(text("sparkle:minimumSystemVersion") == "15.0")
    #expect(text("sparkle:hardwareRequirements") == "arm64")
    #expect(text("description") == notes)
    #expect(item.elements(forName: "description").first?.attribute(forName: "sparkle:format")?.stringValue == "markdown")
    let enclosure = try #require(item.elements(forName: "enclosure").first)
    let archive = try Data(contentsOf: bench.zip)
    #expect(enclosure.attribute(forName: "url")?.stringValue == "https://example.org/dl/PBSMackup-9.8.7.zip")
    #expect(enclosure.attribute(forName: "length")?.stringValue == String(archive.count))
    let archiveSignatureText = try #require(enclosure.attribute(forName: "sparkle:edSignature")?.stringValue)
    let archiveSignature = try #require(Data(base64Encoded: archiveSignatureText))
    #expect(key.isValidSignature(archiveSignature, for: archive))

    #expect(try bench.check(feed).status == 0)
}

@Test func aChangedFeedOrZipIsNotAccepted() throws {
    let bench = try Bench()
    let feed = bench.folder.appendingPathComponent("appcast.xml")
    #expect(try bench.sign(notes: "Notes.", to: feed).status == 0)
    let data = try Data(contentsOf: feed)

    // One byte of the signed part.
    var changed = data
    let at = try #require(data.range(of: Data("9.8.7".utf8))).lowerBound
    changed[at] = UInt8(ascii: "8")
    let changedFeed = bench.folder.appendingPathComponent("changed.xml")
    try changed.write(to: changedFeed)
    #expect(try bench.check(changedFeed).status != 0)

    // Something added after the signature is outside what Sparkle reads, but a second
    // signature block would be the one that counts.
    var appended = data
    appended.append(Data("<!-- sparkle-signatures:\nedSignature: AAAA\nlength: 1\n-->\n".utf8))
    try appended.write(to: changedFeed)
    #expect(try bench.check(changedFeed).status != 0)

    // No signature at all.
    try data[data.startIndex..<(try #require(data.range(of: Data("<!-- sparkle-signatures:".utf8)))).lowerBound].write(to: changedFeed)
    #expect(try bench.check(changedFeed).status != 0)

    // One byte of the zip.
    var archive = try Data(contentsOf: bench.zip)
    archive[archive.count / 2] ^= 1
    let changedZip = bench.folder.appendingPathComponent("changed.zip")
    try archive.write(to: changedZip)
    #expect(try bench.check(feed, zip: changedZip).status != 0)

    #expect(try bench.check(feed).status == 0)
}

@Test func aPrivateKeyThatDoesNotGoWithTheAppsPublicKeySignsNothing() throws {
    let bench = try Bench()
    let other = bench.folder.appendingPathComponent("other-key")
    #expect(try bench.run(["key", "--output", other.path]).status == 0)
    let feed = bench.folder.appendingPathComponent("appcast.xml")
    let signed = try bench.sign(notes: "Notes.", to: feed, key: other)
    #expect(signed.status != 0)
    #expect(!FileManager.default.fileExists(atPath: feed.path))
    // Neither does something that is no key.
    #expect(try bench.run(["sign", "--zip", bench.zip.path, "--url", "https://example.org/a.zip", "--notes", "/dev/null",
                           "--public-key", bench.publicKey, "--output", feed.path], input: Data("not a key\n".utf8)).status != 0)
    #expect(!FileManager.default.fileExists(atPath: feed.path))
}

@Test func aFeedWithoutReleaseNotesHasNoDescription() throws {
    let bench = try Bench()
    let feed = bench.folder.appendingPathComponent("appcast.xml")
    #expect(try bench.sign(notes: "\n", to: feed).status == 0)
    #expect(!String(decoding: try Data(contentsOf: feed), as: UTF8.self).contains("<description"))
    #expect(try bench.check(feed).status == 0)
}
