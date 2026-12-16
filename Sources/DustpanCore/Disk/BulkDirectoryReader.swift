import Foundation

/// One entry as `getattrlistbulk(2)` reports it. The clone fields are nil when the file system did not return them.
/// A returned 0 is kept: APFS gives refcount 0 for a file without data extents (empty, or compressed into its resource
/// fork), and HFS+ gives 0 for both.
struct BulkEntry: Equatable, Sendable {
    var name: String
    var type: fsobj_type_t
    var fileID: UInt64
    var linkCount: UInt32
    /// Bytes allocated for all forks of a file; 0 for a directory.
    var allocated: Int64
    var cloneID: UInt64?
    var cloneRefcount: UInt32?
}

/// Reads whole directories with `getattrlistbulk(2)`: one call returns the name, type, inode, link count, allocated
/// size and APFS clone facts of many entries at once, which is what makes sizing fast.
enum BulkDirectoryReader {
    private static let bufferSize = 256 * 1024

    // Values from <sys/attr.h>; the imported constants have mixed integer types.
    private static let cmnName: attrgroup_t = 0x0000_0001
    private static let cmnObjType: attrgroup_t = 0x0000_0008
    private static let cmnFileID: attrgroup_t = 0x0200_0000
    private static let cmnReturnedAttrs: attrgroup_t = 0x8000_0000
    private static let fileLinkCount: attrgroup_t = 0x0000_0001
    private static let fileAllocSize: attrgroup_t = 0x0000_0004
    private static let cmnExtCloneID: attrgroup_t = 0x0000_0100
    private static let cmnExtCloneRefcount: attrgroup_t = 0x0000_1000
    /// `FSOPT_ATTR_CMN_EXTENDED | FSOPT_PACK_INVAL_ATTRS`.
    private static let options: UInt32 = 0x20 | 0x08
    private static let noFollow: UInt32 = 0x01

    private static func request() -> attrlist {
        var list = attrlist()
        list.bitmapcount = u_short(truncatingIfNeeded: ATTR_BIT_MAP_COUNT)
        list.commonattr = cmnName | cmnObjType | cmnFileID | cmnReturnedAttrs
        list.fileattr = fileLinkCount | fileAllocSize
        // With FSOPT_ATTR_CMN_EXTENDED the forkattr field carries ATTR_CMNEXT_* attributes.
        list.forkattr = cmnExtCloneID | cmnExtCloneRefcount
        return list
    }

    /// The device and every entry of the directory at `path`. Opens it without following any symlink on the way,
    /// reads all batches and closes it before returning, so a walk holds one descriptor at a time.
    static func readDirectory(atPath path: String) throws -> (device: UInt64, entries: [BulkEntry]) {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        return (UInt64(UInt32(bitPattern: info.st_dev)), try read(fd: fd))
    }

    /// Every entry of the open directory `fd`: all `getattrlistbulk` batches until it reports the end.
    static func read(fd: Int32) throws -> [BulkEntry] {
        var list = request()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 8)
        defer { buffer.deallocate() }
        var entries: [BulkEntry] = []
        while true {
            let count = getattrlistbulk(fd, &list, buffer, bufferSize, UInt64(options))
            if count < 0 {
                if errno == EINTR { continue }
                throw posixError()
            }
            if count == 0 { return entries }
            var offset = 0
            for _ in 0..<count {
                guard offset + 4 <= bufferSize else { throw POSIXError(.EBADMSG) }
                let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                guard length > 0, offset + length <= bufferSize,
                    let entry = parse(UnsafeRawBufferPointer(start: buffer + offset, count: length))
                else { throw POSIXError(.EBADMSG) }
                entries.append(entry)
                offset += length
            }
        }
    }

    /// The same facts for one non-directory item at `path`, read with `getattrlist(2)` without following a symlink.
    static func readItem(atPath path: String) throws -> BulkEntry {
        var list = request()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 8)
        defer { buffer.deallocate() }
        while getattrlist(path, &list, buffer, 4096, options | noFollow) != 0 {
            if errno != EINTR { throw posixError() }
        }
        let length = min(Int(buffer.loadUnaligned(as: UInt32.self)), 4096)
        guard let entry = parse(UnsafeRawBufferPointer(start: buffer, count: length)) else {
            throw POSIXError(.EBADMSG)
        }
        return entry
    }

    /// Decodes one record: u_int32 length, the returned `attribute_set_t`, then each returned attribute in bit order
    /// within its group (common, file, then extended common). Only returned attributes are packed: a directory gets
    /// no file attributes at all. Nil when the record is shorter than its attributes.
    static func parse(_ record: UnsafeRawBufferPointer) -> BulkEntry? {
        var cursor = MemoryLayout<UInt32>.size
        func take<T>(_: T.Type) -> T? {
            guard cursor + MemoryLayout<T>.size <= record.count else { return nil }
            defer { cursor += MemoryLayout<T>.size }
            return record.loadUnaligned(fromByteOffset: cursor, as: T.self)
        }
        guard let returned = take(attribute_set_t.self) else { return nil }
        var entry = BulkEntry(
            name: "", type: fsobj_type_t(VNON.rawValue), fileID: 0, linkCount: 1, allocated: 0, cloneID: nil,
            cloneRefcount: nil)

        if returned.commonattr & cmnName != 0 {
            let start = cursor
            guard let reference = take(attrreference_t.self) else { return nil }
            let nameStart = start + Int(reference.attr_dataoffset)
            let nameLength = Int(reference.attr_length)
            guard nameLength > 0, nameStart >= 0, nameStart + nameLength <= record.count else { return nil }
            // The length counts the terminating NUL.
            entry.name = String(decoding: record[nameStart..<(nameStart + nameLength - 1)], as: UTF8.self)
        }
        if returned.commonattr & cmnObjType != 0 {
            guard let type = take(fsobj_type_t.self) else { return nil }
            entry.type = type
        }
        if returned.commonattr & cmnFileID != 0 {
            guard let id = take(UInt64.self) else { return nil }
            entry.fileID = id
        }
        if returned.fileattr & fileLinkCount != 0 {
            guard let links = take(UInt32.self) else { return nil }
            entry.linkCount = links
        }
        if returned.fileattr & fileAllocSize != 0 {
            guard let allocated = take(Int64.self) else { return nil }
            entry.allocated = allocated
        }
        if returned.forkattr & cmnExtCloneID != 0 {
            guard let id = take(UInt64.self) else { return nil }
            entry.cloneID = id
        }
        if returned.forkattr & cmnExtCloneRefcount != 0 {
            guard let refcount = take(UInt32.self) else { return nil }
            entry.cloneRefcount = refcount
        }
        return entry
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
