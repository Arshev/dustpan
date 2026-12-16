import Foundation
import Testing

@testable import DustpanCore

/// The record parser on hand-built `getattrlistbulk` records: only returned attributes are packed, in bit order.
struct BulkDirectoryReaderTests {
    private typealias Reader = BulkDirectoryReader

    /// Fields of one record; a nil field is left out of the record and its bit stays clear.
    private struct Fields {
        var name: String? = "entry"
        var type: UInt32? = UInt32(VREG.rawValue)
        var fileID: UInt64? = 0x1122_3344_5566_7788
        var linkCount: UInt32? = 3
        var allocated: Int64? = 1_048_576
        var cloneID: UInt64? = 0x0102_0304_0506_0708
        var cloneRefcount: UInt32? = 2
        /// `ATTR_CMN_ERROR`: packed right after the attribute set, ahead of the name, when not nil.
        var error: UInt32? = nil
    }

    private func record(_ fields: Fields) -> [UInt8] {
        var common: attrgroup_t = Reader.cmnReturnedAttrs
        var file: attrgroup_t = 0
        var fork: attrgroup_t = 0
        var body: [UInt8] = []
        func put<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { body += $0 } }

        if let error = fields.error { common |= Reader.cmnError; put(error) }
        // The attrreference to the name comes next; its offset is patched below.
        var nameReferenceAt: Int?
        if fields.name != nil {
            common |= Reader.cmnName
            nameReferenceAt = body.count
            put(Int32(0))
            put(UInt32(0))
        }
        if let type = fields.type { common |= Reader.cmnObjType; put(type) }
        if let id = fields.fileID { common |= Reader.cmnFileID; put(id) }
        if let links = fields.linkCount { file |= Reader.fileLinkCount; put(links) }
        if let allocated = fields.allocated { file |= Reader.fileAllocSize; put(allocated) }
        if let id = fields.cloneID { fork |= Reader.cmnExtCloneID; put(id) }
        if let refcount = fields.cloneRefcount { fork |= Reader.cmnExtCloneRefcount; put(refcount) }

        let header = 4 + MemoryLayout<attribute_set_t>.size
        if let name = fields.name, let at = nameReferenceAt {
            let nameStart = body.count
            body += Array(name.utf8) + [0]
            while body.count % 4 != 0 { body.append(0) }
            let offset = Int32(nameStart - at)
            let length = UInt32(name.utf8.count + 1)
            withUnsafeBytes(of: offset.littleEndian) { body.replaceSubrange(at..<(at + 4), with: $0) }
            withUnsafeBytes(of: length.littleEndian) { body.replaceSubrange((at + 4)..<(at + 8), with: $0) }
        }

