// Makes the key that signs updates, and writes and checks the update feed (appcast.xml) that
// Sparkle in the app reads. docs/updates.md says when to use which.
//
//   swift Scripts/appcast.swift key --output <new file for the private key>
//   swift Scripts/appcast.swift sign --zip PBSMackup-X.Y.Z.zip --url <where the zip is downloaded from> \
//       --notes <Markdown file, may be empty> --public-key <SUPublicEDKey> --output appcast.xml < private key
//   swift Scripts/appcast.swift check --feed appcast.xml --zip PBSMackup-X.Y.Z.zip --public-key <SUPublicEDKey>
//
// `key` makes a key pair, writes the private key to a new file only its owner can read, and
// prints the public key. It never overwrites a file.
// `sign` reads the private key from standard input (never an argument: arguments show in `ps`):
// the base64 of the 32-byte Ed25519 seed, the format Sparkle's own tools use. It signs the
// zip, writes a feed with that one release, signs the feed, and then runs `check` on the
// result, so a private key that doesn't go with the app's public key can't publish a feed that
// no app accepts.
//
// Sparkle's own generate_keys and generate_appcast do the same, but they are third-party code
// and would hold the private key. The formats, from Sparkle's source:
//   archive  sparkle:edSignature on <enclosure>: Ed25519 over the zip's bytes, base64.
//   feed     a trailing comment "<!-- sparkle-signatures:\nedSignature: …\nlength: …\n-->\n":
//            Ed25519 over the bytes before that comment, and their count.
import CryptoKit
import Foundation

struct Failure: Error, CustomStringConvertible { let description: String }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("appcast: \(message)\n".utf8))
    exit(1)
}

let signaturePrefix = "<!-- sparkle-signatures:\n"

func xml(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

/// CDATA can't contain "]]>", so that sequence is split over two sections.
func cdata(_ text: String) -> String {
    "<![CDATA[" + text.replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>") + "]]>"
}

func publicKey(_ base64: String) throws -> Curve25519.Signing.PublicKey {
    guard let data = Data(base64Encoded: base64), data.count == 32 else {
        throw Failure(description: "the public key is not the base64 of 32 bytes")
    }
    return try Curve25519.Signing.PublicKey(rawRepresentation: data)
}

func output(of program: String, _ arguments: [String]) throws -> (status: Int32, data: Data) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: program)
    process.arguments = arguments
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, data)
}

/// The Info.plist of the one app at the top of the zip, read without unpacking the rest.
func infoPlist(inZip zip: String) throws -> [String: Any] {
    let names = String(decoding: try output(of: "/usr/bin/unzip", ["-Z1", zip]).data, as: UTF8.self).split(separator: "\n")
    let plists = names.filter { $0.hasSuffix(".app/Contents/Info.plist") && $0.split(separator: "/").count == 3 }
    guard plists.count == 1, let name = plists.first else { throw Failure(description: "\(zip) should hold one app, it holds \(plists.count)") }
    let read = try output(of: "/usr/bin/unzip", ["-p", zip, String(name)])
    guard read.status == 0, let plist = try PropertyListSerialization.propertyList(from: read.data, format: nil) as? [String: Any] else {
        throw Failure(description: "cannot read \(name) in \(zip)")
    }
    return plist
}

func string(_ plist: [String: Any], _ key: String) throws -> String {
    guard let value = plist[key] as? String, !value.isEmpty else { throw Failure(description: "the app's Info.plist has no \(key)") }
    return value
}

