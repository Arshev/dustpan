import Foundation
import Testing

@testable import DustpanCore

@Suite struct FreeSpaceTests {
    @Test func missingPathThrowsItsPOSIXError() {
        let missing = FileManager.default.temporaryDirectory.appending(path: "dustpan-no-such-\(UUID().uuidString)")
        #expect(throws: POSIXError(.ENOENT)) { _ = try FreeSpace.available(at: missing) }
    }

    @Test func existingVolumeHasSpace() throws {
        #expect(try FreeSpace.available(at: FileManager.default.temporaryDirectory) > 0)
    }
}
