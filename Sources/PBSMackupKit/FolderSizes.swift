import Darwin
import Foundation

/// On-disk size of a folder tree, for deciding what to exclude. Reads metadata only, never contents.
public struct FolderSizes: Codable, Equatable, Sendable {
    public struct Node: Codable, Equatable, Sendable {
        public var name: String
        public var isFolder: Bool
        /// Allocated bytes of this subtree, counted like Finder and `du`: hard links once, APFS
        /// clones in full.
        public var bytes: Int64
        /// Part of `bytes` in APFS clones whose blocks were already counted elsewhere. Only
        /// counted for items not auto-excluded, so `bytes - leftOut - shared` is new data.
        public var shared: Int64
        /// Part of `bytes` auto-excluded by the backup.
        public var leftOut: Int64
        public var files: Int
        /// Set when the backup auto-excludes this whole item.
        public var reason: Reason?
        /// Items of at least `FolderSizes.smallest`, largest first; the rest only count in `bytes`.
        public var children: [Node]

        public init(name: String, isFolder: Bool, bytes: Int64 = 0, shared: Int64 = 0, leftOut: Int64 = 0,
                    files: Int = 0, reason: Reason? = nil, children: [Node] = []) {
            self.name = name; self.isFolder = isFolder; self.bytes = bytes; self.shared = shared
            self.leftOut = leftOut; self.files = files; self.reason = reason; self.children = children
        }
    }

    public enum Reason: String, Codable, Sendable {
        /// Matches `Config.defaultExcludes`.
        case always
        /// Excluded from Time Machine, usually by its app.
        case timeMachine
        /// Mount point of another volume.
        case otherVolume
        /// Folder that exists only in iCloud.
        case cloudOnly
    }

    /// Totals for folders named in `Suggestions.names`, across the whole tree.
    public struct NameTotal: Codable, Equatable, Sendable {
        public var count: Int
        public var bytes: Int64
    }

    public var path: String
    public var root: Node
    public var measured: Date
    /// Count of folders that couldn't be read.
    public var unreadable: Int
    /// Logical size of iCloud-only files. They use no disk space and aren't backed up.
    public var cloudOnly: Int64
    public var names: [String: NameTotal]

    /// Items smaller than this aren't listed individually.
    public static let smallest: Int64 = 16 << 20

    public static func file(for source: String) -> URL {
        Paths.sizes.appendingPathComponent(Config.archiveName(for: source) + ".json")
    }

    public static func load(for source: String) -> FolderSizes? {
        guard let data = try? Data(contentsOf: file(for: source)) else { return nil }
        return (try? JSONDecoder.iso8601.decode(FolderSizes.self, from: data)).flatMap { $0.path == source ? $0 : nil }
    }

    public func save() throws -> URL {
        let file = FolderSizes.file(for: path)
        try Paths.createLeftOutOfBackups(Paths.sizes)
        try JSONEncoder.iso8601.encode(self).write(to: file, options: .atomic)
        // Folder names are private: owner-only.
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }

    /// Measures `path`. Costs about one listing of every file.
    public static func measure(_ path: String, names: Set<String> = Suggestions.names,
                               smallest: Int64 = FolderSizes.smallest) throws -> FolderSizes {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw Client.Failure(description: "\(path) is not a folder that can be read.")
        }
        let scan = Scan(device: info.st_dev, names: names, smallest: smallest)
        defer { scan.buffer.deallocate() }
        var root = scan.folder(path, relative: "", name: path, included: true, countNames: true)
        root.reason = nil
        return FolderSizes(path: path, root: root, measured: Date(), unreadable: scan.unreadable,
                           cloudOnly: scan.cloudOnly, names: scan.totals)
    }
}

