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

    @Test func summaryOnlyBinaryDiffKeepsTheBlobIdentities() throws {
        let reviewed = "diff --git a/image.png b/image.png\nindex 1111111..2222222 100644\nBinary files a/image.png and b/image.png differ\n"
        let changed = reviewed.replacingOccurrences(of: "2222222", with: "3333333")
        let legacy = UserAttentionSnapshot.digest(reviewed.replacingOccurrences(of: "index 1111111..2222222 100644\n", with: ""))
        #expect(MergeRequestDiffDigest.normalized(reviewed) != MergeRequestDiffDigest.normalized(changed))
        #expect(MergeRequestDiffDigest.normalized(reviewed) != legacy)
        let before = try ReviewDiffSnapshot(head: "before", patch: reviewed, targetBranch: "main", targetProjectID: 1, baseSHA: nil)
        let after = try ReviewDiffSnapshot(head: "after", patch: changed, targetBranch: "main", targetProjectID: 1, baseSHA: nil)
        #expect(after.comparison(with: before) == .changed)
        #expect(after.changedLocations(since: before) == ["image.png"])
    }

    @Test func editsAfterCRLFContextAndQuotedGitPathsKeepTheirReviewLocations() throws {
        let path = #"Za\305\202\304\205cznik.txt"#
        let diff = "diff --git \"a/\(path)\" \"b/\(path)\"\n@@ -1,2 +1,2 @@\n context\r\n-old\r\n+first\r\n"
        let first = try ReviewDiffSnapshot(head: "before", patch: diff, targetBranch: "main", targetProjectID: 1, baseSHA: nil)
        let second = try ReviewDiffSnapshot(head: "after", patch: diff.replacingOccurrences(of: "+first", with: "+second"),
            targetBranch: "main", targetProjectID: 1, baseSHA: nil)
        #expect(second.comparison(with: first) == .changed)
        #expect(second.changedLocations(since: first) == ["Załącznik.txt:2"])
    }

    @Test func diffComparisonSeparatesReplaysFromContextChangesAndActualEdits() throws {
        let first = "diff --git a/A b/A\nindex 1111111..2222222 100644\n--- a/A\n+++ b/A\n@@ -1 +1,2 @@\n context\n+new()\n"
        let second = "diff --git a/B b/B\nindex 3333333..4444444 100644\n--- a/B\n+++ b/B\n@@ -1 +1,2 @@\n other\n+code\n"
        func diff(_ patch: String, _ head: String = "current") throws -> ReviewDiffSnapshot {
            try ReviewDiffSnapshot(head: head, patch: patch, targetBranch: "main", targetProjectID: 1, baseSHA: nil)
        }
        let reviewed = try diff(first + second, "reviewed")
        let replay = try diff(first + second)
        let blob = try diff(first.replacingOccurrences(of: "1111111", with: "aaaaaaa") + second)
        let context = try diff(first.replacingOccurrences(of: " context", with: " new context") + second)
        let changed = try diff(first + second.replacingOccurrences(of: "+code", with: "+fixed"))
        let removed = try diff(first)

        #expect(replay.comparison(with: reviewed) == .unchanged)
        #expect(blob.comparison(with: reviewed) == .uncertain)
        #expect(context.comparison(with: reviewed) == .uncertain)
        #expect(context.changedPaths(since: reviewed) == ["A"])
        #expect(changed.comparison(with: reviewed) == .changed)
        #expect(changed.changedPaths(since: reviewed) == ["B"])
        #expect(changed.changedLocations(since: reviewed) == ["B:2"])
        #expect(removed.comparison(with: reviewed) == .changed)
        #expect(removed.changedPaths(since: reviewed) == ["B"])
        #expect(throws: (any Error).self) { try diff("diff --git a/A b/A\n") }
        let legacy = try JSONDecoder().decode(ReviewDiffSnapshot.self,
            from: Data(#"{"headSHA":"old","digest":"\#(reviewed.digest)"}"#.utf8))
        #expect(replay.comparison(with: legacy) == .uncertain)
    }

    @Test func conflictResolutionPointsAtOnlyTheChangedHunkAtItsNewLine() throws {
        let header = "diff --git a/Client.swift b/Client.swift\n--- a/Client.swift\n+++ b/Client.swift\n"
        let original = "@@ -1 +1,2 @@\n init\n+alreadyReviewed()\n@@ -12 +13 @@\n-old()\n+call()\n"
        let rebased = "@@ -4 +4,2 @@\n init\n+alreadyReviewed()\n@@ -15 +16 @@\n-baseCall()\n+resolvedCall()\n"
        func snapshot(_ patch: String) throws -> ReviewDiffSnapshot {
            try .init(head: "head", patch: header + patch, targetBranch: "main", targetProjectID: 1, baseSHA: nil)
        }
        let data = try JSONEncoder().encode(snapshot(original))
        #expect(!String(decoding: data, as: UTF8.self).contains("alreadyReviewed"))
        let previous = try JSONDecoder().decode(ReviewDiffSnapshot.self, from: data)
        #expect(try snapshot(rebased).changedLocations(since: previous) == ["Client.swift:16"])
        #expect(try snapshot("@@ -12 +11,0 @@\n-onlyRemoved()\n").changedLocations(since: previous) == ["Client.swift"])
    }

    @Test func onlyCompleteTextHunksCanProveAReplay() throws {
        let header = "diff --git a/A b/A\nindex 1111111..2222222 100644\n--- a/A\n+++ b/A\n"
        func snapshot(_ body: String) throws -> ReviewDiffSnapshot {
            try .init(head: "head", patch: header + body, targetBranch: "main", targetProjectID: 1, baseSHA: nil)
        }
        let complete = "@@ -1 +1,2 @@ fn\n context\n+new\n"
        let valid = complete + "@@ -14,2 +15 @@\n-removed\n last\n\\ No newline at end of file\n"
        #expect(try snapshot(valid).comparison(with: snapshot(valid)) == .unchanged)
        for invalid in ["@@ -1 +1 @@\n", "@@ -1,2 +1,2 @@\n-old\n+new\n", complete + "@@ -4 +5 @@\n-old\n",
                        "@@ -0,0 +1 @@\n+one\n+two\n", "@@ -1 +1 @@\n context\n", "@@ -0 +x @@\n+x\n"] {
            #expect(throws: (any Error).self) { try snapshot(invalid) }
        }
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

        let incremental = IncrementalReviewScope(reviewedHead: reviewed, currentHead: current, diffComparison: .changed).instructions
        #expect(incremental.contains("Incremental re-review") && incremental.contains(reviewed) && incremental.contains("/versions"))
        #expect(incremental.contains("only what changed") && incremental.contains("unrelated target-branch commits"))
        #expect(!incremental.contains("entire current MR diff"))

        let notes = IncrementalReviewScope(currentHead: current, changedNoteIDs: [5, 8]).instructions
        #expect(notes.contains("5, 8") && notes.contains("Assess only these notes") && !notes.contains("Incremental"))

        let unknownHead = IncrementalReviewScope(reviewedHead: reviewed).instructions
        #expect(unknownHead.contains("If the current head differs") && unknownHead.contains(reviewed))

        let full = IncrementalReviewScope(reviewedHead: reviewed, currentHead: current, changedNoteIDs: [5], fullReview: true).instructions
        #expect(full.contains("Full review from scratch") && !full.contains("Incremental") && !full.contains("Assess only"))
    }

    @Test(arguments: CodeHost.allCases)
    func missingSnapshotsNarrowTheReviewToNewEditsAndIntegrationRisks(_ provider: CodeHost) {
        let reviewed = String(repeating: "a", count: 40)
        let current = String(repeating: "b", count: 40)
        for head in [nil, current] {
            let task = IncrementalReviewScope(reviewedHead: reviewed, currentHead: head).instructions(for: provider)
            #expect(task.contains("conflict resolutions") && task.contains("integration risks"))
            #expect(task.contains(provider == .gitHub ? "each head's merge base" : "/versions"))
            #expect(!task.contains("entire current MR diff"))
        }
    }

    @Test(arguments: CodeHost.allCases)
    func cleanReplayWithANewReplyOnlyReviewsThatReply(_ provider: CodeHost) {
        let scope = IncrementalReviewScope(reviewedHead: "before", currentHead: "replayed",
            diffComparison: .unchanged, changedNoteIDs: [105])
        let task = scope.instructions(for: provider)
        #expect(task.contains("105") && task.contains("Assess only these notes"))
        #expect(task.contains("Do not review unchanged code again"))
        #expect(!task.contains("entire current MR diff"))
    }

    @Test(arguments: ["reset", "manual", "other-reviewer", "local-manual", "missing-version"])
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
                if scenario == "missing-version" { return InMemoryGitLab.output("[]") }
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
            #expect(scope.prior == nil)
            #expect(scope.head == nil)
            #expect(scope.instructions.contains("Discard scope limits inferred solely from that approval"))
            #expect(scope.instructions.contains("a separate documented review"))
            #expect(gitlab.requests.isEmpty)
        } else if scenario == "missing-version" {
            #expect(scope.prior?.date == MergeRequestReviewHistory.date("2026-11-30T10:00:00Z"))
            #expect(scope.head == nil)
            #expect(scope.instructions.contains("Establish the approved revision"))
        } else {
            #expect(scope.head == approved)
            #expect(scope.instructions.contains(approved))
            #expect(!scope.instructions.contains(current))
            #expect(scope.instructions.contains("only confirmed merge blockers"))
            #expect(scope.instructions.contains("since the approval"))
            #expect(scope.instructions.contains("failure in unchanged code"))
            #expect(scope.instructions.contains("makes it reachable"))
            #expect(scope.instructions.contains("Never report pre-existing issues"))
            #expect(!scope.instructions.contains("newly discovered critical"))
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
        #expect(TodoAutomationService.reviewScope(work: work, reviewer: user, settings: settings, directory: directory) == nil)

        try await AssistantJobJournal.save(.init(result: .init(status: .succeeded, summary: "Reviewed"), output: ""),
            for: job, reviewVerdict: verdict)
        let task = try #require(TodoAutomationService.reviewScope(work: work, reviewer: user, settings: settings, directory: directory))
        #expect(task.instructions.contains(head))
        #expect(task.timeline.comparisonHead == head)
        let admitted = try #require(task.timeline.pinned(to: "current"))
        #expect(admitted.head == "current" && admitted.comparisonHead == head)
        #expect(task.timeline.pinned(to: nil) == nil)
        #expect(admitted.pinned(to: "newer") == nil)
        let other = GitLabAuthenticatedUser(id: 2, username: user.username)
        #expect(TodoAutomationService.reviewScope(work: work, reviewer: other, settings: settings, directory: directory) == nil)
    }

    private func discussions(_ json: String) throws -> [GitLabMergeRequestDiscussion] {
        try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(json.utf8))
    }
}
