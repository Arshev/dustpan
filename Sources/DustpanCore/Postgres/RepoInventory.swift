import Foundation

/// What a database can belong to: a live worktree (on a branch or detached) or a local branch with no worktree.
///
/// Ordering is total and deterministic: by `repoName`, then `branch` (none first), then the worktree URL string
/// (none first).
public struct DatabaseOwner: Hashable, Sendable, Comparable {
    public var repoName: String
    public var branch: String?
    public var worktreePath: URL?

    public init(repoName: String, branch: String?, worktreePath: URL?) {
        self.repoName = repoName
        self.branch = branch
        self.worktreePath = worktreePath
    }

    public static func < (lhs: DatabaseOwner, rhs: DatabaseOwner) -> Bool {
        if lhs.repoName != rhs.repoName { return lhs.repoName < rhs.repoName }
        if lhs.branch != rhs.branch { return lessOptional(lhs.branch, rhs.branch) }
        return lessOptional(lhs.worktreePath?.absoluteString, rhs.worktreePath?.absoluteString)
    }

    /// `nil` sorts before any value.
    private static func lessOptional(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): false
        case (nil, _): true
        case (_, nil): false
        case let (l?, r?): l < r
        }
    }
}

/// The live worktrees and local branches of one repository.
public struct RepoInventory: Equatable, Sendable {
    public var repoName: String
    public var commonGitDir: URL
    public var owners: [DatabaseOwner]

    public init(repoName: String, commonGitDir: URL, owners: [DatabaseOwner]) {
        self.repoName = repoName
        self.commonGitDir = commonGitDir
        self.owners = owners
    }
}

/// What kept the owners from being read in full. The interface names it (ruling R17): "git not found" tells the user
/// something else than "can't read ~/dev/infra/data".
public struct InventoryGaps: Equatable, Sendable {
    public var gitMissing: Bool
    /// Canonical common git dirs whose worktrees or branches could not be read.
    public var failedRepos: [URL]
    /// Folders the scan could not read that lie outside every known checkout.
    public var unreadablePaths: [URL]

    public var isEmpty: Bool { !gitMissing && failedRepos.isEmpty && unreadablePaths.isEmpty }

    public init(gitMissing: Bool = false, failedRepos: [URL] = [], unreadablePaths: [URL] = []) {
        self.gitMissing = gitMissing
        self.failedRepos = failedRepos
        self.unreadablePaths = unreadablePaths
    }
}

/// Every repository's owners, plus what could not be read. An incomplete result must never be read as "no
/// owner": a database of live work would look like an orphan.
public struct RepoInventoryResult: Equatable, Sendable {
    public var inventories: [RepoInventory]
    /// Canonical common git dirs whose worktrees or branches could not be read; their inventory is omitted.
    public var failedRepos: [URL]
    public var gitMissing: Bool
    /// Folders the scan could not read that lie outside every known checkout: a repository could hide there.
    public var unreadablePaths: [URL]
    public var gaps: InventoryGaps {
        InventoryGaps(gitMissing: gitMissing, failedRepos: failedRepos, unreadablePaths: unreadablePaths)
    }
    public var isComplete: Bool { gaps.isEmpty }

    public init(
        inventories: [RepoInventory] = [], failedRepos: [URL] = [], gitMissing: Bool = false,
        unreadablePaths: [URL] = []
    ) {
        self.inventories = inventories
        self.failedRepos = failedRepos
        self.gitMissing = gitMissing
        self.unreadablePaths = unreadablePaths
    }
}

/// Reads the live worktrees and local branches of every repository under the project roots.
public struct RepoInventoryReader: Sendable {
    private static let maxConcurrentRepositories = 4

    private let tools: ToolLocator
    private let runner: CommandRunning
    private let scanner: RepoScanner

    public init(tools: ToolLocator, runner: CommandRunning, scanner: RepoScanner = RepoScanner()) {
        self.tools = tools
        self.runner = runner
        self.scanner = scanner
    }

    public func read(roots: [URL]) async -> RepoInventoryResult {
        guard let gitURL = tools.find("git") else { return RepoInventoryResult(gitMissing: true) }
        let scanner = scanner
        let found = await Task.detached { scanner.scan(roots: roots) }.value
        let commonDirs = found.commonGitDirs
        let git = GitClient(runner: runner, git: gitURL)

        var outcomes = [Int: RepoInventory]()
        await withTaskGroup(of: (Int, RepoInventory?).self) { group in
            var next = 0
            func startNext() {
                guard next < commonDirs.count else { return }
                let index = next
                next += 1
                group.addTask { (index, await inventory(of: commonDirs[index], git: git)) }
            }
            for _ in 0..<Self.maxConcurrentRepositories { startNext() }
            while let (index, inventory) = await group.next() {
                if let inventory { outcomes[index] = inventory }
                startNext()
            }
        }

        var result = RepoInventoryResult()
        for index in commonDirs.indices {
            if let inventory = outcomes[index] {
                result.inventories.append(inventory)
            } else {
                result.failedRepos.append(commonDirs[index])
            }
        }
        // A folder inside a known checkout cannot hide another repository's branches from git.
        let treeRoots = result.inventories.flatMap(\.owners).compactMap { $0.worktreePath }
            .map { (canonicalURL($0) ?? $0).standardizedFileURL.pathComponents }
        result.unreadablePaths = found.unreadable.filter { path in
            let parts = path.standardizedFileURL.pathComponents
            return !treeRoots.contains { parts.starts(with: $0) }
        }
        return result
    }

    /// nil when either read failed: half a list could make live work look orphaned.
    private func inventory(of commonDir: URL, git: GitClient) async -> RepoInventory? {
        do {
            let entries = try await git.worktrees(commonGitDir: commonDir)
            guard let main = entries.first else { return nil }
            let branches = try await git.localBranches(commonGitDir: commonDir)
            let name = repositoryName(mainWorktree: main)
            let live = entries.filter { !$0.isBare && !$0.isPrunable }
            var owners = live.map { DatabaseOwner(repoName: name, branch: $0.branch, worktreePath: $0.path) }
            let checkedOut = Set(live.compactMap(\.branch))
            owners += branches.filter { !checkedOut.contains($0) }
                .map { DatabaseOwner(repoName: name, branch: $0, worktreePath: nil) }
            return RepoInventory(repoName: name, commonGitDir: commonDir, owners: owners.sorted())
        } catch {
            return nil
        }
    }
}
