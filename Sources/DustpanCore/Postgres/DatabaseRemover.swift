import Foundation

/// Why one database was not dropped. Stable and small: the app turns it into a short localized message.
public enum DatabaseFailure: Equatable, Sendable {
    case inUse, gone, changedSinceConfirmation, notAllowed, noPermission, needsPassword
    /// The fresh list of worktrees and branches is incomplete, so a new owner could not be ruled out (ruling R12);
    /// what could not be read, from the executor's own fresh inventory (ruling R17).
    case ownersNotVerified(InventoryGaps)
    /// No `psql` to talk to the server with when the cleanup started (the app's cleaner says so; nothing ran).
    case psqlMissing
    case dumpToolMissing(serverMajor: Int), notEnoughSpaceForDump
    /// The size of a database that needs a dump is unknown (no CONNECT privilege): the space cannot be checked.
    case sizeUnknown
    case dumpFailed(String?), dumpNotTrashed(path: String), failed(String?)
}

public struct DatabaseRemovalOutcome: Equatable, Sendable {
    /// Where the Trash put the dump, when it said so. Nil without a dump, and also when the Trash took the dump
    /// without saying where: `wasDumped` tells the two apart.
    public var dumpTrashedTo: URL?
    /// Size of the dump that went to the Trash; 0 without a dump (an empty dump is refused).
    public var dumpBytes: Int64

    /// A dump of the database went to the Trash.
    public var wasDumped: Bool { dumpBytes > 0 }

    public init(dumpTrashedTo: URL? = nil, dumpBytes: Int64 = 0) {
        self.dumpTrashedTo = dumpTrashedTo
        self.dumpBytes = dumpBytes
    }
}

/// A database that was not dropped. `dumped` is set when its dump already went to the Trash and the `DROP` itself
/// then failed: the report must still say where the dump is.
public struct DatabaseRemovalError: Error, Equatable, Sendable {
    public var failure: DatabaseFailure
    public var dumped: DatabaseRemovalOutcome?

    public init(_ failure: DatabaseFailure, dumped: DatabaseRemovalOutcome? = nil) {
        self.failure = failure
        self.dumped = dumped
    }
}

public struct DatabaseRemover: Sendable {
    private let client: PostgresClient
    private let tools: PostgresTools
    private let dumper: PostgresDumper
    private let trash: Trashing
    private let dumpDirectory: URL
    private let freeSpace: @Sendable () -> Int64?
    private let now: @Sendable () -> Date

    public init(
        client: PostgresClient, tools: PostgresTools, dumper: PostgresDumper, trash: Trashing, dumpDirectory: URL,
        freeSpace: @escaping @Sendable () -> Int64?, now: @escaping @Sendable () -> Date
    ) {
        self.client = client
        self.tools = tools
        self.dumper = dumper
        self.trash = trash
        self.dumpDirectory = dumpDirectory
        self.freeSpace = freeSpace
        self.now = now
    }

