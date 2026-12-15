import Foundation

/// Offers rebuildable artifacts (`node_modules`, `target`, caches, big logs) of IDLE git checkouts under the project
/// roots. Only paths git ignores are offered, so a tracked folder with such a name is never touched. Nothing is
/// offered in an active checkout or in one a program uses. The walk never follows symlinks.
public struct ProjectArtifactScanner: Sendable {
    public static let bigLogBytes: Int64 = 50 * 1024 * 1024
    public static let maxDepth = 4

    private let tools: ToolLocator
    private let runner: CommandRunning
    private let scanner: RepoScanner
    private let sizer: SizeCalculator
    private let staleAfterDays: Int
    private let bigLogBytes: Int64
    private let now: @Sendable () -> Date

    public init(
        tools: ToolLocator, runner: CommandRunning, scanner: RepoScanner = RepoScanner(),
        sizer: SizeCalculator = SizeCalculator(), staleAfterDays: Int, bigLogBytes: Int64 = bigLogBytes,
        now: @escaping @Sendable () -> Date
    ) {
        self.tools = tools
        self.runner = runner
        self.scanner = scanner
        self.sizer = sizer
        self.staleAfterDays = staleAfterDays
        self.bigLogBytes = bigLogBytes
        self.now = now
    }

    public func scan(roots: [URL], usage: UsageSnapshot) async -> (items: [FileItem], skipped: [URL], gitMissing: Bool) {
        guard let gitTool = tools.find("git") else { return ([], [], true) }
        let git = GitClient(runner: runner, git: gitTool)
        var items: [FileItem] = []
        var skipped: [URL] = []
        var seen = Set<URL>()
        let current = now()
        for commonDir in scanner.scan(roots: roots).commonGitDirs {
            let entries: [GitWorktreeEntry]
            do { entries = try await git.worktrees(commonGitDir: commonDir) } catch {
                skipped.append(commonDir)
                continue
            }
            let main = entries.first(where: \.isMain) ?? entries.first
            let repo = main.map { repositoryName(mainWorktree: $0) } ?? commonDir.deletingLastPathComponent().lastPathComponent
            for entry in entries where !entry.isBare && !entry.isPrunable {
                guard let root = canonicalURL(entry.path), seen.insert(root).inserted else { continue }
                do {
                    items += try await scanCheckout(root, repo: repo, git: git, usage: usage, now: current)
                } catch {
                    skipped.append(root)
                }
            }
        }
        return (items, skipped, false)
    }

    // MARK: - One checkout

    private enum Kind { case dependencies, junk, log }

    private struct Candidate {
        var relative: String
        var kind: Kind
        /// A `node_modules/.cache` is not offered when its `node_modules` is.
        var parent: String? = nil
    }

    private func scanCheckout(
        _ root: URL, repo: String, git: GitClient, usage: UsageSnapshot, now: Date
    ) async throws -> [FileItem] {
        if usage.isInUse(root) { return [] }
        let last = try await git.lastActivity(worktree: root)
        guard now.timeIntervalSince(last) >= Double(staleAfterDays) * 86_400 else { return [] }

        let candidates = findCandidates(in: root)
        guard !candidates.isEmpty else { return [] }
        // A folder is asked as "<path>/" so that directory-only patterns (`node_modules/`) match.
        func asked(_ candidate: Candidate) -> String { candidate.kind == .log ? candidate.relative : candidate.relative + "/" }
        let ignored = try await git.checkIgnored(candidates.map(asked), in: root)
        var offered = candidates.filter { ignored.contains(asked($0)) }
        // Tracked paths (R4): compared here with Unicode case folding, because git's `icase` folds ASCII only and a
        // case-insensitive volume treats `über/` and `Über/` as one folder. Any match drops the candidate.
        if !offered.isEmpty {
            let tracked = try await git.trackedPaths(in: root).map(Self.folded)
            let trackedSet = Set(tracked)
            offered.removeAll { candidate in
                let name = Self.folded(candidate.relative)
                if candidate.kind == .log { return trackedSet.contains(name) }
                let prefix = name + "/"
                return tracked.contains { $0.hasPrefix(prefix) }
                    || containsGit(root.appending(path: candidate.relative).path(percentEncoded: false))
            }
        }
        let offeredPaths = Set(offered.map(\.relative))

        var items: [FileItem] = []
        for candidate in offered {
            if let parent = candidate.parent, offeredPaths.contains(parent) { continue }
            let lexical = root.appending(path: candidate.relative, directoryHint: .notDirectory)
            // R3: no symlink between the checkout and the item, so the realpath is the lexical path.
            guard let id = canonicalURL(lexical), id == normalizedPath(lexical.path(percentEncoded: false)) else { continue }
            guard let size = try? sizer.allocatedSize(of: id), size > 0 else { continue }
            // Defence in depth: a used path inside the checkout already skipped the whole checkout above.
            let busy = usage.isInUse(id)
            var badges = Set<FileBadge>()
            if busy { badges.insert(.inUse) }
            if candidate.kind == .log { badges.insert(.truncates) }
            let group: FileGroup =
                switch candidate.kind {
                case .dependencies: .projectDependencies
                case .junk: .projectJunk
                case .log: .projectLogs
                }
            items.append(
                FileItem(
                    id: id, group: group, title: "\(repo) / \(candidate.relative)", size: size,
                    action: candidate.kind == .log ? .truncate : .trash, allowedRoot: root, badges: badges,
                    selectable: !busy, preselected: !busy))
        }
        return items
    }

