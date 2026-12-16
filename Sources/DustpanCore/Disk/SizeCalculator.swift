import Foundation

/// The size of a tree as `SizeCalculator` measured it.
public struct TreeSize: Equatable, Sendable {
    public var bytes: Int64
    /// True when the volume clones files but some file came without its clone facts: `bytes` counts it whole, so the
    /// real figure may be lower ("up to").
    public var isUpperBound: Bool

    public init(bytes: Int64, isUpperBound: Bool) {
        self.bytes = bytes
        self.isUpperBound = isUpperBound
    }
}

/// Sums the allocated (on-disk) size of a tree with `getattrlistbulk(2)`, without following symlinks or crossing
/// into another volume. A full APFS clone is counted once when all its copies are inside the tree, and as 0 when a
/// copy outside holds its blocks; partial clones are not recognised and count whole.
public struct SizeCalculator: Sendable {
    typealias EntryReader = @Sendable (String) throws -> (device: UInt64, entries: [BulkEntry])

    private let volumeSupportsCloning: @Sendable (URL) -> Bool
    private let readEntries: EntryReader

    public init() { self.init(volumeSupportsCloning: Self.liveCloningSupport) }

    /// - Parameters:
    ///   - volumeSupportsCloning: whether the volume of the (canonical) root clones files; asked only when a file
    ///     came without clone facts.
    ///   - readEntries: device and entries of one directory path; the live reader opens, reads and closes it.
    init(
        volumeSupportsCloning: @escaping @Sendable (URL) -> Bool = Self.liveCloningSupport,
        readEntries: @escaping EntryReader = BulkDirectoryReader.readDirectory(atPath:)
    ) {
        self.volumeSupportsCloning = volumeSupportsCloning
        self.readEntries = readEntries
    }

    @Sendable static func liveCloningSupport(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsFileCloningKey]))?.volumeSupportsFileCloning == true
    }

    /// Allocated bytes under `url`; the same as `measure(url).bytes`.
    public func allocatedSize(of url: URL) throws -> Int64 {
        try measure(url).bytes
    }

    /// Allocated bytes under `url` (its `realpath`). A hard-linked file is counted once per call; a subdirectory that
    /// cannot be opened or read, or that lies on another device, is skipped; directories themselves count 0. Throws
    /// only when `url` itself cannot be read.
    ///
    /// An entry whose attributes the file system could not read (`ATTR_CMN_ERROR` non-zero) is skipped on its own,
    /// and a directory so reported is not walked; the rest of its directory still counts. Such a skip does not make
    /// the size an upper bound: "up to" says the real figure may be lower, while a skipped entry can only make it
    /// higher, as an unreadable subdirectory does. The figure stays on the side of promising less.
    ///
    /// Subdirectories are opened by their full path: one whose path is longer than `PATH_MAX` fails to open
    /// (`ENAMETOOLONG`) and is skipped like any unreadable subdirectory, so very deep trees are counted short.
    public func measure(_ url: URL) throws -> TreeSize {
        guard let root = canonicalURL(url) else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT) }
        let rootPath = root.path(percentEncoded: false)
        var info = stat()
        guard lstat(rootPath, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        var tally = Tally()
        if info.st_mode & S_IFMT == S_IFDIR {
            try walk(rootPath, into: &tally)
        } else {
            tally.add(try BulkDirectoryReader.readItem(atPath: rootPath))
        }
        return TreeSize(bytes: tally.total, isUpperBound: tally.missingCloneFacts && volumeSupportsCloning(root))
    }

    /// Depth-first over directories with one descriptor open at a time: a directory is read whole and closed before
    /// the next one is opened. Only paths wait on the stack, so memory follows the tree's width, not its file count.
    private func walk(_ rootPath: String, into tally: inout Tally) throws {
        var rootDevice: UInt64?
        var pending = [rootPath]
        while let path = pending.popLast() {
            let read: (device: UInt64, entries: [BulkEntry])
            if let rootDevice {
                guard let child = try? readEntries(path), child.device == rootDevice else { continue }
                read = child
            } else {
                read = try readEntries(path)
                rootDevice = read.device
            }
            for entry in read.entries where entry.error == 0 {
                guard entry.type == fsobj_type_t(VDIR.rawValue) else {
                    tally.add(entry)
                    continue
                }
                guard !entry.name.isEmpty, entry.name != ".", entry.name != "..", !entry.name.contains("/") else {
                    continue
                }
                pending.append(path.hasSuffix("/") ? path + entry.name : path + "/" + entry.name)
            }
        }
    }
}

/// Running sum of one `measure` call.
private struct Tally {
    private struct CloneGroup {
        var refcount: UInt32
        var members: Set<UInt64> = []
        var allocated: Int64 = 0
    }

    private var counted: Int64 = 0
    private(set) var missingCloneFacts = false
    private var seenLinks = Set<UInt64>()
    private var clones: [UInt64: CloneGroup] = [:]

    /// Everything added so far. A clone group counts once when all its copies were added, otherwise 0: a copy
    /// outside the tree holds its blocks.
    var total: Int64 {
        clones.values.reduce(counted) { sum, group in
            group.members.count >= Int(group.refcount) ? sum + group.allocated : sum
        }
    }

    mutating func add(_ entry: BulkEntry) {
        if entry.linkCount > 1, !seenLinks.insert(entry.fileID).inserted { return }
        guard entry.type == fsobj_type_t(VREG.rawValue) else {
            counted += entry.allocated
            return
        }
        guard let cloneID = entry.cloneID, let refcount = entry.cloneRefcount else {
            missingCloneFacts = true
            counted += entry.allocated
            return
        }
        guard refcount > 1 else {
            counted += entry.allocated
            return
        }
        var group = clones[cloneID] ?? CloneGroup(refcount: refcount)
        group.members.insert(entry.fileID)
        group.allocated = max(group.allocated, entry.allocated)
        clones[cloneID] = group
    }
}
