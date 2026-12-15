import Foundation

/// Finds local Postgres servers by their unix sockets (`.s.PGSQL.<port>`). Only sockets: a server reachable over TCP
/// alone (usually Docker) is not listed. Only sockets of this user: `/tmp` is world-writable, and another local user
/// could plant one that poses as a server.
public struct PostgresServerDiscovery: Sendable {
    private let socketDirectories: [URL]
    private let ownerAllowed: @Sendable (uid_t) -> Bool

    public init(socketDirectories: [URL] = [URL(filePath: "/tmp", directoryHint: .isDirectory)]) {
        self.init(socketDirectories: socketDirectories, ownerAllowed: { $0 == getuid() })
    }

    /// Tests only: `ownerAllowed` decides which socket owners count (by default this user alone).
    init(socketDirectories: [URL], ownerAllowed: @escaping @Sendable (uid_t) -> Bool) {
        self.socketDirectories = socketDirectories
        self.ownerAllowed = ownerAllowed
    }

    /// One server per socket, by port; a directory reached twice (directly and through a symlink) counts once.
    public func servers() -> [PostgresServer] {
        var found = Set<PostgresServer>()
        for directory in socketDirectories {
            guard let resolved = realpath(directory.path(percentEncoded: false), nil) else { continue }
            let real = String(cString: resolved)
            free(resolved)
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: real) else { continue }
            let url = URL(filePath: real, directoryHint: .isDirectory)
            for name in names {
                guard let port = Self.port(socketName: name), isOwnSocket(real + "/" + name) else { continue }
                found.insert(PostgresServer(socketDirectory: url, port: port))
            }
        }
        return found.sorted()
    }

    /// `.s.PGSQL.5432` → 5432. Only the form Postgres writes: digits without a leading zero, 1…65535.
    static func port(socketName name: String) -> Int? {
        let prefix = ".s.PGSQL."
        guard name.hasPrefix(prefix) else { return nil }
        let digits = name.dropFirst(prefix.count)
        guard !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ ("0"..."9").contains($0) }),
            let port = Int(digits), (1...65535).contains(port), String(port) == digits
        else { return nil }
        return port
    }

    /// The entry itself is a socket (`lstat`: a symlink to one does not count), owned by an allowed user.
    private func isOwnSocket(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFSOCK && ownerAllowed(info.st_uid)
    }
}