/// The feed without its signature comment, plus the signature and length the comment names.
/// The same rule as Sparkle's SPUExtractAppcastContent: the last prefix in the file counts.
func split(feed: Data) throws -> (content: Data, signature: Data, length: Int) {
    guard let prefix = feed.range(of: Data(signaturePrefix.utf8), options: .backwards),
          let suffix = feed.range(of: Data("-->".utf8), in: prefix.upperBound..<feed.endIndex),
          let block = String(data: feed[prefix.upperBound..<suffix.lowerBound], encoding: .utf8) else {
        throw Failure(description: "the feed has no signature")
    }
    var signature: Data?
    var length: Int?
    for line in block.split(separator: "\n") {
        if line.hasPrefix("edSignature:") {
            signature = Data(base64Encoded: line.dropFirst("edSignature:".count).trimmingCharacters(in: .whitespaces))
        } else if line.hasPrefix("length:") {
            length = Int(line.dropFirst("length:".count).trimmingCharacters(in: .whitespaces))
        }
    }
    guard let signature, signature.count == 64, let length else { throw Failure(description: "the feed's signature is malformed") }
    return (Data(feed[feed.startIndex..<prefix.lowerBound]), signature, length)
}

/// What the app will check: the feed's signature and length, then the item against the zip.
func check(feed: Data, zip: String, key: Curve25519.Signing.PublicKey) throws {
    let (content, signature, length) = try split(feed: feed)
    guard length == content.count else { throw Failure(description: "the feed says it is \(length) bytes long, it is \(content.count)") }
    guard key.isValidSignature(signature, for: content) else { throw Failure(description: "the feed's signature does not match the public key") }

    let document = try XMLDocument(data: content)
    let items = try document.nodes(forXPath: "/rss/channel/item")
    guard items.count == 1, let item = items.first as? XMLElement else { throw Failure(description: "the feed should have one item, it has \(items.count)") }
    func text(_ name: String) throws -> String {
        guard let value = item.elements(forName: name).first?.stringValue, !value.isEmpty else { throw Failure(description: "the feed's item has no \(name)") }
        return value
    }
    guard let enclosure = item.elements(forName: "enclosure").first else { throw Failure(description: "the feed's item has no enclosure") }
    func attribute(_ name: String) throws -> String {
        guard let value = enclosure.attribute(forName: name)?.stringValue, !value.isEmpty else { throw Failure(description: "the enclosure has no \(name)") }
        return value
    }

    let archive = try Data(contentsOf: URL(fileURLWithPath: zip))
    let plist = try infoPlist(inZip: zip)
    guard try text("sparkle:version") == string(plist, "CFBundleVersion") else { throw Failure(description: "the feed names another build than the zip holds") }
    guard try text("sparkle:shortVersionString") == string(plist, "CFBundleShortVersionString") else { throw Failure(description: "the feed names another version than the zip holds") }
    guard try text("sparkle:minimumSystemVersion") == string(plist, "LSMinimumSystemVersion") else { throw Failure(description: "the feed names another minimum macOS than the zip holds") }
    guard try attribute("length") == String(archive.count) else { throw Failure(description: "the feed names another length than the zip has") }
    // Plain HTTP only from this Mac, for a test; Sparkle downloads nothing but HTTP(S).
    guard let url = URL(string: try attribute("url")), let host = url.host,
          url.scheme == "https" || url.scheme == "http" && ["127.0.0.1", "localhost"].contains(host) else {
        throw Failure(description: "the download URL is not HTTPS")
    }
    guard let archiveSignature = Data(base64Encoded: try attribute("sparkle:edSignature")), archiveSignature.count == 64,
          key.isValidSignature(archiveSignature, for: archive) else {
        throw Failure(description: "the zip's signature in the feed does not match the public key")
    }
}