    /// Drops one database the user confirmed, after checking it again. Every step that fails throws
    /// `DatabaseRemovalError`, and then no `DROP` runs:
    /// 1. the database is read again and found by its exact bytes: gone, recreated (another `oid`), in use or no
    ///    longer droppable → refused;
    /// 2. `fresh` (built right before the cleanup from a fresh inventory and fresh names) must not make it a system or
    ///    project database, nor link it to an owner the confirmation did not show; a lost owner does not matter;
    /// 3. a name without a test token (`needsDump`, ruling R15) is dumped with `pg_dump -Fc` (the oldest one not
    ///    older than the server) into `dumpDirectory`, which needs as much free space as the database's size (an
    ///    unknown size is refused), and the dump goes to the Trash;
    /// 4. after a dump, the database is read once more (step 1 again: the dump took time), then `DROP DATABASE`
    ///    without `FORCE`. When either fails after the dump went to the Trash, the error carries the dump.
    ///
    /// Before all of that, a `fresh` matcher built from an incomplete inventory refuses everything (ruling R12): a
    /// new owner could hide in what was not read.
    ///
    /// What is left between the last check and the `DROP` (one `psql` run): a new session makes the `DROP` fail with
    /// `55006`, so only a database dropped and created again under the same name within that moment could be hit.
    /// While `pg_dump` runs, its own session keeps anyone else from dropping the database.
    public func remove(_ item: DatabaseItem, fresh: DatabaseNameMatcher) async throws -> DatabaseRemovalOutcome {
        guard fresh.inventoryComplete else { throw DatabaseRemovalError(.ownersNotVerified(fresh.gaps)) }
        let server = item.id.server

        let row = try await currentRow(of: item)
        guard row.canDrop else { throw DatabaseRemovalError(.noPermission) }

        let freshStatus = fresh.status(
            of: row.name, isTemplate: row.isTemplate, allowsConnections: row.allowsConnections)
        try Self.checkStatus(freshStatus, shown: item.status)

        var outcome = DatabaseRemovalOutcome()
        if needsDump(row.name) {
            outcome = try await dumpToTrash(row, serverMajor: item.serverMajor, on: server)
            do {
                _ = try await currentRow(of: item)
            } catch var error as DatabaseRemovalError {
                error.dumped = outcome
                throw error
            }
        }

        do {
            try await client.drop(row.name, on: server)
        } catch {
            throw DatabaseRemovalError(Self.dropFailure(error), dumped: outcome.wasDumped ? outcome : nil)
        }
        return outcome
    }

    /// The database as the server lists it now, found by its exact bytes (Swift's `==` takes canonically equivalent
    /// names for the same one): gone, recreated (another `oid`) or in use → refused.
    private func currentRow(of item: DatabaseItem) async throws -> DatabaseRow {
        let rows: [DatabaseRow]
        do {
            rows = try await client.databases(item.id.server).rows
        } catch {
            throw DatabaseRemovalError(Self.listFailure(error))
        }
        let bytes = Array(item.name.utf8)
        guard let row = rows.first(where: { Array($0.name.utf8) == bytes }) else {
            throw DatabaseRemovalError(.gone)
        }
        guard row.oid == item.id.oid else { throw DatabaseRemovalError(.changedSinceConfirmation) }
        guard row.connections == 0 else { throw DatabaseRemovalError(.inUse) }
        return row
    }

    /// Ruling 7: the confirmation covers the owners it showed. A system or project database is never dropped, shown
    /// or found so now.
    static func checkStatus(_ now: DatabaseLinkStatus, shown: DatabaseLinkStatus) throws {
        for status in [shown, now] where status == .system || status == .projectBase {
            throw DatabaseRemovalError(.notAllowed)
        }
        guard case .linked(let owners) = now else { return }
        let shownOwners: Set<DatabaseOwner> = if case .linked(let owners) = shown { Set(owners) } else { [] }
        guard Set(owners).isSubset(of: shownOwners) else { throw DatabaseRemovalError(.changedSinceConfirmation) }
    }

    /// Step 3: the size, the tool, the space, the dump, the Trash. A dump that failed is deleted; one the Trash refused stays
    /// where it is, and the error says where.
    private func dumpToTrash(
        _ row: DatabaseRow, serverMajor: Int, on server: PostgresServer
    ) async throws -> DatabaseRemovalOutcome {
        // No CONNECT privilege: the size is unknown, so the space for the dump cannot be checked.
        guard let size = row.size else { throw DatabaseRemovalError(.sizeUnknown) }
        guard let pgDump = await tools.pgDump(forServerMajor: serverMajor) else {
            throw DatabaseRemovalError(.dumpToolMissing(serverMajor: serverMajor))
        }
        guard let free = freeSpace(), free >= size else { throw DatabaseRemovalError(.notEnoughSpaceForDump) }

        let file: URL
        do {
            try FileManager.default.createDirectory(
                at: dumpDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            file = try Self.reserveFile(named: Self.dumpFileName(for: row.name, at: now()), in: dumpDirectory)
        } catch {
            throw DatabaseRemovalError(.dumpFailed(error.localizedDescription))
        }

        let bytes: Int64
        do {
            try await dumper.dump(row.name, on: server, using: pgDump.url, to: file)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))
            bytes = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            // `pg_dump -Fc` always writes a header: an empty file is no dump.
            guard bytes > 0 else { throw PostgresDumpError.failed(nil) }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw DatabaseRemovalError(.dumpFailed(Self.message(of: error)))
        }

