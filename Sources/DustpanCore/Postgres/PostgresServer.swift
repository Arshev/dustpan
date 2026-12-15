import Foundation

/// A local Postgres server reachable over a unix socket.
public struct PostgresServer: Hashable, Sendable, Comparable {
    /// Real path of the socket directory, without a trailing slash.
    public var socketDirectory: URL
    public var port: Int

    public init(socketDirectory: URL, port: Int) {
        self.socketDirectory = socketDirectory
        self.port = port
    }

    /// By port, then by path.
    public static func < (lhs: PostgresServer, rhs: PostgresServer) -> Bool {
        if lhs.port != rhs.port { return lhs.port < rhs.port }
        return lhs.socketDirectory.path(percentEncoded: false) < rhs.socketDirectory.path(percentEncoded: false)
    }
}