    /// NFC, then Unicode case folding.
    static func folded(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping
    }

    /// True when a `.git` (file or folder) lies anywhere inside `folder`. lstat only, symlinks are not followed,
    /// the first hit ends the walk; an unreadable folder counts as a hit (not provably free of repositories).
    private func containsGit(_ folder: String) -> Bool {
        guard let names = listNames(folder) else { return true }
        for name in names {
            if name == ".git" { return true }
            let child = folder + "/" + name
            if lmode(child) == S_IFDIR, containsGit(child) { return true }
        }
        return false
    }

    // MARK: - Walk

    /// Candidates inside `root`, by lstat: symlinks are neither offered nor entered; `.git`, `node_modules` and
    /// `target` are never entered; a folder with its own `.git` (a submodule, a nested repository or a linked
    /// worktree) is another checkout and is left to its own scan.
    private func findCandidates(in root: URL) -> [Candidate] {
        var found: [Candidate] = []
        walk(root.path(percentEncoded: false), relative: "", depth: 0, found: &found)
        return found
    }

    private func walk(_ path: String, relative: String, depth: Int, found: inout [Candidate]) {
        guard let names = listNames(path) else { return }
        let set = Set(names)
        let inLog = (relative as NSString).lastPathComponent == "log"
        let inTmp = (relative as NSString).lastPathComponent == "tmp"
        for name in names.sorted() {
            if name == ".git" { continue }
            let child = path + "/" + name
            let childRelative = relative.isEmpty ? name : relative + "/" + name
            guard let mode = lmode(child) else { continue }
            if mode == S_IFLNK { continue }
            if mode == S_IFREG {
                // st_nlink == 1: truncating a hard-linked file would empty its other names too.
                if inLog, name.hasSuffix(".log"), let size = regularSingleLinkSize(child), size > bigLogBytes {
                    found.append(Candidate(relative: childRelative, kind: .log))
                }
                continue
            }
            guard mode == S_IFDIR else { continue }
            // A folder that is itself a repository (own `.git`) is never an artifact, whatever its name.
            if lmode(child + "/.git") != nil { continue }
            switch name {
            case "node_modules":
                if set.contains("package.json") { found.append(Candidate(relative: childRelative, kind: .dependencies)) }
                let cache = child + "/.cache"
                if lmode(cache) == S_IFDIR {
                    found.append(
                        Candidate(relative: childRelative + "/.cache", kind: .junk, parent: childRelative))
                }
                continue
            case "target":
                if set.contains("Cargo.toml") || set.contains("pom.xml") {
                    found.append(Candidate(relative: childRelative, kind: .dependencies))
                }
                continue
            case "coverage", "test-results":
                found.append(Candidate(relative: childRelative, kind: .junk))
                continue
            case "cache" where inTmp:
                found.append(Candidate(relative: childRelative, kind: .junk))
                continue
            default: break
            }
            // Depth counts folders walked into: a candidate itself can be the fifth path component.
            guard depth < Self.maxDepth else { continue }
            walk(child, relative: childRelative, depth: depth + 1, found: &found)
        }
    }

    private func lmode(_ path: String) -> mode_t? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return info.st_mode & S_IFMT
    }

    /// Allocated size of a regular file with exactly one name; nil otherwise.
    private func regularSingleLinkSize(_ path: String) -> Int64? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return nil }
        return Int64(info.st_blocks) * 512
    }

    private func listNames(_ path: String) -> [String]? {
        guard let dir = opendir(path) else { return nil }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
}
