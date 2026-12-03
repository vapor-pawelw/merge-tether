import Foundation
import Testing
@testable import MergeTether

@MainActor
struct IncrementalReviewScopeTests {
    @Test func diffDigestIgnoresBlobIDsAndHunkOffsetsButNotContent() {
        let reviewed = "diff --git a/A b/A\nindex 1111111..2222222 100644\n@@ -1,2 +1,3 @@ func a()\n context\n+added\n"
        let rebased = "diff --git a/A b/A\nindex 3333333..4444444 100644\n@@ -40,2 +40,3 @@ func a()\n context\n+added\n"
        let changed = "diff --git a/A b/A\nindex 3333333..5555555 100644\n@@ -40,2 +40,3 @@ func a()\n context\n+added differently\n"
        #expect(MergeRequestDiffDigest.normalized(reviewed) == MergeRequestDiffDigest.normalized(rebased))
        #expect(MergeRequestDiffDigest.normalized(reviewed) != MergeRequestDiffDigest.normalized(changed))
    }

    @Test func summaryOnlyBinaryDiffKeepsTheBlobIdentities() {
        let reviewed = "diff --git a/image.png b/image.png\nindex 1111111..2222222 100644\nBinary files a/image.png and b/image.png differ\n"
        let changed = reviewed.replacingOccurrences(of: "2222222", with: "3333333")
        let legacy = UserAttentionSnapshot.digest(reviewed.replacingOccurrences(of: "index 1111111..2222222 100644\n", with: ""))
        #expect(MergeRequestDiffDigest.normalized(reviewed) != MergeRequestDiffDigest.normalized(changed))
        #expect(MergeRequestDiffDigest.normalized(reviewed) != legacy)
    }