        var out: [UInt8] = []
        func head<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { out += $0 } }
        head(UInt32(header + body.count))
        for group in [common, 0, 0, file, fork] { head(group) }
        return out + body
    }

    private func parse(_ bytes: [UInt8]) throws -> BulkEntry {
        try bytes.withUnsafeBytes { try Reader.parse($0) }
    }

    @Test func masksMatchSDKValues() {
        #expect(Reader.cmnName == 0x0000_0001)
        #expect(Reader.cmnObjType == 0x0000_0008)
        #expect(Reader.cmnFileID == 0x0200_0000)
        #expect(Reader.cmnReturnedAttrs == 0x8000_0000)
        #expect(Reader.cmnError == 0x2000_0000)
        #expect(Reader.fileLinkCount == 0x0000_0001)
        #expect(Reader.fileAllocSize == 0x0000_0004)
        #expect(Reader.cmnExtCloneID == 0x0000_0100)
        #expect(Reader.cmnExtCloneRefcount == 0x0000_1000)
    }

    /// Directory reads ask for `ATTR_CMN_ERROR`, so one unreadable entry cannot fail the whole batch; the single-item
    /// read through `getattrlist(2)`, which does not document it, does not.
    @Test func bulkRequestAsksForEntryErrors() {
        #expect(Reader.request(bulk: true).commonattr & Reader.cmnError != 0)
        #expect(Reader.request(bulk: false).commonattr & Reader.cmnError == 0)
        #expect(Reader.request(bulk: true).commonattr & ~Reader.cmnError == Reader.request(bulk: false).commonattr)
    }

    @Test func fullFileRecord() throws {
        #expect(
            try parse(record(Fields()))
                == BulkEntry(
                    name: "entry", type: fsobj_type_t(VREG.rawValue), fileID: 0x1122_3344_5566_7788, linkCount: 3,
                    allocated: 1_048_576, cloneID: 0x0102_0304_0506_0708, cloneRefcount: 2))
    }

    @Test func directoryRecordWithoutFileGroup() throws {
        var fields = Fields()
        fields.name = "folder"
        fields.type = UInt32(VDIR.rawValue)
        fields.linkCount = nil
        fields.allocated = nil
        fields.cloneRefcount = 0
        #expect(
            try parse(record(fields))
                == BulkEntry(
                    name: "folder", type: fsobj_type_t(VDIR.rawValue), fileID: 0x1122_3344_5566_7788, linkCount: 1,
                    allocated: 0, cloneID: 0x0102_0304_0506_0708, cloneRefcount: 0))
    }

    @Test func fileRecordWithoutCloneFacts() throws {
        var fields = Fields()
        fields.cloneID = nil
        fields.cloneRefcount = nil
        let entry = try parse(record(fields))
        #expect(entry.cloneID == nil)
        #expect(entry.cloneRefcount == nil)
        #expect(entry.allocated == 1_048_576)
        #expect(entry.name == "entry")
    }

    @Test func missingMiddleAttributeKeepsLaterFieldsAligned() throws {
        var noFileID = Fields()
        noFileID.fileID = nil
        let first = try parse(record(noFileID))
        #expect(first.fileID == 0)
        #expect(first.linkCount == 3)
        #expect(first.allocated == 1_048_576)
        #expect(first.cloneID == 0x0102_0304_0506_0708)
        #expect(first.cloneRefcount == 2)
        #expect(first.name == "entry")

        var noLinkCount = Fields()
        noLinkCount.linkCount = nil
        noLinkCount.cloneID = nil
        let second = try parse(record(noLinkCount))
        #expect(second.fileID == 0x1122_3344_5566_7788)
        #expect(second.linkCount == 1)
        #expect(second.allocated == 1_048_576)
        #expect(second.cloneID == nil)
        #expect(second.cloneRefcount == 2)
    }

    /// An entry the file system could not read: the error word sits between the attribute set and the name, and
    /// whatever else came back is still read in place.
    @Test func recordWithErrorKeepsLaterFieldsAligned() throws {
        var failing = Fields()
        failing.error = UInt32(EACCES)
        failing.linkCount = nil
        failing.allocated = nil
        failing.cloneID = nil
        failing.cloneRefcount = nil
        #expect(
            try parse(record(failing))
                == BulkEntry(
                    name: "entry", type: fsobj_type_t(VREG.rawValue), fileID: 0x1122_3344_5566_7788, linkCount: 1,
                    allocated: 0, cloneID: nil, cloneRefcount: nil, error: UInt32(EACCES)))

        var nameOnly = Fields()
        nameOnly.name = "locked"
        nameOnly.error = UInt32(EIO)
        nameOnly.type = nil
        nameOnly.fileID = nil
        nameOnly.linkCount = nil
        nameOnly.allocated = nil
        nameOnly.cloneID = nil
        nameOnly.cloneRefcount = nil
        let entry = try parse(record(nameOnly))
        #expect(entry.name == "locked")
        #expect(entry.error == UInt32(EIO))

        var fine = Fields()
        fine.error = 0
        let ok = try parse(record(fine))
        #expect(ok.error == 0)
        #expect(ok.name == "entry")
        #expect(ok.cloneRefcount == 2)
    }

    /// A record as `getattrlistbulk` packs it for an unreadable entry (32-bit little-endian words): the returned set
    /// holds RETURNED_ATTRS, ERROR and NAME; EACCES, then the name reference, then the name.
    @Test func errorRecordLayoutFromTheManPage() throws {
        let words: [UInt32] = [0x28, 0xA000_0001, 0, 0, 0, 0, UInt32(EACCES), 8, 2, 0x78]
        let bytes = words.flatMap { word in withUnsafeBytes(of: word.littleEndian) { Array($0) } }
        #expect(
            try parse(bytes)
                == BulkEntry(
                    name: "x", type: fsobj_type_t(VNON.rawValue), fileID: 0, linkCount: 1, allocated: 0, cloneID: nil,
                    cloneRefcount: nil, error: UInt32(EACCES)))
    }

    @Test func truncatedOrMalformedRecordThrows() throws {
        var noName = Fields()
        noName.name = nil
        let bytes = record(noName)
        #expect(throws: POSIXError.self) { try parse(Array(bytes.dropLast(2))) }
        #expect(throws: POSIXError.self) { try parse(Array(bytes.prefix(10))) }

        var named = record(Fields())
        let referenceAt = 4 + MemoryLayout<attribute_set_t>.size
        withUnsafeBytes(of: Int32(4096).littleEndian) {
            named.replaceSubrange(referenceAt..<(referenceAt + 4), with: $0)
        }
        #expect(throws: POSIXError.self) { try parse(named) }
    }

    /// A file record exactly as getattrlistbulk returned it on APFS (32-bit little-endian words).
    @Test func recordCapturedFromAPFS() throws {
        let words: [UInt32] = [
            0x48, 0x8200_0009, 0, 0, 5, 0x1100, 0x2c, 2, 1, 0x35b1_4164, 0, 1, 0x1000, 0, 0x35b1_4164, 0, 1, 0x66,
        ]
        let bytes = words.flatMap { word in withUnsafeBytes(of: word.littleEndian) { Array($0) } }
        #expect(
            try parse(bytes)
                == BulkEntry(
                    name: "f", type: fsobj_type_t(VREG.rawValue), fileID: 0x35b1_4164, linkCount: 1, allocated: 4096,
                    cloneID: 0x35b1_4164, cloneRefcount: 1))
    }
}
