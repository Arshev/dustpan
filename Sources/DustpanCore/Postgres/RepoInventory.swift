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
