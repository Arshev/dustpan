import Foundation

public struct RepoScanResult: Equatable, Sendable {
    /// Canonical (`realpath`) common git dirs of the repositories found, without duplicates.
    public var commonGitDirs: [URL]
    /// Canonical worktree directories whose `.git` file points to a git dir that no longer exists.
    public var unknownToGitDirs: [URL]
}

/// Pure filesystem search for repositories under project folders. Runs no processes; never follows
/// symlinks; silently skips unreadable directories.
public struct RepoScanner: Sendable {
    public static let defaultRootNames = ["dev", "Developer", "Projects", "code", "src"]

    private static let skippedNames: Set<String> = [
        ".git", "node_modules", ".build", "target", "vendor", "Pods", "DerivedData",
    ]

    /// The default project folders inside `home` that exist as real folders.
    public static func defaultRoots(home: URL) -> [URL] {
        defaultRootNames.compactMap { name in
            let url = normalizedPath(home.path(percentEncoded: false).appendingPathComponent(name))
            return entryKind(url.path(percentEncoded: false)) == .directory ? url : nil
        }
    }

    private let maxDepth: Int

    public init(maxDepth: Int = 4) {
        self.maxDepth = maxDepth
    }

    public func scan(roots: [URL]) -> RepoScanResult {
        var state = ScanState()
        for root in roots {
            guard let canonical = canonicalURL(root) else { continue }
            visit(canonical, depth: 0, state: &state)
        }
        return RepoScanResult(commonGitDirs: state.common, unknownToGitDirs: state.unknown)
    }

    // MARK: - Walk

    private struct ScanState {
        var common: [URL] = []
        var unknown: [URL] = []
        var seenCommon: Set<String> = []
        var seenUnknown: Set<String> = []

        mutating func addCommon(_ url: URL) {
            if seenCommon.insert(url.path(percentEncoded: false)).inserted { common.append(url) }
        }

        mutating func addUnknown(_ url: URL) {
            if seenUnknown.insert(url.path(percentEncoded: false)).inserted { unknown.append(url) }
        }
    }

    private func visit(_ dir: URL, depth: Int, state: inout ScanState) {
        let path = dir.path(percentEncoded: false)
        let gitPath = path.appendingPathComponent(".git")
        switch Self.entryKind(gitPath) {
        case .directory:
            if let git = canonicalURL(URL(filePath: gitPath, directoryHint: .notDirectory)) { state.addCommon(git) }
        case .file:
            classifyGitFile(at: gitPath, in: dir, state: &state)
            return  // a worktree or submodule checkout: nothing more to find inside
        default:
            if Self.isBareRepo(path) {
                state.addCommon(dir)
                return
            }
        }
        guard depth < maxDepth, let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
        for name in names.sorted() where !Self.skippedNames.contains(name) {
            let child = path.appendingPathComponent(name)
            guard Self.entryKind(child) == .directory else { continue }
            visit(normalizedPath(child), depth: depth + 1, state: &state)
        }
    }

    /// `.git` is a file: `gitdir: <path>`, relative to the directory holding it.
    private func classifyGitFile(at gitPath: String, in dir: URL, state: inout ScanState) {
        guard let text = try? String(contentsOfFile: gitPath, encoding: .utf8),
            let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") })
        else { return }
        let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return }
        let absolute = target.hasPrefix("/") ? target : dir.path(percentEncoded: false).appendingPathComponent(target)
        let resolved = URL(filePath: absolute, directoryHint: .notDirectory).standardizedFileURL
        let components = resolved.pathComponents
        // `<common>/modules/<name>` is a submodule's git dir, not a worktree.
        let isSubmodule = components.dropLast().contains("modules")
            && resolved.deletingLastPathComponent().lastPathComponent != "worktrees"
        guard !isSubmodule else { return }
        guard let real = canonicalURL(resolved) else {
            if let dirReal = canonicalURL(dir) { state.addUnknown(dirReal) }
            return
        }
        // A worktree's admin dir is `<common>/worktrees/<name>`.
        guard real.deletingLastPathComponent().lastPathComponent == "worktrees" else { return }
        let common = real.deletingLastPathComponent().deletingLastPathComponent()
        if let canonical = canonicalURL(common) { state.addCommon(canonical) }
    }

    // MARK: - Filesystem helpers (lstat: symlinks are never followed)

    private enum EntryKind { case directory, file, other, missing }

    private static func entryKind(_ path: String) -> EntryKind {
        var info = stat()
        guard lstat(path, &info) == 0 else { return .missing }
        switch info.st_mode & S_IFMT {
        case S_IFDIR: return .directory
        case S_IFREG: return .file
        default: return .other
        }
    }

    private static func isBareRepo(_ path: String) -> Bool {
        entryKind(path.appendingPathComponent("HEAD")) == .file
            && entryKind(path.appendingPathComponent("objects")) == .directory
            && entryKind(path.appendingPathComponent("refs")) == .directory
    }
}

private extension String {
    func appendingPathComponent(_ name: String) -> String {
        hasSuffix("/") ? self + name : self + "/" + name
    }
}
