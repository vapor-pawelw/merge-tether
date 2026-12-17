import Foundation
import Observation

/// A verification can run inside an already confirmed operation, such as a
/// manual merge. Restart just the read-only step and let its caller run once.
@MainActor @Observable
final class AgentContextVerifications {
    private struct Attempt {
        let target: MRAutomationScope.Target
        let cancel: () -> Void
        var restarting = false
    }

    private var attempts: [UUID: Attempt] = [:]

    /// Cancelled attempts still own their read until they have drained.
    func isRunning(for target: MRAutomationScope.Target) -> Bool {
        attempts.values.contains { $0.target == target }
    }

    func ids(for target: MRAutomationScope.Target) -> [UUID] {
        attempts.compactMap { id, attempt in
            attempt.target == target && !attempt.restarting ? id : nil
        }
    }

    func restart(for target: MRAutomationScope.Target, ids: Set<UUID>) {
        for id in ids where attempts[id]?.target == target {
            attempts[id]?.restarting = true
            attempts[id]?.cancel()
        }
    }

    func run<Value: Sendable>(for target: MRAutomationScope.Target,
                              operation: @escaping @MainActor (UUID) async throws -> Value) async throws -> Value {
        while true {
            try Task.checkCancellation()
            let id = UUID()
            let task = Task {
                try Task.checkCancellation()
                return try await operation(id)
            }
            attempts[id] = Attempt(target: target, cancel: { task.cancel() })
            let result = await withTaskCancellationHandler {
                await task.result
            } onCancel: {
                task.cancel()
            }
            let restarting = attempts.removeValue(forKey: id)?.restarting == true
            try Task.checkCancellation()
            // Even a verifier that ignored cancellation cannot deliver the old verdict.
            if !restarting { return try result.get() }
        }
    }
}