func sign(zip: String, url: String, notes: String, key: Curve25519.Signing.PublicKey, output: String) throws {
    // Everything on standard input up to its end, so the key never touches a file here.
    let input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard let seed = Data(base64Encoded: input), seed.count == 32 else {
        throw Failure(description: "standard input is not the base64 of a 32-byte private key")
    }
    let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    guard privateKey.publicKey.rawRepresentation == key.rawRepresentation else {
        throw Failure(description: "the private key does not go with the public key")
    }

    let archive = try Data(contentsOf: URL(fileURLWithPath: zip))
    let plist = try infoPlist(inZip: zip)
    let version = try string(plist, "CFBundleShortVersionString")
    let date = DateFormatter()
    date.locale = Locale(identifier: "en_US_POSIX")
    date.timeZone = TimeZone(identifier: "UTC")
    date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"

    var lines = [
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>",
        "<rss version=\"2.0\" xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\">",
        "  <channel>",
        "    <title>\(xml(try string(plist, "CFBundleName")))</title>",
        "    <item>",
        "      <title>\(xml(version))</title>",
        "      <pubDate>\(date.string(from: Date()))</pubDate>",
        "      <sparkle:version>\(xml(try string(plist, "CFBundleVersion")))</sparkle:version>",
        "      <sparkle:shortVersionString>\(xml(version))</sparkle:shortVersionString>",
        "      <sparkle:minimumSystemVersion>\(xml(try string(plist, "LSMinimumSystemVersion")))</sparkle:minimumSystemVersion>",
        // The app is built for Apple silicon only.
        "      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>",
    ]
    let text = try String(contentsOfFile: notes, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    if !text.isEmpty { lines.append("      <description sparkle:format=\"markdown\">\(cdata(text))</description>") }
    lines += [
        "      <enclosure url=\"\(xml(url))\" length=\"\(archive.count)\" type=\"application/octet-stream\" sparkle:edSignature=\"\(try privateKey.signature(for: archive).base64EncodedString())\"/>",
        "    </item>",
        "  </channel>",
        "</rss>",
        "",
    ]
    let content = Data(lines.joined(separator: "\n").utf8)
    var feed = content
    feed.append(Data("\(signaturePrefix)edSignature: \(try privateKey.signature(for: content).base64EncodedString())\nlength: \(content.count)\n-->\n".utf8))
    try check(feed: feed, zip: zip, key: key)
    try feed.write(to: URL(fileURLWithPath: output), options: .atomic)
}

/// Writes a new private key to `output`, which must not exist, and returns the public key.
func makeKey(output: String) throws -> String {
    let key = Curve25519.Signing.PrivateKey()
    // O_EXCL: never over an existing key. Mode 0600 from the start, not set afterwards.
    let descriptor = open(output, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard descriptor >= 0 else { throw Failure(description: "cannot create \(output): \(String(cString: strerror(errno)))") }
    let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try file.write(contentsOf: Data((key.rawRepresentation.base64EncodedString() + "\n").utf8))
    try file.close()
    return key.publicKey.rawRepresentation.base64EncodedString()
}

// MARK: Arguments

var arguments = Array(CommandLine.arguments.dropFirst())
let usage = "usage: appcast.swift key --output … | appcast.swift sign --zip … --url … --notes … --public-key … --output … < private key | appcast.swift check --feed … --zip … --public-key …"
guard let command = arguments.first, ["key", "sign", "check"].contains(command) else { fail(usage) }
arguments.removeFirst()
var options: [String: String] = [:]
while arguments.count >= 2, arguments[0].hasPrefix("--") {
    options[String(arguments[0].dropFirst(2))] = arguments[1]
    arguments.removeFirst(2)
}
guard arguments.isEmpty else { fail(usage) }
func option(_ name: String) -> String {
    guard let value = options[name], !value.isEmpty else { fail("\(command) needs --\(name)\n\(usage)") }
    return value
}

do {
    if command == "key" {
        let output = option("output")
        print("public key (sparkle_public_key in Scripts/bundle.sh): \(try makeKey(output: output))")
        print("private key: \(output). Store it as the SPARKLE_PRIVATE_KEY secret and offline, then delete the file.")
        exit(0)
    }
    let key = try publicKey(option("public-key"))
    if command == "sign" {
        try sign(zip: option("zip"), url: option("url"), notes: option("notes"), key: key, output: option("output"))
        print("signed feed: \(option("output"))")
    } else {
        try check(feed: Data(contentsOf: URL(fileURLWithPath: option("feed"))), zip: option("zip"), key: key)
        print("the feed and the zip match the public key")
    }
} catch {
    fail("\(error)")
}
