import DustpanCore

extension WorktreeItem {
    /// `repo / branch` (or the folder name for a detached tree); a directory unknown to git: its folder name.
    var title: String {
        let folder = id.lastPathComponent
        guard case .registered(let facts, _, _) = kind else { return folder }
        return "\(repoName) / \(facts.entry.branch ?? folder)"
    }
}
