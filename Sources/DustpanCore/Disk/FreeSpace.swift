import Foundation

public enum FreeSpace {
    /// Bytes available to unprivileged users on the volume holding `url` (`f_bavail * f_bsize`).
    public static func available(at url: URL) throws -> Int64 {
        var stats = statfs()
        guard statfs(url.path(percentEncoded: false), &stats) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return Int64(stats.f_bavail) * Int64(stats.f_bsize)
    }
}
