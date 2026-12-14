import Foundation

/// Finds executables in a fixed list of directories (a GUI app has no useful `PATH`).
public struct ToolLocator: Sendable {
    public static let defaultSearchPaths: [URL] = [
        "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin",
    ].map { URL(filePath: $0, directoryHint: .isDirectory) }

    private let searchPaths: [URL]

    public init(searchPaths: [URL] = ToolLocator.defaultSearchPaths) {
        self.searchPaths = searchPaths
    }

    public func find(_ name: String) -> URL? {
        searchPaths
            .map { $0.appending(path: name, directoryHint: .notDirectory) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }
}
