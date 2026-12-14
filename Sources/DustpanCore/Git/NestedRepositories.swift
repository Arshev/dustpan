import Foundation

/// Folders the nested-repository walk does not enter: dependencies and build output.
let nestedRepoSkippedNames: Set<String> = ["node_modules", ".build", "target", "vendor", "Pods", "DerivedData"]

/// Directories below `root` (never `root` itself) that hold a `.git` entry, directory or file: clones,
/// worktrees of other repositories, submodules. Their work is invisible to `git status` of `root`.
/// Depth `maxDepth`, symlinks never followed, `.git` folders and `skipped` names not entered, a reported
/// directory not walked further. Sorted canonical paths when `root` is canonical.
/// Nil when a directory on the way cannot be listed: unknown is not "none".
func nestedRepositories(
    in root: URL, maxDepth: Int = 4, skipping skipped: Set<String> = nestedRepoSkippedNames
) -> [String]? {
    var found: [String] = []
    func walk(_ path: String, depth: Int) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return false }
        if depth > 0 && names.contains(".git") {
            found.append(path)
            return true
        }
        guard depth < maxDepth else { return true }
        for name in names where name != ".git" && !skipped.contains(name) {
            let child = path == "/" ? "/" + name : path + "/" + name
            var info = stat()
            guard lstat(child, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            if !walk(child, depth: depth + 1) { return false }
        }
        return true
    }
    guard walk(normalizedPath(root.path(percentEncoded: false)).path(percentEncoded: false), depth: 0) else {
        return nil
    }
    return found.sorted()
}
