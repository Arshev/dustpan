import Foundation

/// Runs blocking synchronous work (a tree walk, file removal) on a dispatch queue, bridged with a continuation, so it
/// never holds one of the few cooperative-pool threads that every `async` task shares.
func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async { continuation.resume(returning: work()) }
    }
}
