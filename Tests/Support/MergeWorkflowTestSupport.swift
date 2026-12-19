import Foundation
import Testing
@testable import MergeTether

extension MergeWorkflowAutomation {
    /// Wait for scans and admission checks. Queued work can legitimately be paused.
    func waitForAdmissions(including coordinator: AssistantJobCoordinator? = nil) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while isPolling || hasActiveWork {
            try #require(ContinuousClock.now < deadline, "Workflow admission did not finish")
            try await Task.sleep(for: .milliseconds(5))
        }
        await coordinator?.waitForTermination()
    }
}
