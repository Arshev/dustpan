import Foundation

public struct RepoScanResult: Equatable, Sendable {
    /// Canonical (`realpath`) common git dirs of the repositories found, without duplicates.
    public var commonGitDirs: [URL]
    /// Canonical worktree directories whose `.git` file points to a git dir that no longer exists.
    public var unknownToGitDirs: [URL]
    /// Canonical worktree records (`<common>/worktrees/<id>`) that a live `.git` file found here points to: a
    /// tree git lists at an old, missing path may have been moved to where this file is.
    public var liveWorktreeRecords: Set<String> = []
    /// Folders the walk could not read (a failed listing other than "does not exist", a root or a `.git` that
    /// exists but cannot be resolved), canonical where possible. Repositories below them are unknown.
    public var unreadable: [URL] = []
}

/// Pure filesystem search for repositories under project folders. Runs no processes; never follows
/// symlinks; a directory it cannot read is recorded in `unreadable` (ruling R10) and the walk goes on.
public struct RepoScanner: Sendable {
    public static let defaultRootNames = ["dev", "Developer", "Projects", "code", "src"]

    private static let skippedNames: Set<String> = [
        ".git", "node_modules", ".build", "target", "vendor", "Pods", "DerivedData",
    ]

    /// The default project folders inside `home` that are folders, a symlinked one (`~/dev` -> elsewhere)
    /// included, in their canonical form. Only the root itself is followed; the walk never follows symlinks.
    public static func defaultRoots(home: URL) -> [URL] {
        defaultRootNames.compactMap { name in
            let path = home.path(percentEncoded: false).appendingPathComponent(name)
            var info = stat()
            guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            return canonicalURL(URL(filePath: path))
        }
    }

    private let maxDepth: Int

    public init(maxDepth: Int = 4) {
        self.maxDepth = maxDepth
    }

    public func scan(roots: [URL]) -> RepoScanResult {
        var state = ScanState()
        for root in roots {
            guard let canonical = canonicalURL(root) else {
                if Self.existsOrUnknown(root.path(percentEncoded: false)) { state.addUnreadable(root) }
                continue
            }
            visit(canonical, depth: 0, state: &state)
        }
        return RepoScanResult(
            commonGitDirs: state.common, unknownToGitDirs: state.unknown, liveWorktreeRecords: state.liveRecords,
            unreadable: state.unreadable)
    }

    // MARK: - Walk

    private struct ScanState {
        var common: [URL] = []
        var unknown: [URL] = []
        var seenCommon: Set<String> = []
        var seenUnknown: Set<String> = []
        var liveRecords: Set<String> = []
        var unreadable: [URL] = []
        var seenUnreadable: Set<String> = []

        mutating func addUnreadable(_ url: URL) {
            if seenUnreadable.insert(url.path(percentEncoded: false)).inserted { unreadable.append(url) }
        }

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
            if let git = canonicalURL(URL(filePath: gitPath, directoryHint: .notDirectory)) {
                state.addCommon(git)
            } else {
                state.addUnreadable(dir)
            }
        case .file:
            if classifyGitFile(at: gitPath, in: dir, state: &state) == .submodule { return }
        default:
            if Self.isBareRepo(path) {
                state.addCommon(dir)
                return
            }
        }
        guard depth < maxDepth else { return }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            if Self.existsOrUnknown(path, listing: true) { state.addUnreadable(canonicalURL(dir) ?? dir) }
            return
        }
        for name in names.sorted() where !Self.skippedNames.contains(name) {
            let child = path.appendingPathComponent(name)
            guard Self.entryKind(child) == .directory else { continue }
            visit(normalizedPath(child), depth: depth + 1, state: &state)
        }
    }

    private enum GitFileKind { case worktree, submodule, other }

    /// `.git` is a file: `gitdir: <path>`, relative to the directory holding it. A directory is reported
    /// unknown-to-git only when its worktree admin dir is provably gone (see `isProvablyGone`).
    @discardableResult
    private func classifyGitFile(at gitPath: String, in dir: URL, state: inout ScanState) -> GitFileKind {
        guard let text = try? String(contentsOfFile: gitPath, encoding: .utf8),
            let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("gitdir:") })
        else { return .other }
        let target = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { return .other }
        // Relative paths resolve physically: realpath of the holding directory first, then append.
        let absolute = target.hasPrefix("/") ? target : dir.path(percentEncoded: false).appendingPathComponent(target)
        let resolved = URL(filePath: absolute, directoryHint: .notDirectory).standardizedFileURL
        let parent = resolved.deletingLastPathComponent()
        // `<common>/modules/<name>` is a submodule's git dir, not a worktree.
        if parent.lastPathComponent != "worktrees" {
            return parent.pathComponents.contains("modules") ? .submodule : .other
        }
        let path = resolved.path(percentEncoded: false)
        guard let real = canonicalURL(resolved) else {
            if Self.isProvablyGone(path, errno: errno), let dirReal = canonicalURL(dir) { state.addUnknown(dirReal) }
            return .worktree
        }
        state.liveRecords.insert(real.path(percentEncoded: false))
        let common = real.deletingLastPathComponent().deletingLastPathComponent()
        if let canonical = canonicalURL(common) { state.addCommon(canonical) }
        return .worktree
    }

    /// ENOENT/ENOTDIR only (not EACCES/EPERM), and a `/Volumes/<v>` target needs its volume mounted.
    private static func isProvablyGone(_ path: String, errno code: Int32) -> Bool {
        guard code == ENOENT || code == ENOTDIR else { return false }
        return !isOnUnmountedVolume(path)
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

    /// False only when the path provably is not there (ENOENT/ENOTDIR): a gap needs something to be missed.
    /// `listing` re-tries the directory open, so a permission error is told from a vanished folder.
    private static func existsOrUnknown(_ path: String, listing: Bool = false) -> Bool {
        errno = 0
        var info = stat()
        if lstat(path, &info) != 0 { return errno != ENOENT && errno != ENOTDIR }
        guard listing else { return true }
        guard let handle = opendir(path) else { return errno != ENOENT && errno != ENOTDIR }
        closedir(handle)
        return true
    }

    private static func isBareRepo(_ path: String) -> Bool {
        entryKind(path.appendingPathComponent("HEAD")) == .file
            && entryKind(path.appendingPathComponent("objects")) == .directory
            && entryKind(path.appendingPathComponent("refs")) == .directory
    }
}

/// Folder name of the main worktree (a bare repository: its name without ".git"). The one rule for the name a
/// repository goes by, shared by the worktree scan and the database owners.
func repositoryName(mainWorktree main: GitWorktreeEntry) -> String {
    let name = main.path.lastPathComponent
    return main.isBare && name.hasSuffix(".git") && name.count > 4 ? String(name.dropLast(4)) : name
}

/// True when `path` lies under `/Volumes/<v>` and `/Volumes/<v>` does not exist: the disk is not connected,
/// so nothing about the path is known.
func isOnUnmountedVolume(_ path: String) -> Bool {
    let parts = path.split(separator: "/")
    guard parts.count >= 2, parts[0] == "Volumes" else { return false }
    var info = stat()
    return lstat("/Volumes/" + parts[1], &info) != 0
}

private extension String {
    func appendingPathComponent(_ name: String) -> String {
        hasSuffix("/") ? self + name : self + "/" + name
    }
}
