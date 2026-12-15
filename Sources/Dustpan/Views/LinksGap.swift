import DustpanCore
import Foundation

/// One reason the links between databases and worktrees were not checked (ruling R17), with its paths as the
/// interface shows them. The card and the cleanup result both name it.
enum LinksGap: Equatable {
    case gitMissing
    /// Repositories git could not read, by folder.
    case repositories(String)
    /// Folders the scan could not read.
    case folders(String)

    /// Without git nothing else was read: only that is said. Otherwise the repositories, then the folders.
    static func all(_ gaps: InventoryGaps, home: URL) -> [LinksGap] {
        if gaps.gitMissing { return [.gitMissing] }
        var all: [LinksGap] = []
        if !gaps.failedRepos.isEmpty {
            all.append(.repositories(pathList(gaps.failedRepos.map { displayPath(repositoryFolder($0), home: home) })))
        }
        if !gaps.unreadablePaths.isEmpty {
            all.append(.folders(pathList(gaps.unreadablePaths.map { displayPath($0, home: home) })))
        }
        return all
    }

    /// A clone's common git dir is `<folder>/.git`: the user knows the folder.
    private static func repositoryFolder(_ commonGitDir: URL) -> URL {
        commonGitDir.lastPathComponent == ".git" ? commonGitDir.deletingLastPathComponent() : commonGitDir
    }
}

/// `~/dev/shop` for a path inside `home` (whole components only), the path itself otherwise.
func displayPath(_ url: URL, home: URL) -> String {
    func trimmed(_ url: URL) -> String {
        var path = url.standardizedFileURL.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
    let path = trimmed(url)
    for base in Set([trimmed(home), trimmed(home.resolvingSymlinksInPath())]) where base != "/" {
        if path == base { return "~" }
        if path.hasPrefix(base + "/") { return "~" + path.dropFirst(base.count) }
    }
    return path
}

/// At most three paths, then "…": a long list would push everything else away.
func pathList(_ paths: [String]) -> String {
    (paths.prefix(3) + (paths.count > 3 ? ["…"] : [])).joined(separator: ", ")
}