    @Test func changedNotesListOnlyNewOrEditedNotesOfOtherParticipants() throws {
        let before = try discussions(#"[{"id":"t","notes":[{"id":1,"author":{"id":2},"system":false,"body":"A"},{"id":2,"author":{"id":9},"system":false,"body":"Mine"}]}]"#)
        let after = try discussions(#"[{"id":"t","notes":[{"id":1,"author":{"id":2},"system":false,"body":"A"},{"id":2,"author":{"id":9},"system":false,"body":"Mine, edited"},{"id":3,"author":{"id":3},"system":false,"body":"New"},{"id":4,"author":{"id":3},"system":true,"body":"pushed"}]}]"#)
        let previous = MergeRequestDiffDigest.noteRevisions(before, excludingAuthor: 9)
        let current = MergeRequestDiffDigest.noteRevisions(after, excludingAuthor: 9)
        #expect(MergeRequestDiffDigest.changedNotes(from: previous, to: current) == [3])
    }

    @Test func instructionsLimitEachPassToWhatChanged() {
        let reviewed = String(repeating: "a", count: 40), current = String(repeating: "b", count: 40)
        #expect(IncrementalReviewScope(currentHead: current).instructions.isEmpty)
        #expect(IncrementalReviewScope(reviewedHead: current, currentHead: current).instructions.isEmpty)

        let incremental = IncrementalReviewScope(reviewedHead: reviewed, currentHead: current).instructions
        #expect(incremental.contains("Incremental re-review") && incremental.contains(reviewed) && incremental.contains("/versions"))
        #expect(incremental.contains("Do not raise new findings about code or discussions you already assessed"))

        let rebase = IncrementalReviewScope(reviewedHead: reviewed, currentHead: current, diffUnchanged: true).instructions
        #expect(rebase.contains("identical") && rebase.contains("raise no new code findings") && !rebase.contains("Incremental"))

        let notes = IncrementalReviewScope(currentHead: current, changedNoteIDs: [5, 8]).instructions
        #expect(notes.contains("5, 8") && notes.contains("Assess only these notes") && !notes.contains("Incremental"))

        let unknownHead = IncrementalReviewScope(reviewedHead: reviewed).instructions
        #expect(unknownHead.contains("If the current head differs") && unknownHead.contains(reviewed))

        let full = IncrementalReviewScope(reviewedHead: reviewed, currentHead: current, changedNoteIDs: [5], fullReview: true).instructions
        #expect(full.contains("Full review from scratch") && !full.contains("Incremental") && !full.contains("Assess only"))
    }

    @Test(arguments: ["reset", "manual", "other-reviewer", "local-manual"])
    func onlyPersonalManualRemovalDiscardsTheAcceptedRevision(_ scenario: String) async throws {
        let approved = String(repeating: "a", count: 40)
        let current = String(repeating: "b", count: 40)
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let host = "gitlab.example.test"
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: user.username, projectID: 7, iid: 13)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: host, username: user.username)
        let action = scenario == "reset" ? "reset approvals from @owner" : "unapproved this merge request"
        let actor = scenario == "manual" ? 1 : 2
        let notes = try discussions(#"[{"id":"activity","notes":[{"id":9,"author":{"id":1},"system":true,"body":"approved this merge request","created_at":"2026-11-30T10:00:00Z"},{"id":10,"author":{"id":\#(actor)},"system":true,"body":"\#(action)","created_at":"2026-11-30T10:10:00Z"}]}]"#)
        gitlab.handler = { call in
            if call.endpoint.hasPrefix("/projects/7/merge_requests/13/versions?") {
                return InMemoryGitLab.output(#"[{"head_commit_sha":"\#(current)","created_at":"2026-11-30T10:05:00Z"},{"head_commit_sha":"\#(approved)","created_at":"2026-11-30T09:00:00Z"}]"#)
            }
            return try gitlab.unexpected(call)
        }
        let local: MRAutomationEvent? = if scenario == "local-manual" {
            .init(id: UUID(), target: target, createdAt: try #require(MergeRequestReviewHistory.date("2026-11-30T10:15:00Z")),
                action: .removeApproval, origin: .manual, state: .completed, message: nil)
        } else { nil }
        let scope = await IncrementalReviewScope.approvalScope(glab: glab, target: target, userID: user.id,
            discussions: notes, localDecision: local)
        if ["manual", "local-manual"].contains(scenario) {
            #expect(scope.head == nil)
            #expect(scope.instructions.contains("Discard scope limits inferred solely from that approval"))
            #expect(scope.instructions.contains("a separate documented review"))
            #expect(gitlab.requests.isEmpty)
        } else {
            #expect(scope.head == approved)
            #expect(scope.instructions.contains(approved))
            #expect(!scope.instructions.contains(current))
            #expect(scope.instructions.contains("critical (P0)"))
        }
    }

    @Test func repeatedReviewRequestScopesToTheAuthenticatedReviewOfTheSameUser() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "IncrementalReviewScope.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let work = AssistantAutomationRunner.MergeRequestWork(host: "gitlab.example.test", projectID: 7, iid: 13)
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let head = String(repeating: "a", count: 40)
        let job = AssistantAutomationRunner.Handoff(id: UUID(),
            key: .init(assistant: .codex, work: work, username: user.username, workspace: "", access: .gitLabRead),
            title: "Review", prompt: "Review", createdAt: Date(), allowsPush: false,
            execution: .init(state: .succeeded), workflow: .review, expectedHeadSHA: head)
        defer { try? FileManager.default.removeItem(at: AssistantJobJournal.checkpointURL(for: job.id)) }
        settings.assistantHandoffs = [job]
        let verdict = ReviewVerdict(version: 1, host: work.host, projectID: 7, iid: 13, headSHA: head,
            verdict: .objections, discussionFingerprint: "x", username: user.username, userID: user.id, runID: job.id)
        let file = ReviewVerdictStore.fileURL(host: work.host, projectID: 7, iid: 13, in: directory)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(verdict).write(to: file)
        #expect(TodoAutomationService.reviewScope(work: work, reviewer: user, settings: settings, directory: directory).isEmpty)

        try await AssistantJobJournal.save(.init(result: .init(status: .succeeded, summary: "Reviewed"), output: ""),
            for: job, reviewVerdict: verdict)
        #expect(TodoAutomationService.reviewScope(work: work, reviewer: user, settings: settings, directory: directory).contains(head))
        let other = GitLabAuthenticatedUser(id: 2, username: user.username)
        #expect(TodoAutomationService.reviewScope(work: work, reviewer: other, settings: settings, directory: directory).isEmpty)
    }

    private func discussions(_ json: String) throws -> [GitLabMergeRequestDiscussion] {
        try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(json.utf8))
    }
}
