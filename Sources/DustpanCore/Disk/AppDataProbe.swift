import Foundation

/// Whether the folders of other applications' data (`~/Library/Containers`, `~/Library/Group Containers`) can be read
/// now.
public enum AppDataAccess: Equatable, Sendable {
    /// Read, or absent: the scan goes on as usual.
    case readable
    /// Refused: the scan meets the refusal itself and asks for Full Disk Access as for any other folder.
    case denied
    /// No answer in time: macOS is most likely asking the user, and every read inside waits for that answer.
    case pending
}

public protocol AppDataProbing: Sendable {
    func access(_ folder: URL) async -> AppDataAccess
}

/// Opens the folder and reads one entry on a thread of its own, and waits for that at most `deadline` (ruling 5).
///
/// While macOS shows "would like to access data from other apps", `opendir` inside these folders blocks until the
/// user answers. The waiting thread is never killed: it ends by itself once the prompt is answered.
public struct AppDataProbe: AppDataProbing {
    public static let deadline: Duration = .seconds(2)
    /// The name of the thread the opener runs on.
    static let threadName = "io.github.arshev.dustpan.app-data-probe"

    private let deadline: Duration
    private let opener: @Sendable (String) -> Int32

    /// - Parameter opener: opens the path and returns 0 or `errno`; it may block for as long as the prompt stays open.
    public init(
        deadline: Duration = deadline, opener: @escaping @Sendable (String) -> Int32 = AppDataProbe.openAndReadOne
    ) {
        self.deadline = deadline
        self.opener = opener
    }

    public func access(_ folder: URL) async -> AppDataAccess {
        let path = folder.path(percentEncoded: false)
        let (opener, deadline) = (opener, deadline)
        let once = ResumeOnce<AppDataAccess>()
        let answer = try? await withCheckedThrowingContinuation { continuation in
            once.set(continuation)
            let timer = Task {
                try? await Task.sleep(for: deadline)
                once.resume(with: .success(.pending))
            }
            // A dedicated thread, never the cooperative pool: a blocked call there would hold one of its few threads
            // until the user answers.
            let thread = Thread {
                if once.resume(with: .success(Self.access(errorCode: opener(path)))) { timer.cancel() }
            }
            thread.name = Self.threadName
            thread.start()
        }
        return answer ?? .pending
    }

    /// Any error other than a refusal counts as readable: the scan meets it on its own, as before.
    static func access(errorCode: Int32) -> AppDataAccess {
        switch errorCode {
        case EPERM, EACCES: .denied
        default: .readable
        }
    }

    /// Reads the folder, then one level deeper: 0, or the `errno` of the step that failed.
    ///
    /// The top-level listing of `~/Library/Containers` can pass while reading inside another app's container waits
    /// for the prompt (seen live: the folder was listed, then `open` on `Containers/<id>` blocked). So the first
    /// entry not starting with "." is opened too: its `Data` folder when it has one, else the entry itself, and one
    /// entry is read from it. A missing folder, or an entry that vanished or is not a folder, counts as readable (0).
    /// Symlinks are never followed; nothing is written.
    @Sendable public static func openAndReadOne(_ path: String) -> Int32 {
        guard let dir = opendir(path) else { return errno == ENOENT ? 0 : errno }
        defer { closedir(dir) }
        var child: String?
        while child == nil {
            errno = 0
            guard let entry = readdir(dir) else { return errno }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if !name.hasPrefix(".") { child = name }
        }
        guard let child else { return 0 }

        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let childFD = openat(dirfd(dir), child, flags)
        guard childFD >= 0 else { return skippable(errno) }
        var info = stat()
        var target = childFD
        if fstatat(childFD, "Data", &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR {
            target = openat(childFD, "Data", flags)
            let failure = errno
            close(childFD)
            guard target >= 0 else { return skippable(failure) }
        }
        guard let inner = fdopendir(target) else {
            let failure = errno
            close(target)
            return skippable(failure)
        }
        defer { closedir(inner) }
        errno = 0
        return readdir(inner) == nil ? skippable(errno) : 0
    }

    /// One level down, a vanished entry or a file is no answer about access.
    private static func skippable(_ code: Int32) -> Int32 {
        code == ENOENT || code == ENOTDIR ? 0 : code
    }
}
