import Foundation
import Testing

@testable import DustpanCore

/// A short directory `/tmp/dp-sock-<random>` (a socket path is limited to 104 bytes) that tests fill with real unix
/// sockets and plain files. Never the real `/tmp`: discovery there would see the user's own servers.
private struct SocketDir {
    let url: URL
    /// The real path, as discovery reports it.
    let real: URL

    init() throws {
        var template = Array("/tmp/dp-sock-XXXXXX".utf8CString)
        let made = template.withUnsafeMutableBufferPointer { mkdtemp($0.baseAddress!) }
        let path = String(cString: try #require(made))
        url = URL(filePath: path, directoryHint: .isDirectory)
        let resolved = try #require(realpath(path, nil))
        defer { free(resolved) }
        real = URL(filePath: String(cString: resolved), directoryHint: .isDirectory)
    }

    func path(_ name: String) -> String {
        url.appending(path: name, directoryHint: .notDirectory).path(percentEncoded: false)
    }

    /// A unix socket bound at `name`; the file stays after the descriptor is closed.
    func socket(_ name: String) throws {
        let path = self.path(name)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(fd >= 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        try #require(bytes.count < MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0, "bind \(path): errno \(errno)")
    }

    func file(_ name: String) throws {
        try Data("5544\n".utf8).write(to: URL(filePath: path(name)))
    }

    func symlink(_ name: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: path(name), withDestinationPath: target)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

@Suite struct PostgresServerDiscoveryTests {
    @Test func findsOnlySocketsWithAValidPort() throws {
        let dir = try SocketDir()
        defer { dir.remove() }
        try dir.socket(".s.PGSQL.5544")
        try dir.file(".s.PGSQL.5545")  // a plain file, not a socket
        try dir.file(".s.PGSQL.5544.lock")
        try dir.socket(".s.PGSQL.99999")  // no such port
        try dir.socket(".s.PGSQL.0")
        try dir.socket(".s.PGSQL.05546")  // Postgres never writes a leading zero
        try dir.socket(".s.PGSQL.+5547")
        try dir.socket(".s.PGSQL.")
        try dir.socket("x.s.PGSQL.5548")
        try dir.symlink(".s.PGSQL.5549", to: dir.path(".s.PGSQL.5544"))  // lstat: a link, not a socket

        let servers = PostgresServerDiscovery(socketDirectories: [dir.url]).servers()

        #expect(servers == [PostgresServer(socketDirectory: dir.real, port: 5544)])
    }

    @Test func sortsByPortAndCountsADirectoryOnce() throws {
        let dir = try SocketDir()
        defer { dir.remove() }
        try dir.socket(".s.PGSQL.65535")
        try dir.socket(".s.PGSQL.5550")
        try dir.socket(".s.PGSQL.1")

        let servers = PostgresServerDiscovery(socketDirectories: [dir.url, dir.real]).servers()

        #expect(servers.map(\.port) == [1, 5550, 65535])
        #expect(servers.allSatisfy { $0.socketDirectory == dir.real })
    }

    @Test func symlinkedDirectoryGivesTheRealPath() throws {
        let dir = try SocketDir()
        defer { dir.remove() }
        let inner = dir.url.appending(path: "real", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
        try dir.socket("real/.s.PGSQL.5544")
        try dir.symlink("link", to: inner.path(percentEncoded: false))

        let servers = PostgresServerDiscovery(
            socketDirectories: [dir.url.appending(path: "link", directoryHint: .isDirectory)]
        ).servers()

        let real = dir.real.appending(path: "real", directoryHint: .isDirectory)
        #expect(servers == [PostgresServer(socketDirectory: real, port: 5544)])
        #expect(real.path(percentEncoded: false).hasPrefix("/private/tmp/dp-sock-"))
    }

    /// `/tmp` is world-writable: another local user could plant a socket that poses as a server.
    @Test func acceptsOnlySocketsOfThisUser() throws {
        let dir = try SocketDir()
        defer { dir.remove() }
        try dir.socket(".s.PGSQL.5544")

        #expect(PostgresServerDiscovery(socketDirectories: [dir.url]).servers().map(\.port) == [5544])
        #expect(
            PostgresServerDiscovery(socketDirectories: [dir.url], ownerAllowed: { $0 == getuid() }).servers()
                .map(\.port) == [5544])
        #expect(PostgresServerDiscovery(socketDirectories: [dir.url], ownerAllowed: { _ in false }).servers().isEmpty)
    }

    @Test func missingDirectoryGivesNothing() throws {
        let dir = try SocketDir()
        dir.remove()
        #expect(PostgresServerDiscovery(socketDirectories: [dir.url]).servers().isEmpty)
    }
}
