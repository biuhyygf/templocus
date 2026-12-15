import Foundation

/// Shared between the main actor and native-engine queue. An older queued
/// location write must never overtake a newer teleport or a Stop request.
final class SessionGenerationGate {
    private let lock = NSLock()
    private var generation: UInt64 = 0

    func advance() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        generation &+= 1
        return generation
    }

    func isCurrent(_ candidate: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == candidate
    }
}

enum SessionRecoveryPolicy {
    static func retryDelay(attempt: Int) -> Int {
        min(60, 2 << min(max(0, attempt), 5))
    }
}