        let trashed: URL?
        do {
            trashed = try trash.trash(file)
        } catch {
            throw DatabaseRemovalError(.dumpNotTrashed(path: file.path(percentEncoded: false)))
        }
        // The Trash may not say where it put the file: the place then stays unknown, `dumpBytes` still counts it.
        return DatabaseRemovalOutcome(dumpTrashedTo: trashed, dumpBytes: bytes)
    }

    /// `<name>-<yyyyMMdd-HHmmss>.dump`, the time in UTC. Only `[A-Za-z0-9._-]` of the name stays, every other
    /// character (Unicode scalar) becomes `_`; a name that would be empty or start with `-` or `.` gets `db` before it.
    static func dumpFileName(for name: String, at date: Date) -> String {
        var safe = String(String.UnicodeScalarView(name.unicodeScalars.map { allowedInFileName($0) ? $0 : "_" }))
        if safe.isEmpty || safe.hasPrefix("-") || safe.hasPrefix(".") { safe = "db" + safe }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return safe + "-" + formatter.string(from: date) + ".dump"
    }

    private static func allowedInFileName(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "A"..."Z", "a"..."z", "0"..."9", ".", "_", "-": true
        default: false
        }
    }

    /// Creates `name` in `directory` (mode 0600, never an existing file or a link), or `<stem>-2.<ext>`, `-3`, … when
    /// it exists: a dump the Trash refused earlier is never overwritten.
    static func reserveFile(named name: String, in directory: URL) throws -> URL {
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        for attempt in 1...1000 {
            let candidate = attempt == 1 ? name : "\(stem)-\(attempt)" + (ext.isEmpty ? "" : "." + ext)
            let url = directory.appending(path: candidate, directoryHint: .notDirectory)
            let fd = open(url.path(percentEncoded: false), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if fd >= 0 {
                close(fd)
                return url
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw POSIXError(.EEXIST)
    }

    /// Step 1 could not read the list.
    static func listFailure(_ error: Error) -> DatabaseFailure {
        if case PostgresError.needsPassword = error { return .needsPassword }
        return .failed(message(of: error))
    }

    /// Step 4: what the `DROP` failing means.
    static func dropFailure(_ error: Error) -> DatabaseFailure {
        switch error {
        // 55P03: lock_timeout ran out, another session holds a lock on the database: in use as well.
        case PostgresError.sql(state: "55006", _), PostgresError.sql(state: "55P03", _): .inUse
        case PostgresError.sql(state: "3D000", _): .gone
        case PostgresError.sql(state: "42501", _): .noPermission
        case PostgresError.needsPassword: .needsPassword
        default: .failed(message(of: error))
        }
    }

    /// The first line of what went wrong; nil when there is nothing to say.
    static func message(of error: Error) -> String? {
        let text: String?
        switch error {
        case PostgresError.connectionFailed(let message): text = message
        case PostgresError.sql(_, let message): text = message
        case PostgresError.unparsable, PostgresError.nameTooLong, PostgresError.needsPassword: text = nil
        case PostgresDumpError.failed(let message): text = message
        default: text = error.localizedDescription
        }
        return text?.split(whereSeparator: \.isNewline).first.map(String.init)
    }
}