/// Single tree walk using `getattrlistbulk`, which fetches a whole directory's attributes in a
/// few calls.
private final class Scan {
    let device: dev_t
    let names: Set<String>
    let smallest: Int64
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 18, alignment: 8)
    var clones = Set<UInt64>()
    var links = Set<UInt64>()
    var unreadable = 0
    var cloudOnly: Int64 = 0
    var totals: [String: FolderSizes.NameTotal] = [:]

    private let alwaysNames = Set(Config.defaultExcludes.filter { !$0.contains("/") })
    private let alwaysPaths = Set(Config.defaultExcludes.filter { $0.hasPrefix("/") }.map { String($0.dropFirst()) })

    init(device: dev_t, names: Set<String>, smallest: Int64) {
        self.device = device
        self.names = names
        self.smallest = smallest
    }

    private struct Entry {
        var name = ""
        var type: UInt32 = 0
        var device: dev_t = 0
        var flags: UInt32 = 0
        var allocated: Int64 = 0
    }

    func folder(_ path: String, relative: String, name: String, included: Bool, countNames: Bool) -> FolderSizes.Node {
        var node = FolderSizes.Node(name: name, isFolder: true)
        let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { unreadable += 1; return node }

        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(
            ATTR_CMN_ERROR | ATTR_CMN_NAME | ATTR_CMN_DEVID | ATTR_CMN_OBJTYPE | ATTR_CMN_FLAGS | ATTR_CMN_FILEID)
        // ATTR_FILE_TOTALSIZE is the logical size, ATTR_FILE_ALLOCSIZE the size on disk.
        request.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_TOTALSIZE | ATTR_FILE_ALLOCSIZE)
        // Extended common attributes go in forkattr when FSOPT_ATTR_CMN_EXTENDED is set.
        request.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID | ATTR_CMNEXT_EXT_FLAGS)

        var folders: [Entry] = []
        var big: [Entry] = []
        while true {
            let count = getattrlistbulk(descriptor, &request, buffer, 1 << 18, UInt64(FSOPT_ATTR_CMN_EXTENDED))
            if count <= 0 { break }
            var entry = buffer
            for _ in 0..<count {
                // Entry layout: length, returned-attributes set, then values in bit order.
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                defer { entry += length }
                var at = entry + MemoryLayout<UInt32>.size
                func take<T>(_ type: T.Type) -> T {
                    defer { at += MemoryLayout<T>.size }
                    return at.loadUnaligned(as: T.self)
                }
                let returned = take(attribute_set_t.self)
                func has(_ group: attrgroup_t, _ attribute: Int32) -> Bool { group & attrgroup_t(attribute) != 0 }
                if has(returned.commonattr, ATTR_CMN_ERROR), take(UInt32.self) != 0 { continue }
                var found = Entry()
                var namePointer: UnsafeMutableRawPointer?
                if has(returned.commonattr, ATTR_CMN_NAME) {
                    // attr_dataoffset is relative to the attrreference_t itself.
                    namePointer = at + Int(at.loadUnaligned(as: attrreference_t.self).attr_dataoffset)
                    at += MemoryLayout<attrreference_t>.size
                }
                if has(returned.commonattr, ATTR_CMN_DEVID) { found.device = take(dev_t.self) }
                if has(returned.commonattr, ATTR_CMN_OBJTYPE) { found.type = take(UInt32.self) }
                if has(returned.commonattr, ATTR_CMN_FLAGS) { found.flags = take(UInt32.self) }
                var fileID: UInt64 = 0
                if has(returned.commonattr, ATTR_CMN_FILEID) { fileID = take(UInt64.self) }
                var linkCount: UInt32 = 1, logical: Int64 = 0
                if has(returned.fileattr, ATTR_FILE_LINKCOUNT) { linkCount = take(UInt32.self) }
                if has(returned.fileattr, ATTR_FILE_TOTALSIZE) { logical = take(Int64.self) }
                if has(returned.fileattr, ATTR_FILE_ALLOCSIZE) { found.allocated = take(Int64.self) }
                var cloneID: UInt64 = 0, extendedFlags: UInt64 = 0
                if has(returned.forkattr, ATTR_CMNEXT_CLONEID) { cloneID = take(UInt64.self) }
                if has(returned.forkattr, ATTR_CMNEXT_EXT_FLAGS) { extendedFlags = take(UInt64.self) }

                if found.type == VDIR.rawValue {
                    found.name = namePointer.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? ""
                    folders.append(found)
                    continue
                }
                if found.flags & UInt32(SF_DATALESS) != 0 { cloudOnly += logical }
                // Count hard-linked files only at the first name seen.
                if linkCount > 1, !links.insert(fileID).inserted { continue }
                node.files += 1
                node.bytes += found.allocated
                if included, extendedFlags & UInt64(EF_MAY_SHARE_BLOCKS) != 0, cloneID != 0, !clones.insert(cloneID).inserted {
                    node.shared += found.allocated
                }
                if found.allocated >= smallest {
                    found.name = namePointer.map { String(cString: $0.assumingMemoryBound(to: CChar.self)) } ?? ""
                    big.append(found)
                }
            }
        }
        close(descriptor)

        for file in big {
            var child = FolderSizes.Node(name: file.name, isFolder: false, bytes: file.allocated, files: 1)
            if alwaysNames.contains(file.name) || markedForTimeMachine(path + "/" + file.name) {
                child.reason = alwaysNames.contains(file.name) ? .always : .timeMachine
                child.leftOut = file.allocated
                node.leftOut += file.allocated
            }
            node.children.append(child)
        }
        for found in folders {
            let childPath = path + "/" + found.name
            let childRelative = relative.isEmpty ? found.name : relative + "/" + found.name
            var child: FolderSizes.Node
            if found.device != device {
                child = .init(name: found.name, isFolder: true, reason: .otherVolume)
            } else if found.flags & UInt32(SF_DATALESS) != 0 {
                // Listing a dataless folder makes macOS download it.
                child = .init(name: found.name, isFolder: true, reason: .cloudOnly)
            } else {
                var reason: FolderSizes.Reason?
                if alwaysNames.contains(found.name) || alwaysPaths.contains(childRelative) {
                    reason = .always
                } else if markedForTimeMachine(childPath) {
                    reason = .timeMachine
                }
                let named = countNames && reason == nil && names.contains(found.name)
                child = folder(childPath, relative: childRelative, name: found.name, included: included && reason == nil,
                               countNames: countNames && reason == nil && !named)
                child.reason = reason
                if reason != nil {
                    child.leftOut = child.bytes
                } else if named {
                    totals[found.name, default: .init(count: 0, bytes: 0)].count += 1
                    totals[found.name]!.bytes += child.bytes - child.leftOut
                }
            }
            node.bytes += child.bytes
            node.shared += child.shared
            node.leftOut += child.leftOut
            node.files += child.files
            if child.bytes >= smallest || child.reason == .otherVolume || child.reason == .cloudOnly {
                node.children.append(child)
            }
        }
        node.children.sort { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
        return node
    }

    private func markedForTimeMachine(_ path: String) -> Bool {
        getxattr(path, SampleCheck.timeMachineExclusion, nil, 0, 0, XATTR_NOFOLLOW) >= 0
    }
}
