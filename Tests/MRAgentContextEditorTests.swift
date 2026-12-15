import Foundation
import MergeTetherRemote
import Testing
@testable import MergeTether

@MainActor
struct MRAgentContextEditorTests {
    private let initial = MRAgentContextSnapshot(text: "Original", revision: UUID(), activityID: nil)

    @Test func applyingChecksCurrentWorkAndCancellingTheAlertKeepsEditsLocal() async {
        let running = MRAgentContextSnapshot(text: initial.text, revision: initial.revision, activityID: "review")
        var current = running
        var writes: [String] = []
        let draft = MRAgentContextDraft(initial: initial, current: { current }) { text, expected, decision in
            #expect(expected == self.initial)
            #expect(decision == .apply)
            writes.append(text)
            return .saved
        }

        draft.text = "  Check the migration.\nFollow-up in !42.\n"
        await draft.submit()
        #expect(draft.confirmation == running)
        current = initial
        await draft.submit()
        #expect(draft.confirmation == running)
        draft.confirmation = nil
        #expect(writes.isEmpty)
        #expect(draft.text == "  Check the migration.\nFollow-up in !42.\n")

        await draft.submit()
        #expect(writes == ["Check the migration.\nFollow-up in !42."])
        #expect(draft.result == .saved)
        #expect(!draft.canApply)
    }

    @Test(arguments: [MRAgentContextDecision.saveOnly, .restart])
    func explicitChoiceCoversOnlyTheTaskShownInTheAlert(_ choice: MRAgentContextDecision) async throws {
        let running = MRAgentContextSnapshot(text: initial.text, revision: initial.revision, activityID: "verification")
        var reads = 0
        var decisions: [MRAgentContextDecision] = []
        let draft = MRAgentContextDraft(initial: initial, current: {
            reads += 1
            return running
        }) { value, expected, decision in
            #expect(expected == running)
            #expect(value == "")
            decisions.append(decision)
            return .saved
        }
        draft.text = " \n"
        await draft.submit()
        let confirmation = try #require(draft.confirmation)
        #expect(decisions.isEmpty)
        draft.confirmation = nil
        await draft.submit(choice, confirmed: confirmation)
        #expect(reads == 1)
        #expect(decisions == [choice])
    }

    @Test func editsSurviveStaleOrUnavailableReadsAndFailedWrites() async {
        var current: MRAgentContextSnapshot?
        var writes = 0
        let draft = MRAgentContextDraft(initial: initial, current: { current }) { _, _, _ in
            writes += 1
            return .failed
        }
        draft.text = "My edits"
        await draft.submit()
        #expect(draft.result == .failed)
        current = .init(text: initial.text, revision: UUID(), activityID: "another task")
        await draft.submit()
        #expect(draft.result == .changed)
        #expect(draft.confirmation == nil)
        #expect(writes == 0)

        current = initial
        await draft.submit()
        #expect(draft.result == .failed)
        #expect(draft.text == "My edits")
        #expect(draft.canApply)
        #expect(writes == 1)
    }

    @Test func aFailedRestartDoesNotOfferToSaveTheSameChangeAgain() async throws {
        let running = MRAgentContextSnapshot(text: initial.text, revision: initial.revision, activityID: "review")
        let draft = MRAgentContextDraft(initial: running, current: { running }) { _, _, _ in .restartFailed }
        draft.text = "New context"
        await draft.submit()
        let confirmation = try #require(draft.confirmation)
        await draft.submit(.restart, confirmed: confirmation)
        #expect(draft.result == .restartFailed)
        #expect(!draft.canApply)
    }

    @Test func repeatedApplyDuringALiveReadSavesOnlyOnce() async {
        var reads = 0
        var writes = 0
        let draft = MRAgentContextDraft(initial: initial, current: {
            reads += 1
            await Task.yield()
            return self.initial
        }) { _, _, _ in
            writes += 1
            return .saved
        }
        draft.text = "Review the new format"
        let secondTap = Task { await draft.submit() }
        await draft.submit()
        await secondTap.value
        #expect(reads == 1)
        #expect(writes == 1)
    }

    @Test func unchangedAndOversizedInputDoesNotStartASave() async {
        let draft = MRAgentContextDraft(initial: initial, current: {
            Issue.record("Invalid edits should stay local")
            return nil
        }) { _, _, _ in
            Issue.record("Unexpected write")
            return .failed
        }
        draft.text = initial.text + "\n"
        #expect(!draft.canApply)
        await draft.submit()
        draft.text = String(repeating: "ą", count: MRAgentContextSnapshot.maximumBytes / 2)
        #expect(draft.canApply)
        draft.text.append("a")
        #expect(draft.tooLong)
        #expect(!draft.canApply)
        await draft.submit()
    }
}
