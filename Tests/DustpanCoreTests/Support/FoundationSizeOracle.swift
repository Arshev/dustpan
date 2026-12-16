import Foundation

/// The size walk `SizeCalculator` used before `getattrlistbulk`: FileManager's enumerator plus resource values. It
/// knows nothing about APFS clones, so tests compare against it only on trees without clones.
enum FoundationSizeOracle {
    private static let keys: Set<URLResourceKey> = [
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isSymbolicLinkKey,
        .isDirectoryKey, .fileResourceIdentifierKey, .linkCountKey,
    ]

    /// Allocated bytes under `url`. A hard-linked file is counted once per call; unreadable
    /// subdirectories are skipped. Throws only when `url` itself cannot be read.
    static func allocatedSize(of url: URL) throws -> Int64 {
        let root = try url.resourceValues(forKeys: Self.keys)
        var seen = Set<AnyHashable>()
        var total = Self.allocated(root, seen: &seen)

        guard root.isDirectory == true, root.isSymbolicLink != true,
            let walker = FileManager.default.enumerator(
                at: url, includingPropertiesForKeys: Array(Self.keys), options: [],
                errorHandler: { _, _ in true })
        else { return total }

        for case let item as URL in walker {
            guard let values = try? item.resourceValues(forKeys: Self.keys) else { continue }
            total += Self.allocated(values, seen: &seen)
        }
        return total
    }

    /// Allocated bytes of one entry; 0 for a multi-link file already counted (only those are tracked).
    private static func allocated(_ values: URLResourceValues, seen: inout Set<AnyHashable>) -> Int64 {
        if values.isDirectory != true, values.isSymbolicLink != true,
            (values.linkCount ?? 1) > 1,
            let id = values.fileResourceIdentifier as? AnyHashable, !seen.insert(id).inserted
        {
            return 0
        }
        return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
    }
}
