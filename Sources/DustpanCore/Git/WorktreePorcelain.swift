import Foundation

public struct GitWorktreeEntry: Equatable, Sendable {
    public var path: URL
    public var head: String?
    /// Short branch name, e.g. `feature/x`.
    public var branch: String?
    public var isBare: Bool
    public var isDetached: Bool
    public var isLocked: Bool
    public var isPrunable: Bool
    /// The first entry of the list.
    public var isMain: Bool

    public init(
        path: URL, head: String? = nil, branch: String? = nil, isBare: Bool = false,
        isDetached: Bool = false, isLocked: Bool = false, isPrunable: Bool = false,
        isMain: Bool = false
    ) {
        self.path = path
        self.head = head
        self.branch = branch
        self.isBare = isBare
        self.isDetached = isDetached
        self.isLocked = isLocked
        self.isPrunable = isPrunable
        self.isMain = isMain
    }
}

/// Parses `git worktree list --porcelain -z`: fields end with NUL, records with an extra NUL.
public func parseWorktreePorcelain(_ data: Data) -> [GitWorktreeEntry] {
    var entries: [GitWorktreeEntry] = []
    var current: GitWorktreeEntry?

    func flush() {
        if var entry = current {
            entry.isMain = entries.isEmpty
            entries.append(entry)
        }
        current = nil
    }

    for field in data.split(separator: 0, omittingEmptySubsequences: false) {
        let line = String(decoding: field, as: UTF8.self)
        if line.isEmpty {
            flush()
        } else if line.hasPrefix("worktree ") {
            flush()
            let path = String(line.dropFirst("worktree ".count))
            current = GitWorktreeEntry(path: normalizedPath(path))
        } else if current != nil {
            if line.hasPrefix("HEAD ") {
                current?.head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch ") {
                let ref = String(line.dropFirst("branch ".count))
                let prefix = "refs/heads/"
                current?.branch = ref.hasPrefix(prefix) ? String(ref.dropFirst(prefix.count)) : ref
            } else if line == "bare" {
                current?.isBare = true
            } else if line == "detached" {
                current?.isDetached = true
            } else if line == "locked" || line.hasPrefix("locked ") {
                current?.isLocked = true
            } else if line == "prunable" || line.hasPrefix("prunable ") {
                current?.isPrunable = true
            }
        }
    }
    flush()
    return entries
}

/// Same URL whether or not the directory exists: no filesystem lookup, no trailing slash (except "/").
func normalizedPath(_ path: String) -> URL {
    var trimmed = path
    while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }
    return URL(filePath: trimmed, directoryHint: .notDirectory)
}

/// The `realpath(3)` form of a path in the shared canonical shape; nil when the path does not exist.
func canonicalURL(_ url: URL) -> URL? {
    guard let real = realpath(url.path(percentEncoded: false), nil) else { return nil }
    defer { free(real) }
    return normalizedPath(String(cString: real))
}
