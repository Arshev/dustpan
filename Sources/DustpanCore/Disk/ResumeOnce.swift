import Foundation

/// Resumes a continuation exactly once, whoever comes first.
final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?

    func set(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending {
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    /// True when this call resumed it.
    @discardableResult
    func resume(with result: Result<T, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard pending == nil else { return false }
        pending = result
        if let continuation {
            self.continuation = nil
            continuation.resume(with: result)
        }
        return true
    }
}
