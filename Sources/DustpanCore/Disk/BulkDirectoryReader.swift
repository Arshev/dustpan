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
    /// `ATTR_CMN_ERROR`: non-zero when the file system could not read this entry's attributes. The other fields are
    /// then whatever it managed to return, if anything; the entry must not be counted.
    var error: UInt32 = 0
}

/// Reads whole directories with `getattrlistbulk(2)`: one call returns the name, type, inode, link count, allocated
/// size and APFS clone facts of many entries at once, which is what makes sizing fast.
enum BulkDirectoryReader {
    private static let bufferSize = 256 * 1024

    // The constants from <sys/attr.h> import with mixed integer types.
    static let cmnName = attrgroup_t(truncatingIfNeeded: ATTR_CMN_NAME)
    static let cmnObjType = attrgroup_t(truncatingIfNeeded: ATTR_CMN_OBJTYPE)
    static let cmnFileID = attrgroup_t(truncatingIfNeeded: ATTR_CMN_FILEID)
    static let cmnReturnedAttrs = attrgroup_t(truncatingIfNeeded: ATTR_CMN_RETURNED_ATTRS)
    static let cmnError = attrgroup_t(truncatingIfNeeded: ATTR_CMN_ERROR)
    static let fileLinkCount = attrgroup_t(truncatingIfNeeded: ATTR_FILE_LINKCOUNT)
    static let fileAllocSize = attrgroup_t(truncatingIfNeeded: ATTR_FILE_ALLOCSIZE)
    static let cmnExtCloneID = attrgroup_t(truncatingIfNeeded: ATTR_CMNEXT_CLONEID)
    static let cmnExtCloneRefcount = attrgroup_t(truncatingIfNeeded: ATTR_CMNEXT_CLONE_REFCNT)
    /// Without `FSOPT_PACK_INVAL_ATTRS`: only returned attributes are packed, so `returned_attrs` is the exact layout.
    private static let options = UInt32(truncatingIfNeeded: FSOPT_ATTR_CMN_EXTENDED)
    private static let noFollow = UInt32(truncatingIfNeeded: FSOPT_NOFOLLOW)

    /// - Parameter bulk: also asks for `ATTR_CMN_ERROR`. Without it one entry whose attributes cannot be read can fail
    ///   the whole `getattrlistbulk` call, and the walk would drop the directory; with it that entry alone reports
    ///   its error. `getattrlist(2)` does not document the attribute, so `readItem` does not ask for it.
    static func request(bulk: Bool) -> attrlist {
        var list = attrlist()
        list.bitmapcount = u_short(truncatingIfNeeded: ATTR_BIT_MAP_COUNT)
        list.commonattr = cmnName | cmnObjType | cmnFileID | cmnReturnedAttrs | (bulk ? cmnError : 0)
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
        var list = request(bulk: true)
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
                guard length > 0, offset + length <= bufferSize else { throw POSIXError(.EBADMSG) }
                entries.append(try parse(UnsafeRawBufferPointer(start: buffer + offset, count: length)))
                offset += length
            }
        }
    }

    /// The same facts for one non-directory item at `path`, read with `getattrlist(2)` without following a symlink.
    static func readItem(atPath path: String) throws -> BulkEntry {
        var list = request(bulk: false)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 8)
        defer { buffer.deallocate() }
        while getattrlist(path, &list, buffer, 4096, options | noFollow) != 0 {
            if errno != EINTR { throw posixError() }
        }
        let length = min(Int(buffer.loadUnaligned(as: UInt32.self)), 4096)
        return try parse(UnsafeRawBufferPointer(start: buffer, count: length))
    }

    /// Decodes one record: u_int32 length, the returned `attribute_set_t`, then `ATTR_CMN_ERROR` when returned (it
    /// comes right after the attribute set, ahead of the name: `man getattrlistbulk`), then each other returned
    /// attribute in bit order within its group (common, file, then extended common). Only returned attributes are
    /// packed: a directory gets no file attributes at all. Throws `EBADMSG` when the record is shorter than its
    /// attributes or its name.
    static func parse(_ record: UnsafeRawBufferPointer) throws -> BulkEntry {
        var cursor = MemoryLayout<UInt32>.size
        func take<T>(_: T.Type) throws -> T {
            guard cursor + MemoryLayout<T>.size <= record.count else { throw POSIXError(.EBADMSG) }
            defer { cursor += MemoryLayout<T>.size }
            return record.loadUnaligned(fromByteOffset: cursor, as: T.self)
        }
        let returned = try take(attribute_set_t.self)
        var entry = BulkEntry(
            name: "", type: fsobj_type_t(VNON.rawValue), fileID: 0, linkCount: 1, allocated: 0, cloneID: nil,
            cloneRefcount: nil)

        if returned.commonattr & cmnError != 0 { entry.error = try take(UInt32.self) }
        if returned.commonattr & cmnName != 0 {
            let start = cursor
            let reference = try take(attrreference_t.self)
            let nameStart = start + Int(reference.attr_dataoffset)
            let nameLength = Int(reference.attr_length)
            guard nameLength > 0, nameStart >= 0, nameStart + nameLength <= record.count else {
                throw POSIXError(.EBADMSG)
            }
            // The length counts the terminating NUL.
            entry.name = String(decoding: record[nameStart..<(nameStart + nameLength - 1)], as: UTF8.self)
        }
        if returned.commonattr & cmnObjType != 0 { entry.type = try take(fsobj_type_t.self) }
        if returned.commonattr & cmnFileID != 0 { entry.fileID = try take(UInt64.self) }
        if returned.fileattr & fileLinkCount != 0 { entry.linkCount = try take(UInt32.self) }
        if returned.fileattr & fileAllocSize != 0 { entry.allocated = try take(Int64.self) }
        if returned.forkattr & cmnExtCloneID != 0 { entry.cloneID = try take(UInt64.self) }
        if returned.forkattr & cmnExtCloneRefcount != 0 { entry.cloneRefcount = try take(UInt32.self) }
        return entry
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
