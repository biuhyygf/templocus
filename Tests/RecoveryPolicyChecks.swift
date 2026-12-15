import Foundation

@main
struct RecoveryPolicyChecks {
    static func main() {
        let gate = SessionGenerationGate()
        let first = gate.advance()
        precondition(gate.isCurrent(first))
        let newer = gate.advance()
        precondition(!gate.isCurrent(first), "Old queued writes must be invalidated")
        precondition(gate.isCurrent(newer))
        DispatchQueue.concurrentPerform(iterations: 500) { _ in _ = gate.advance() }
        precondition(!gate.isCurrent(newer), "Stop/new requests must invalidate old writes")
        precondition(gate.advance() == newer + 501, "Generation changes must be thread safe")
        let delays = (0...8).map { SessionRecoveryPolicy.retryDelay(attempt: $0) }
        precondition(delays == [2, 4, 8, 16, 32, 60, 60, 60, 60])
        print("Recovery policy checks passed")
    }
}
