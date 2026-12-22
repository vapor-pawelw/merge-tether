import Foundation
import Testing
@testable import MergeTether

@MainActor
struct MergeWorkflowMonitorTests {
    @Test func corruptWorkflowBaselinesCannotBeOverwrittenOrReplayFailureWork() async throws {
        // given
        let suite = "CorruptWorkflowBaselines.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "automation.mergeWorkflowBaselines.v1"
        let raw = Data("unsupported baseline history".utf8)
        defaults.set(raw, forKey: key)
        let gitlab = pipelineGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: "gitlab.example.test", username: "owner")
        let failed = try JSONDecoder().decode(GitLabMergeRequest.self,
            from: Data(mergeRequest(11, sha: String(repeating: "a", count: 40), pipeline: "failed").utf8))
        var events: [MergeWorkflowEvent] = []

        // when
        for _ in 0..<2 {
            let monitor = MergeWorkflowMonitor(defaults: defaults)
            await monitor.poll(glab: glab, host: "gitlab.example.test", user: .init(id: 1, username: "owner"),
                authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200) { events += $0; return true }
        }

        // then
        #expect(events.isEmpty)
        #expect(defaults.data(forKey: key) == raw)
        #expect(!SettingsManager(defaults: defaults).automaticActionsAllowed)
        #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func workflowEventsWaitForTheirBaselineWriteAndStayHeldAfterRestart() async throws {
        // given
        let f = try PipelineFailureFixture()
        defer { f.close() }
        let key = "automation.mergeWorkflowBaselines.v1"
        let defaults = try #require(PersistenceFaultDefaults(suiteName: f.suite))
        defaults.rejectedKey = key
        let state = SettingsManager(defaults: defaults)
        let first = f.make(settings: state)

        // when
        try await f.observe(first)
        let queued = try #require(state.workflowActivity.first)
        #expect(queued.state == .queued)
        #expect(queued.event.jobID == f.failedJob.id)
        #expect(!state.automaticActionsAllowed)
        #expect(defaults.data(forKey: key) == nil)
        #expect(f.starts == 0 && f.writes.isEmpty)

        // then
        let restored = SettingsManager(defaults: f.defaults)
        #expect(restored.workflowActivity.map(\.id) == [queued.id])
        try await f.observe(f.make(settings: restored))
        #expect(restored.workflowActivity.map(\.state) == [.queued])
        #expect(!restored.automaticActionsAllowed)
        #expect(restored.assistantHandoffs.isEmpty)
        #expect(f.starts == 0 && f.writes.isEmpty)
    }

    private func pipelineGitLab(jobID: Int = 42) -> InMemoryGitLab {
        let gitlab = InMemoryGitLab()
        gitlab.handler = { call in
            if call.endpoint.contains("/pipelines/310/jobs") {
                return try InMemoryGitLab.json([["id": jobID, "status": "failed", "allow_failure": false, "failure_reason": "script_failure"]])
            }
            return try gitlab.unexpected(call)
        }
        return gitlab
    }

    @Test func pausedDraftFailureIsNotConsumedBeforeExplicitOptInEvenAcrossRestart() async throws {
        let suite = "DraftWorkflowPause.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gitlab = pipelineGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: "gitlab.example.test", username: "owner")
        let failed = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(
            mergeRequest(11, sha: String(repeating: "a", count: 40), pipeline: "failed")
                .replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#).utf8))
        var scope = MRAutomationScope()
        let target = MRAutomationScope.Target(host: "gitlab.example.test", username: "owner", projectID: 7, iid: 11)
        // A legacy active override represents tracking, not explicit Draft permission.
        scope[target] = .active
        var events: [MergeWorkflowEvent] = []
        let monitor = MergeWorkflowMonitor(defaults: defaults)
        await monitor.poll(glab: glab, host: target.host, user: .init(id: 1, username: target.username),
            authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200, automationScope: scope) { events += $0; return true }
        #expect(events.isEmpty)
        events.removeAll()

        scope.setEnabled(true, for: target, isDraft: true)
        let restarted = MergeWorkflowMonitor(defaults: defaults)
        await restarted.poll(glab: glab, host: target.host, user: .init(id: 1, username: target.username),
            authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200, automationScope: scope) { events += $0; return true }
        #expect(events.count == 1 && events.first?.mergeRequest.draft == true)
        await restarted.poll(glab: glab, host: target.host, user: .init(id: 1, username: target.username),
            authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200, automationScope: scope) { events += $0; return true }
        #expect(events.count == 1)
    }

    @Test func optingOutDuringWorkflowReadsPreservesThePendingEventForLaterOptIn() async throws {
        let suite = "DraftWorkflowPolicyRace.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gitlab = pipelineGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: "gitlab.example.test", username: "owner")
        let failed = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(
            mergeRequest(11, sha: String(repeating: "a", count: 40), pipeline: "failed")
                .replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#).utf8))
        let target = MRAutomationScope.Target(host: "gitlab.example.test", username: "owner", projectID: 7, iid: 11)
        var scope = MRAutomationScope()
        scope.setEnabled(true, for: target, isDraft: true)
        let admittedScope = scope
        var events: [MergeWorkflowEvent] = []
        let monitor = MergeWorkflowMonitor(defaults: defaults)
        gitlab.beforeCommand = { call in
            if call.endpoint.contains("/pipelines/310/jobs") { scope.setEnabled(false, for: target, isDraft: true) }
        }
        await monitor.poll(glab: glab, host: target.host, user: .init(id: 1, username: target.username),
            authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200, automationScope: admittedScope,
            isCurrent: { scope == admittedScope }) { events += $0; return true }
        #expect(scope != admittedScope)
        #expect(events.isEmpty)

        gitlab.beforeCommand = nil
        scope.setEnabled(true, for: target, isDraft: true)
        let restarted = MergeWorkflowMonitor(defaults: defaults)
        await restarted.poll(glab: glab, host: target.host, user: .init(id: 1, username: target.username),
            authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200, automationScope: scope) { events += $0; return true }
        #expect(events.count == 1)
    }

    @Test func existingFailedPipelineIsDiscoveredOnFirstPollAndNotReplayedAfterRestart() async throws {
        let suite = "MergeWorkflowColdPipeline.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let failed = try JSONDecoder().decode(GitLabMergeRequest.self,
            from: Data(mergeRequest(11, sha: String(repeating: "a", count: 40), pipeline: "failed").utf8))
        var events: [MergeWorkflowEvent] = []
        for jobID in [42, 42, 43, 43] {
            let gitlab = pipelineGitLab(jobID: jobID)
            defer { gitlab.close() }
            let glab = gitlab.service(host: "gitlab.example.test", username: "owner")
            let monitor = MergeWorkflowMonitor(defaults: defaults)
            await monitor.poll(glab: glab, host: "gitlab.example.test", user: .init(id: 1, username: "owner"),
                authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200) { events += $0; return true }
            #expect(events.map(\.jobID) == (jobID == 42 ? [42] : [42, 43]))
        }
        #expect(events.allSatisfy { $0.pipelineID == 310 })
        #expect(Set(events.map(\.identity)).count == 2)
    }

    @Test func currentApprovalDefersReviewUpdatesUntilGitLabResetsIt() async throws {
        let reviewed = String(repeating: "a", count: 40)
        let current = String(repeating: "b", count: 40)
        let suite = "ApprovedReviewUpdate.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let glab = gitlab.service(host: host, username: user.username)
        gitlab.write("request", mergeRequest(13, sha: reviewed, author: 2))
        gitlab.write("approvals", #"{"approved_by":[{"user":{"id":1}}]}"#)
        gitlab.write("threads", #"[{"id":"mine","notes":[{"id":100,"author":{"id":1},"system":false}]}]"#)
        gitlab.handler = { call in
            switch call.endpoint {
            case let path where path.contains("reviewer_id=1"): return InMemoryGitLab.output("[\(gitlab.text("request"))]")
            case let path where path.contains("/reviewers?"): return InMemoryGitLab.output(#"[{"user":{"id":1},"state":"reviewed"}]"#)
            case let path where path.contains("/discussions?"): return try gitlab.response("threads")
            case "/projects/7/merge_requests/13/approvals": return try gitlab.response("approvals")
            default: return try gitlab.unexpected(call)
            }
        }
        var events: [MergeWorkflowEvent] = []
        func poll(_ monitor: MergeWorkflowMonitor) async {
            await monitor.poll(glab: glab, host: host, user: user, authored: [], enabled: [.reviewUpdate], reviewSLA: 3600) {
                events += $0
                return true
            }
        }
        let monitor = MergeWorkflowMonitor(defaults: defaults)
        await poll(monitor)
        gitlab.write("threads", #"[{"id":"mine","notes":[{"id":100,"author":{"id":1},"system":false},{"id":101,"author":{"id":2},"system":false}]}]"#)
        gitlab.write("request", mergeRequest(13, sha: current, author: 2))
        await poll(monitor)
        #expect(events.isEmpty)

        gitlab.write("approvals", #"{"approved_by":[{"user":{"id":3}}]}"#)
        let restarted = MergeWorkflowMonitor(defaults: defaults)
        await poll(restarted)
        await poll(restarted)
        #expect(events.map(\.mergeRequest.sha) == [current])
        #expect(events.first?.reviewUpdateReasons == [.headChanged, .authorReplied])
    }

    @Test func staleCurrentHeadVerdictSchedulesOneReviewPerDiscussionRevision() async throws {
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: String(repeating: "a", count: 40), author: 2))
        defer { fixture.cleanUp() }
        var events: [MergeWorkflowEvent] = []
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        events += await fixture.poll(monitor)
        #expect(events.count == 1)
        #expect(events.first?.kind == .reviewUpdate)
        #expect(events.first?.context.contains("discussion") == true)
        #expect(events.first?.reviewUpdateReasons == [.discussionsChanged])
        events += await fixture.poll(monitor)
        let restarted = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        events += await fixture.poll(restarted)
        #expect(events.count == 1)

        // Resolution changes do not invalidate the verdict's text or start another run.
        try fixture.write("threads", fixture.liveThreads.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
        events += await fixture.poll(restarted)
        #expect(events.count == 1)
        let edited = fixture.liveThreads.replacingOccurrences(of: "Other reviewer's condition", with: "Additional requirement")
        try fixture.write("threads", edited)
        events += await fixture.poll(restarted)
        #expect(events.count == 2)
        #expect(Set(events.map(\.identity)).count == 2)
        try fixture.recordVerdict(threads: edited)
        events += await fixture.poll(restarted)
        #expect(events.count == 2)
    }

    @Test func shiftedPatchAsksForVerificationButANewEditNeedsIncrementalReview() async throws {
        let reviewed = String(repeating: "a", count: 40)
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: reviewed, author: 2))
        defer { fixture.cleanUp() }
        try fixture.recordVerdict(threads: fixture.liveThreads)
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        var events: [MergeWorkflowEvent] = []
        events += await fixture.poll(monitor)
        #expect(events.isEmpty)

        // A rebase moves blob IDs and hunk offsets but keeps the MR's own changes.
        let rebased = String(repeating: "b", count: 40)
        try fixture.write("request", mergeRequest(13, sha: rebased, author: 2))
        try fixture.write("diff", "diff --git a/A b/A\nindex 3333333..4444444 100644\n@@ -10 +10,2 @@\n context\n+added line\n")
        events += await fixture.poll(monitor)
        #expect(events.count == 1)
        let rebaseContext = try #require(events.last?.context)
        #expect(events.last?.reviewUpdateReasons == [.headChangedSameDiff])
        #expect(rebaseContext.contains(reviewed) && rebaseContext.contains("integration risks"))
        #expect(events.last?.reviewCheck?.paths == ["A"])
        #expect(events.last?.reviewCheck?.reviewedHead == reviewed)
        #expect(!rebaseContext.contains("entire current MR diff"))

        // Real code changes are reviewed incrementally against the head the verdict covered.
        let changed = String(repeating: "c", count: 40)
        try fixture.write("request", mergeRequest(13, sha: changed, author: 2))
        try fixture.write("diff", "diff --git a/A b/A\n@@ -1 +1,3 @@\n context\n+added line\n+another line\n")
        events += await fixture.poll(monitor)
        #expect(events.count == 2)
        let incremental = try #require(events.last?.context)
        #expect(events.last?.reviewUpdateReasons == [.headChanged])
        #expect(incremental.contains("Incremental re-review") && incremental.contains(reviewed) && !incremental.contains("identical"))
        #expect(!incremental.contains("entire current MR diff"))
        #expect(events.last?.reviewCheck == nil)
    }

    @Test(arguments: [false, true])
    func cleanGitHubBaseMergeSkipsReviewOnlyWithStableEvidenceAcrossRestarts(_ baseMovesDuringRead: Bool) async throws {
        let github = InMemoryGitHub()
        defer { github.cleanup() }
        let suite = "GitHubReviewUpdate.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        github.pendingReview = nil
        let service = try await github.connect()
        let user = GitLabAuthenticatedUser(id: github.userID, username: github.login)
        let before = try await service.fetchMergeRequest(projectID: github.project, iid: github.iid, host: github.host)
        let run = AssistantAutomationRunner.Handoff(id: UUID(),
            key: .init(assistant: .codex, work: .init(host: github.host, projectID: github.project, iid: github.iid),
                username: user.username, workspace: "", access: .gitLabRead),
            title: "Review", prompt: "Review", createdAt: Date(), allowsPush: false,
            execution: .init(state: .succeeded), workflow: .review, expectedHeadSHA: github.head, accountUserID: user.id)
        defer { try? FileManager.default.removeItem(at: AssistantJobJournal.checkpointURL(for: run.id)) }
        let verdict = ReviewVerdict(version: 1, host: github.host, projectID: github.project, iid: github.iid,
            headSHA: github.head, verdict: .noObjections, discussionFingerprint: ReviewVerdict.fingerprint([]),
            username: user.username, userID: user.id, runID: run.id, semanticContextFingerprint: before.semanticContextFingerprint)
        try await AssistantJobJournal.save(.init(result: .init(status: .succeeded, summary: "Reviewed"), output: ""),
            for: run, reviewVerdict: verdict, reviewTarget: ReviewTargetBinding(before))
        let reviewedTarget = try #require(AssistantJobJournal.reviewTarget(for: run))
        try ReviewVerdictStore.saveAuthenticatedVerdict(verdict, in: github.directory)
        github.additionalEndpoint = { [unowned github] endpoint, args, _ in
            guard endpoint == "repos/org/example/pulls/13", args.contains("Accept: application/vnd.github.diff") else {
                throw InMemoryGitHub.Failure.unexpected
            }
            if baseMovesDuringRead, github.head != verdict.headSHA { github.base = String(repeating: "e", count: 40) }
            return Data("diff --git a/A b/A\n--- a/A\n+++ b/A\n@@ -1 +1,2 @@\n context\n+added\n".utf8)
        }
        func poll() async -> [MergeWorkflowEvent] {
            let monitor = MergeWorkflowMonitor(defaults: defaults, verdictDirectory: github.directory)
            var events: [MergeWorkflowEvent] = []
            await monitor.poll(glab: service, host: github.host, user: user, authored: [], enabled: [.reviewUpdate],
                reviewSLA: 3600, reviewHistory: [run]) { events += $0; return true }
            return events
        }

        #expect(await poll().isEmpty)
        github.head = String(repeating: "c", count: 40)
        github.base = String(repeating: "d", count: 40)
        if baseMovesDuringRead {
            // The diff read crossed two versions. Wait for a coherent observation
            // before consuming this source head, even across a restart.
            #expect(await poll().isEmpty)
        }
        let events = await poll()
        let event = try #require(events.first)
        #expect(events.count == 1)
        #expect(event.reviewUpdateReasons == [.noRelevantChanges])
        #expect(!event.context.contains("entire current MR diff"))
        #expect(event.reviewCheck == nil)
        #expect(event.context.contains(verdict.headSHA) && event.context.contains(github.head))
        #expect(!AutomaticApprovalGate.permits(event.mergeRequest, head: github.head, reviewed: reviewedTarget))
        #expect(await poll().isEmpty)
        #expect(github.operations.isEmpty)
    }

    @Test func timelineOnlyQuotesTheObservedCommentRevisionWhileTheAgentIsRunning() throws {
        let head = String(repeating: "a", count: 40)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequest(13, sha: head).utf8))
        func discussions(_ text: String) throws -> [GitLabMergeRequestDiscussion] {
            try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(text.utf8))
        }
        let original = try discussions(#"[{"notes":[{"id":10,"author":{"id":1},"body":"Question","resolved":true},{"id":11,"author":{"id":2},"body":"Earlier"}]}]"#)
        let reopened = #"[{"notes":[{"id":10,"author":{"id":1},"body":"Question","resolved":false},{"id":11,"author":{"id":2},"body":"Earlier"}]}]"#
        let active = MergeRequestDiffDigest.noteRevisions(GitLabMergeRequestDiscussion.activeForReview(original), excludingAuthor: 1)
        let other = ReviewTimelineContext.Comments.additionalRevisions(in: original, active: active)
        func changes(_ text: String) throws -> ReviewTimelineContext.Comments? {
            .init(discussions: try discussions(text), reviewerID: 1, active: active, additional: other)
        }
        #expect(try changes(reopened) == nil)
        let updated = """
        [{"notes":[{"id":10,"author":{"id":1},"body":"Question","resolved":false},
        {"id":11,"author":{"id":2,"name":"Max"},"body":"Correction"},
        {"id":12,"author":{"id":2,"name":"Max"},"body":"**Reply**"}]},
        {"notes":[{"id":13,"author":{"id":3},"body":"Unrelated"}]},
        {"notes":[{"id":14,"author":{"id":3},"body":"Another","resolvable":true}]},
        {"notes":[{"id":15,"system":true,"body":"Pushed"}]}]
        """
        let comments = try #require(try changes(updated))
        #expect(comments.summary == .sinceReview(added: 3, edited: 1))
        #expect(comments.samples.map(\.kind) == [.replyToYou, .newThread, .added])
        let timeline = ReviewTimelineContext(head: head, comparisonHead: nil, comments: comments)
        let beforeLaunch = updated.replacingOccurrences(of: "Another", with: "Later edit")
        let scope = try #require(ActiveReviewScope(request: request, approval: nil, timeline: timeline,
            discussions: try discussions(beforeLaunch)))
        #expect(scope.previews.map(\.id) == [12, 13])
        #expect(scope.previews.first?.author == "Max")
        #expect(scope.previews.first?.excerpt == "**Reply**")
        let duplicate = updated.replacingOccurrences(of: #""id":13"#, with: #""id":12"#)
        #expect(try changes(duplicate) == nil)
        let wrongHead = ReviewTimelineContext(head: "old", comparisonHead: nil, comments: comments)
        #expect(try ActiveReviewScope(request: request, approval: nil, timeline: wrongHead,
            discussions: discussions(updated))?.previews.isEmpty == true)
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: head))
        defer { fixture.cleanUp() }
        let settings = SettingsManager(defaults: fixture.defaults)
        let jobID = UUID()
        let activity = settings.assistantProcessActivity(for: jobID, review: scope)
        activity(.now)
        #expect(settings.activeReviewScopes[jobID] == scope)
        activity(nil)
        #expect(settings.activeReviewScopes.isEmpty)
    }

    @Test(arguments: ["reply-only", "rebase", "code-change"])
    func reviewUpdateRecordsAnAuthorReplyAlongsideAnyHeadChange(_ update: String) async throws {
        let head = String(repeating: "a", count: 40)
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: head, author: 2))
        defer { fixture.cleanUp() }
        let original = fixture.reviewedThreads.replacingOccurrences(of: #""resolved":true"#, with: #""resolved":false"#)
        try fixture.write("threads", original)
        try fixture.recordVerdict(threads: original)
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        var events: [MergeWorkflowEvent] = []
        events += await fixture.poll(monitor)
        #expect(events.isEmpty)

        let changed = String(original.dropLast(3)) + #",{"id":102,"author":{"id":2},"system":false,"body":"I added a test"}]}]"#
        try fixture.write("threads", changed)
        if update != "reply-only" {
            try fixture.write("request", mergeRequest(13, sha: String(repeating: "b", count: 40), author: 2))
        }
        if update == "code-change" {
            try fixture.write("diff", "diff --git a/A b/A\n@@ -1 +1,2 @@\n context\n+new code\n")
        }
        events += await fixture.poll(monitor)
        let event = try #require(events.first)
        #expect(events.count == 1)
        #expect(event.noteIDs == [102])
        let timeline = try #require(event.reviewTimeline)
        #expect(timeline.head == event.mergeRequest.sha)
        #expect(timeline.comparisonHead == (update == "reply-only" ? nil : head))
        let comments = try #require(timeline.comments)
        #expect(comments.summary == .sinceReview(added: 1, edited: 0))
        #expect(comments.samples.map(\.id) == [102])
        #expect(comments.samples.first?.kind == .replyToYou)
        let stored = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        #expect(!stored.contains("I added a test"))
        let reasons: [ReviewLaunchReason] = switch update {
        case "rebase": [.headChangedSameDiff, .authorReplied]
        case "code-change": [.headChanged, .authorReplied]
        default: [.authorReplied]
        }
        #expect(event.reviewUpdateReasons == reasons)
        #expect(event.reviewCheck == nil)
        #expect(event.context.contains("Do not review unchanged code again") == (update != "code-change"))
        #expect(!event.context.contains("entire current MR diff"))
        #expect(event.context.contains("only what changed") == (update == "code-change"))
    }

    @Test(arguments: ["new-note", "edited-note", "title", "description", "retarget", "resolution"], [false, true])
    func skippingACleanRebaseDoesNotConsumeLaterEvents(_ change: String, returningToSkippedHead: Bool) async throws {
        let reviewed = String(repeating: "a", count: 40)
        let head = String(repeating: "b", count: 40)
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: reviewed, author: 2))
        defer { fixture.cleanUp() }
        try fixture.recordVerdict(threads: fixture.liveThreads)
        func poll() async -> [MergeWorkflowEvent] {
            let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
            return await fixture.poll(monitor)
        }

        #expect(await poll().isEmpty)
        let rebased = mergeRequest(13, sha: head, author: 2)
        try fixture.write("request", rebased)
        let replay = try #require(await poll().first)
        #expect(replay.reviewUpdateReasons == [.noRelevantChanges])
        #expect(replay.reviewCheck == nil)
        #expect(await poll().isEmpty)

        if returningToSkippedHead {
            try fixture.write("request", mergeRequest(13, sha: reviewed, author: 2))
            #expect(await poll().isEmpty)
            try fixture.write("request", rebased)
            #expect(await poll().isEmpty)
        }

        let expected: ReviewLaunchReason
        switch change {
        case "description":
            try fixture.write("request", rebased.replacingOccurrences(of: #""title":"Sample""#,
                with: #""title":"Sample","description":"New requirement""#))
            expected = .metadataChanged
        case "title":
            try fixture.write("request", rebased.replacingOccurrences(of: "Sample", with: "New acceptance criteria"))
            expected = .metadataChanged
        case "retarget":
            try fixture.write("request", mergeRequest(13, sha: head, author: 2, target: "release"))
            expected = .targetChanged
        case "resolution":
            try fixture.write("threads", fixture.liveThreads.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
            #expect(await poll().isEmpty)
            return
        case "edited-note":
            try fixture.write("threads", fixture.liveThreads.replacingOccurrences(of: "Other reviewer's condition", with: "New detail"))
            expected = .discussionsChanged
        default:
            try fixture.write("threads", String(fixture.liveThreads.dropLast()) + #",{"id":"other","notes":[{"id":999,"system":false,"author":{"id":3},"body":"New detail"}]}]"#)
            expected = .discussionsChanged
        }
        let events = await poll()
        let event = try #require(events.first)
        #expect(events.count == 1)
        #expect(event.reviewUpdateReasons == [expected])
        #expect(event.identity != replay.identity)
        #expect(event.reviewCheck == nil)
        if expected == .discussionsChanged {
            #expect(event.context.contains("Do not review unchanged code again"))
        }
        #expect(await poll().isEmpty)
    }

    @Test func aFreshReviewAfterRetargetingReplacesTheOldPatchEvenAtTheSameSHA() async throws {
        let reviewed = String(repeating: "a", count: 40)
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: reviewed, author: 2))
        defer { fixture.cleanUp() }
        try fixture.recordVerdict(threads: fixture.liveThreads)
        func poll() async -> [MergeWorkflowEvent] {
            let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
            return await fixture.poll(monitor)
        }
        #expect(await poll().isEmpty)
        try fixture.write("request", mergeRequest(13, sha: reviewed, author: 2, target: "release"))
        try fixture.write("diff", "diff --git a/B b/B\n@@ -0,0 +1 @@\n+release()\n")
        #expect(await poll().first?.reviewUpdateReasons == [.targetChanged])
        #expect(await poll().isEmpty)
        try fixture.recordVerdict(threads: fixture.liveThreads, runID: UUID())
        #expect(await poll().isEmpty)
        try fixture.write("request", mergeRequest(13, sha: String(repeating: "b", count: 40), author: 2, target: "release"))
        #expect(await poll().first?.reviewUpdateReasons == [.noRelevantChanges])
    }

    @Test(arguments: ["retarget", "metadata", "discussion"])
    func independentChangesAreReviewedEvenAlongsideTheSamePatch(_ change: String) async throws {
        let reviewed = String(repeating: "a", count: 40)
        let head = String(repeating: "b", count: 40)
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: reviewed, author: 2))
        defer { fixture.cleanUp() }
        try fixture.recordVerdict(threads: fixture.liveThreads)
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        var events: [MergeWorkflowEvent] = []
        events += await fixture.poll(monitor)

        let target = change == "retarget" ? "release" : "parent"
        let request = mergeRequest(13, sha: head, author: 2, target: target)
        try fixture.write("request", change == "metadata"
            ? request.replacingOccurrences(of: "Sample", with: "New requirements") : request)
        if change == "discussion" {
            try fixture.write("threads", fixture.liveThreads.replacingOccurrences(of: "Other reviewer's condition", with: "New question"))
        }
        events += await fixture.poll(monitor)
        let event = try #require(events.first)
        let reason: ReviewLaunchReason = change == "retarget" ? .targetChanged :
            change == "metadata" ? .metadataChanged : .discussionsChanged
        #expect(event.reviewUpdateReasons?.contains(reason) == true)
        #expect(event.reviewCheck == nil)
        #expect(event.context.contains("Review the entire current diff") == (change == "retarget"))
        #expect(event.context.contains("Assess only these notes") == (change == "discussion"))
    }

    @Test(arguments: ["verified", "missing", "other-owner"])
    func authorReplyNeedsNoSecondReviewOnlyAfterVerifiedCompletion(_ scenario: String) async throws {
        let verified = scenario == "verified"
        let suite = "AlreadyReviewedReply.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let head = String(repeating: "a", count: 40)
        let request = mergeRequest(13, sha: head, author: 2)
            .replacingOccurrences(of: #""draft":false"#, with: #""draft":false,"diff_refs":{"head_sha":"\#(head)","base_sha":"base"}"#)
        let current = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(request.utf8))
        let root = #"{"id":100,"author":{"id":1},"system":false,"body":"Please check the fallback","resolvable":true,"resolved":false}"#
        let reply = #"{"id":101,"author":{"id":2},"system":false,"body":"Added a regression test"}"#
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.write("threads", #"[{"id":"mine","notes":[\#(root)]}]"#)
        gitlab.handler = { call in
            #expect(call.method == "GET")
            switch call.endpoint {
            case let path where path.contains("reviewer_id=1"): return InMemoryGitLab.output("[\(request)]")
            case let path where path.contains("/reviewers?"): return InMemoryGitLab.output(#"[{"user":{"id":1},"state":"reviewed"}]"#)
            case let path where path.contains("/discussions?"): return try gitlab.response("threads")
            case let path where path.contains("/draft_notes?"): return InMemoryGitLab.output("[]")
            case "/projects/7/merge_requests/13/approvals": return InMemoryGitLab.output(#"{"approved_by":[]}"#)
            case "/projects/7/merge_requests/13/raw_diffs": return InMemoryGitLab.output("diff --git a/A b/A\n+change\n")
            case "/projects/7/merge_requests/13": return InMemoryGitLab.output(request)
            default: return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: host, username: user.username)
        var events: [MergeWorkflowEvent] = []
        func poll(_ history: [AssistantAutomationRunner.Handoff]) async {
            let monitor = MergeWorkflowMonitor(defaults: defaults, verdictDirectory: directory)
            await monitor.poll(glab: glab, host: host, user: user, authored: [], enabled: [.reviewUpdate],
                reviewSLA: 3_600, reviewHistory: history) { events += $0; return true }
        }
        await poll([])
        #expect(events.isEmpty)

        // The author responds and a separate review sees their reply before the next refresh.
        gitlab.write("threads", #"[{"id":"mine","notes":[\#(root),\#(reply)]}]"#)
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("threads"))
        let run = AssistantAutomationRunner.Handoff(id: UUID(),
            key: .init(assistant: .codex, work: .init(host: host, projectID: 7, iid: 13),
                       username: user.username, workspace: "", access: .gitLabRead),
            title: "Review", prompt: "Review", createdAt: Date(), allowsPush: false,
            execution: .init(state: .succeeded), workflow: .review, manual: true, expectedHeadSHA: head,
            accountUserID: scenario == "other-owner" ? 9 : user.id)
        defer { try? FileManager.default.removeItem(at: AssistantJobJournal.checkpointURL(for: run.id)) }
        let verdict = ReviewVerdict(version: 1, host: host, projectID: 7, iid: 13, headSHA: head,
            verdict: .noObjections, discussionFingerprint: ReviewVerdict.fingerprint(threads),
            username: user.username, userID: user.id, runID: run.id, semanticContextFingerprint: current.semanticContextFingerprint)
        try ReviewVerdictStore.saveAuthenticatedVerdict(verdict, in: directory)
        if scenario != "missing" {
            try await AssistantJobJournal.save(.init(result: .init(status: .succeeded, summary: "Reviewed"), output: ""),
                for: run, reviewVerdict: verdict, reviewTarget: ReviewTargetBinding(current))
        }
        #expect((AssistantJobJournal.reviewVerdict(for: run) != nil) == verified)
        await poll([run])
        await poll([run])
        #expect(events.flatMap(\.noteIDs) == (verified ? [] : [101]))

        // Later feedback still requires exactly one new pass.
        gitlab.write("threads", #"[{"id":"mine","notes":[\#(root),\#(reply),{"id":102,"author":{"id":2},"system":false,"body":"What about this edge case?"}]}]"#)
        await poll([run])
        await poll([run])
        #expect(events.flatMap(\.noteIDs) == (verified ? [102] : [101, 102]))
    }

    @Test(arguments: [false, true])
    func noFindingsReviewSchedulesNextPushEvenWhenGitLabShowsUnreviewed(_ legacyCheckpoint: Bool) async throws {
        let suite = "NoFindingsReview.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let reviewed = String(repeating: "a", count: 40)
        let pushed = String(repeating: "b", count: 40)
        let threads = #"[{"id":"other","notes":[{"id":200,"author":{"id":3},"system":false,"body":"Other reviewer's condition","resolvable":true,"resolved":false}]}]"#
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(threads.utf8))
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequest(13, sha: reviewed, author: 2).utf8))
        let verdict = ReviewVerdict(version: 1, host: host, projectID: 7, iid: 13, headSHA: reviewed, verdict: .noObjections,
            discussionFingerprint: ReviewVerdict.fingerprint(discussions), username: user.username, userID: user.id,
            semanticContextFingerprint: request.semanticContextFingerprint)
        let verdictFile = ReviewVerdictStore.fileURL(host: host, projectID: 7, iid: 13, in: directory)
        try FileManager.default.createDirectory(at: verdictFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(verdict).write(to: verdictFile)

        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.write("request", mergeRequest(13, sha: reviewed, author: 2))
        gitlab.handler = { call in
            #expect(call.method == "GET")
            switch call.endpoint {
            case let path where path.contains("reviewer_id=1"):
                return InMemoryGitLab.output("[\(gitlab.text("request"))]")
            case "/projects/7/merge_requests/13/approvals":
                return InMemoryGitLab.output(#"{"approved_by":[]}"#)
            case let path where path.contains("/reviewers?"):
                return InMemoryGitLab.output(#"[{"user":{"id":1},"state":"unreviewed"}]"#)
            case let path where path.contains("/discussions?"):
                return InMemoryGitLab.output(threads)
            case "/projects/7/merge_requests/13":
                return try gitlab.response("request")
            case "/projects/7/merge_requests/13/raw_diffs":
                return InMemoryGitLab.output("diff --git a/A b/A\n@@ -1 +1,2 @@\n context\n+added line\n")
            default:
                return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: host, username: user.username)
        var events: [MergeWorkflowEvent] = []
        func pollAfterRestart() async {
            let monitor = MergeWorkflowMonitor(defaults: defaults, verdictDirectory: directory)
            await monitor.poll(glab: glab, host: host, user: user, authored: [], enabled: [.reviewUpdate], reviewSLA: 3_600) {
                events += $0
                return true
            }
        }

        if legacyCheckpoint {
            // Older installations persisted the verified head without recording that a review ran.
            let baseline = """
            [{"host":"\(host)","userID":1},{"authored":{},"reviews":{"7!13":{
            "head":"\(reviewed)","hasReviewed":false,"reportedHeads":["\(reviewed)"],"seenAuthorReplies":[],
            "reviewedHead":"\(reviewed)"}}}]
            """
            defaults.set(Data(baseline.utf8), forKey: "automation.mergeWorkflowBaselines.v1")
        } else {
            await pollAfterRestart()
            #expect(events.isEmpty)
        }

        gitlab.write("request", mergeRequest(13, sha: pushed, author: 2))
        await pollAfterRestart()
        await pollAfterRestart()

        let event = try #require(events.first)
        #expect(events.count == 1)
        #expect(event.kind == .reviewUpdate)
        #expect(event.mergeRequest.sha == pushed)
        #expect(event.context.contains(reviewed))
    }

    @Test(arguments: ["push-before-poll", "first-observation", "completion-observed-later", "approval-reset", "legacy", "unsigned", "diagnosis",
                      "external-push", "external-push-first", "unknown-push"])
    func completedNoFindingsReviewSchedulesPushBeforeMonitorObservesReviewedHead(_ scenario: String) async throws {
        let suite = "UnobservedReviewCompletion.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let reviewed = String(repeating: "a", count: 40)
        let pushed = String(repeating: "b", count: 40)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.write("request", mergeRequest(13, sha: reviewed, author: 2))
        if scenario == "approval-reset" { gitlab.write("approved") }
        gitlab.handler = { call in
            #expect(call.method == "GET")
            switch call.endpoint {
            case let path where path.contains("reviewer_id=1"):
                return InMemoryGitLab.output("[\(gitlab.text("request"))]")
            case "/projects/7/merge_requests/13/approvals":
                return InMemoryGitLab.output(gitlab.has("approved")
                    ? #"{"approved_by":[{"user":{"id":1}}]}"# : #"{"approved_by":[]}"#)
            case let path where path.contains("/reviewers?"):
                return InMemoryGitLab.output(#"[{"user":{"id":1},"state":"unreviewed"}]"#)
            case let path where path.contains("/discussions?"):
                return InMemoryGitLab.output("[]")
            default:
                return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: host, username: user.username)
        func pollAfterRestart() async -> [MergeWorkflowEvent] {
            let monitor = MergeWorkflowMonitor(defaults: defaults, verdictDirectory: directory)
            var events: [MergeWorkflowEvent] = []
            await monitor.poll(glab: glab, host: host, user: user, authored: [], enabled: [.reviewUpdate],
                reviewSLA: 3_600, reviewHistory: SettingsManager(defaults: defaults).assistantHandoffs) {
                events += $0
                return true
            }
            return events
        }

        if scenario != "first-observation", scenario != "external-push-first" {
            #expect(await pollAfterRestart().isEmpty)
        }

        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 7, iid: 13)
        let externalPush = scenario.hasPrefix("external-push")
        let movedDuringReview = externalPush || scenario == "unknown-push"
        var execution = AssistantJobExecution(state: movedDuringReview ? .failed : .succeeded)
        if movedDuringReview {
            execution.sourceHeadChange = .init(previousSHA: reviewed, currentSHA: pushed, previousObservation: .now,
                currentObservation: .now, accountID: user.id, pushActorID: externalPush ? 2 : nil)
            execution.remoteEffects = externalPush ? nil : [.sourceHead]
        }
        let run = AssistantAutomationRunner.Handoff(id: UUID(),
            key: .init(assistant: .codex, work: work, username: user.username, workspace: "", access: .gitLabRead),
            title: "Completed review", prompt: "Review", createdAt: Date(), allowsPush: false,
            execution: execution, workflow: .review, manual: false, expectedHeadSHA: reviewed,
            taskIntent: scenario == "diagnosis" ? .pipelineDiagnosis : .review())
        defer { try? FileManager.default.removeItem(at: AssistantJobJournal.checkpointURL(for: run.id)) }
        let prior = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequest(13, sha: reviewed, author: 2).utf8))
        let verdict = ReviewVerdict(version: 1, host: host, projectID: work.projectID, iid: work.iid, headSHA: reviewed,
            verdict: .noObjections, discussionFingerprint: ReviewVerdict.fingerprint([]),
            username: user.username, userID: user.id, runID: run.id,
            semanticContextFingerprint: scenario == "legacy" ? nil : prior.semanticContextFingerprint)
        let file = ReviewVerdictStore.fileURL(host: host, projectID: work.projectID, iid: work.iid, in: directory)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !movedDuringReview { try JSONEncoder().encode(verdict).write(to: file) }
        if !movedDuringReview, scenario != "unsigned" {
            try await AssistantJobJournal.save(.init(result: .init(status: .succeeded, summary: "Reviewed"), output: ""),
                for: run, reviewVerdict: verdict)
        }

        // No poll sees the completed review at the head it covered.
        gitlab.remove("approved")
        gitlab.write("request", mergeRequest(13, sha: pushed, author: 2))
        if scenario == "completion-observed-later" {
            #expect(await pollAfterRestart().isEmpty)
        }

        settings.assistantHandoffs = [run]
        settings.save()
        let events = await pollAfterRestart()
        if scenario == "unsigned" || scenario == "diagnosis" || scenario == "unknown-push" {
            #expect(events.isEmpty)
        } else {
            #expect(events.count == 1)
            let event = try #require(events.first)
            #expect(event.kind == .reviewUpdate)
            #expect(event.mergeRequest.sha == pushed)
            #expect(event.reviewUpdateReasons == (externalPush ? [.pushedDuringReview] : [.headChanged]))
            #expect((event.reviewCheck != nil) == (!externalPush && scenario != "legacy"))
            #expect(event.context.contains(externalPush
                ? "Another GitLab account pushed during the previous review"
                : "earlier review covered head \(reviewed)"))
            if externalPush { #expect(!event.context.contains("Incremental re-review")) }
        }
        #expect(await pollAfterRestart().isEmpty)
    }

    @Test(arguments: ["baseline", "candidate", "legacy", "empty", "retarget", "stale-diff-refs"])
    func reReviewRequiresDiffEvidenceForTheComparedHeads(_ wrongDiff: String) async throws {
        let suite = "ReviewDiffHeadRace.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let reviewed = String(repeating: "a", count: 40)
        let changed = String(repeating: "b", count: 40)
        let later = String(repeating: "c", count: 40)
        let reviewedDiff = "diff --git a/A b/A\n@@ -1 +1,2 @@\n context\n+reviewed\n"
        let changedDiff = reviewedDiff.replacingOccurrences(of: "+reviewed", with: "+new code")
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.write("head", reviewed)
        if wrongDiff == "baseline" { gitlab.write("advance-during-diff", changed) }
        gitlab.handler = { call in
            #expect(call.method == "GET")
            switch call.endpoint {
            case let path where path.starts(with: "/merge_requests?"):
                let target = gitlab.has("moved-target") ? "release" : "parent"
                return InMemoryGitLab.output("[\(mergeRequest(13, sha: gitlab.text("head"), author: 2, target: target))]")
            case "/projects/7/merge_requests/13":
                if wrongDiff == "retarget", gitlab.text("head") == changed {
                    gitlab.write("moved-target")
                    return InMemoryGitLab.output(mergeRequest(13, sha: changed, author: 2, target: "release"))
                }
                if wrongDiff == "stale-diff-refs", gitlab.text("head") == changed {
                    let stale = mergeRequest(13, sha: changed, author: 2).replacingOccurrences(of: #""draft":false"#,
                        with: #""draft":false,"diff_refs":{"head_sha":"\#(reviewed)","base_sha":"base"}"#)
                    return InMemoryGitLab.output(stale)
                }
                return InMemoryGitLab.output(mergeRequest(13, sha: gitlab.text("head"), author: 2))
            case "/projects/7/merge_requests/13/raw_diffs":
                if wrongDiff == "empty" { return InMemoryGitLab.output("") }
                if ["retarget", "stale-diff-refs"].contains(wrongDiff) { return InMemoryGitLab.output(reviewedDiff) }
                if gitlab.has("advance-during-diff") {
                    gitlab.write("head", gitlab.text("advance-during-diff"))
                    gitlab.remove("advance-during-diff")
                }
                return InMemoryGitLab.output(gitlab.text("head") == changed ? changedDiff : reviewedDiff)
            case "/projects/7/merge_requests/13/approvals":
                return InMemoryGitLab.output(#"{"approved_by":[]}"#)
            case let path where path.contains("/reviewers?"):
                return InMemoryGitLab.output(#"[{"user":{"id":1},"state":"reviewed"}]"#)
            case let path where path.contains("/discussions?"):
                return InMemoryGitLab.output("[]")
            default: return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: host, username: user.username)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequest(13, sha: reviewed, author: 2).utf8))
        let verdict = ReviewVerdict(version: 1, host: host, projectID: 7, iid: 13, headSHA: reviewed, verdict: .noObjections,
            discussionFingerprint: ReviewVerdict.fingerprint([]), username: user.username, userID: user.id,
            semanticContextFingerprint: request.semanticContextFingerprint)
        let verdictFile = ReviewVerdictStore.fileURL(host: host, projectID: 7, iid: 13, in: directory)
        try FileManager.default.createDirectory(at: verdictFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(verdict).write(to: verdictFile)
        func poll() async -> [MergeWorkflowEvent] {
            var events: [MergeWorkflowEvent] = []
            let restored = MergeWorkflowMonitor(defaults: defaults, verdictDirectory: directory)
            await restored.poll(glab: glab, host: host, user: user, authored: [], enabled: [.reviewUpdate], reviewSLA: 3600) {
                events += $0
                return true
            }
            return events
        }
        if wrongDiff == "legacy" {
            let unboundDigest = MergeRequestDiffDigest.normalized(changedDiff)
            let baseline = """
            [{"host":"\(host)","userID":1},{"authored":{},"reviews":{"7!13":{
            "head":"\(reviewed)","hasReviewed":true,"reportedHeads":["\(reviewed)"],"seenAuthorReplies":[],
            "reviewedHead":"\(reviewed)","reviewedDiffDigest":"\(unboundDigest)"}}}]
            """
            defaults.set(Data(baseline.utf8), forKey: "automation.mergeWorkflowBaselines.v1")
        } else {
            let first = await poll()
            #expect(first.isEmpty)
        }
        gitlab.write("head", changed)
        if wrongDiff == "candidate" { gitlab.write("advance-during-diff", later) }

        if wrongDiff == "candidate" || wrongDiff == "retarget" {
            #expect(await poll().isEmpty)
            let current = try #require(await poll().first)
            #expect(current.mergeRequest.sha == (wrongDiff == "candidate" ? later : changed))
            #expect(current.reviewUpdateReasons?.contains(wrongDiff == "candidate" ? .noRelevantChanges : .targetChanged) == true)
            #expect(current.reviewCheck == nil)
            #expect(await poll().isEmpty)
            return
        }
        let event = try #require(await poll().first)
        #expect(event.mergeRequest.sha == changed)
        #expect(event.reviewUpdateReasons == [.headChanged])
        #expect(event.context.contains("Incremental re-review"))
        #expect(!event.context.contains("Do not review the code again"))
        #expect(event.reviewCheck?.reviewedHead == reviewed)
    }

    @Test(arguments: ["observed", "unobserved", "covered"])
    func returningToAPreviousHeadSchedulesOnlyAnUncoveredReview(_ priorReview: String) async throws {
        let suite = "ReviewHeadReturn.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let original = String(repeating: "a", count: 40)
        let pushed = String(repeating: "b", count: 40)
        let beforeOriginal = String(repeating: "c", count: 40)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.write("head", beforeOriginal)
        gitlab.handler = { call in
            switch call.endpoint {
            case let path where path.starts(with: "/merge_requests?"):
                return InMemoryGitLab.output("[\(mergeRequest(13, sha: gitlab.text("head"), author: 2))]")
            case "/projects/7/merge_requests/13":
                return InMemoryGitLab.output(mergeRequest(13, sha: gitlab.text("head"), author: 2))
            case "/projects/7/merge_requests/13/raw_diffs":
                return InMemoryGitLab.output("diff --git a/A b/A\n@@ -1 +1,2 @@\n context\n+\(gitlab.text("head"))\n")
            case "/projects/7/merge_requests/13/approvals":
                return InMemoryGitLab.output(#"{"approved_by":[]}"#)
            case let path where path.contains("/reviewers?"):
                return InMemoryGitLab.output(#"[{"user":{"id":1},"state":"reviewed"}]"#)
            case let path where path.contains("/discussions?"):
                return InMemoryGitLab.output("[]")
            default:
                return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: host, username: user.username)
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        settings.automation.workflowRules[.reviewUpdate].mode = .preview
        settings.save()

        func recordVerdict(at head: String) throws {
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(mergeRequest(13, sha: head, author: 2).utf8))
            let receipt = ReviewVerdict(version: 1, host: host, projectID: 7, iid: 13, headSHA: head,
                verdict: .noObjections, discussionFingerprint: ReviewVerdict.fingerprint([]), username: user.username,
                userID: user.id, runID: UUID(), semanticContextFingerprint: request.semanticContextFingerprint)
            let file = ReviewVerdictStore.fileURL(host: host, projectID: 7, iid: 13, in: directory)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(receipt).write(to: file)
        }
        @MainActor func poll() async -> [MergeWorkflowEvent] {
            let settings = SettingsManager(defaults: defaults)
            let automation = MergeWorkflowAutomation(settings: settings, glab: glab)
            let monitor = MergeWorkflowMonitor(defaults: defaults, verdictDirectory: directory)
            var events: [MergeWorkflowEvent] = []
            await monitor.poll(glab: glab, host: host, user: user, authored: [], enabled: [.reviewUpdate], reviewSLA: 3_600) {
                events += $0
                return automation.admit($0, host: host, user: user)
            }
            return events
        }

        try recordVerdict(at: beforeOriginal)
        #expect(await poll().isEmpty)
        gitlab.write("head", original)
        let originalEvent = try #require(await poll().first)
        try recordVerdict(at: original)
        #expect(await poll().isEmpty)
        gitlab.write("head", pushed)
        #expect(await poll().map(\.mergeRequest.sha) == [pushed])
        try recordVerdict(at: pushed)
        if priorReview != "unobserved" { #expect(await poll().isEmpty) }

        gitlab.write("head", original)
        if priorReview == "covered" { try recordVerdict(at: original) }
        let returning = await poll()
        if priorReview == "covered" {
            #expect(returning.isEmpty)
        } else {
            try #require(returning.count == 1)
            #expect(returning[0].mergeRequest.sha == original)
            #expect(returning[0].identity != originalEvent.identity)
            #expect(returning[0].context.contains(pushed))
            let admitted = SettingsManager(defaults: defaults).workflowActivity
            #expect(admitted.filter { $0.event.mergeRequest.sha == original }.count == 2)
            #expect(admitted.contains { $0.id == returning[0].identity })
        }
        #expect(await poll().isEmpty)
    }

    @Test func discussionOnlyReReviewNamesOnlyTheChangedNotes() async throws {
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: String(repeating: "a", count: 40), author: 2))
        defer { fixture.cleanUp() }
        try fixture.recordVerdict(threads: fixture.liveThreads)
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        var events: [MergeWorkflowEvent] = []
        events += await fixture.poll(monitor)
        #expect(events.isEmpty)
        try fixture.write("threads", fixture.liveThreads.replacingOccurrences(of: "Other reviewer's condition", with: "Additional requirement"))
        events += await fixture.poll(monitor)
        #expect(events.count == 1)
        let context = try #require(events.last?.context)
        #expect(context.contains("new or edited since your review: 200."))
        #expect(context.contains("Do not review unchanged code again") && !context.contains("Recheck all current discussions"))
    }

    @Test(arguments: ["our-open-thread", "pending-draft"])
    func freshnessReviewWaitsForOurResolvedFindingsAndNoDrafts(_ blocker: String) async throws {
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: String(repeating: "a", count: 40), author: 2))
        defer { fixture.cleanUp() }
        if blocker == "our-open-thread" {
            try fixture.write("threads", fixture.liveThreads.replacingOccurrences(of: "\"resolved\":true", with: "\"resolved\":false"))
        } else {
            try fixture.write("drafts", #"[{"id":301,"author_id":1,"note":"Private finding"}]"#)
        }
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        var events: [MergeWorkflowEvent] = []
        events += await fixture.poll(monitor)
        #expect(events.isEmpty)
        try fixture.write("threads", fixture.liveThreads)
        try fixture.write("drafts", "[]")
        events += await fixture.poll(monitor)
        #expect(events.count == 1)
    }

    @Test(arguments: [false, true])
    func onlyNewActiveFeedbackTriggersReviewWhileOurFindingIsOpen(_ resolved: Bool) async throws {
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: String(repeating: "a", count: 40), author: 2))
        defer { fixture.cleanUp() }
        let before = fixture.liveThreads.replacingOccurrences(of: "safe fallback\",\"resolvable\":true,\"resolved\":true",
            with: "safe fallback\",\"resolvable\":true,\"resolved\":false")
        try fixture.write("threads", before)
        try fixture.recordVerdict(threads: before)
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        var events: [MergeWorkflowEvent] = []
        events += await fixture.poll(monitor)
        #expect(events.isEmpty)
        let after = String(before.dropLast()) + """
            ,{"id":"new","notes":[{"id":300,"author":{"id":3},"system":false,"body":"Check the timeout","resolvable":true,"resolved":\(resolved)}]}]
            """
        try fixture.write("threads", after)
        events += await fixture.poll(monitor)
        events += await fixture.poll(monitor)
        #expect(events.count == (resolved ? 0 : 1))
        if !resolved {
            #expect(events.first?.context.contains("new or edited since your review: 300.") == true)
        }
    }

    @Test func publishingKnownOwnDraftsDoesNotTriggerARedundantFreshnessReview() async throws {
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: String(repeating: "a", count: 40), author: 2))
        defer { fixture.cleanUp() }
        let body = "My published review summary"
        let live = String(fixture.reviewedThreads.dropLast())
            + #",{"id":"published","notes":[{"id":200,"author":{"id":1},"system":false,"body":"My published review summary"}]}]"#
        try fixture.write("threads", live)
        ReviewVerdictStore.rememberDrafts([.init(id: 301, authorID: 1, note: body, discussionID: nil, position: nil)],
            host: "gitlab.example.test", projectID: 7, iid: 13, in: fixture.verdictDirectory)
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        var events: [MergeWorkflowEvent] = []
        events += await fixture.poll(monitor)
        events += await fixture.poll(monitor)
        #expect(events.isEmpty)
    }

    @Test func freshReviewCoverageStartsANewDurableAttemptEpochWhenDiscussionBodiesCycle() async throws {
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: String(repeating: "a", count: 40), author: 2))
        defer { fixture.cleanUp() }
        let contextA = fixture.liveThreads.replacingOccurrences(of: "Other reviewer's condition", with: "Baseline condition")
        try fixture.recordVerdict(threads: contextA)
        var events: [MergeWorkflowEvent] = []
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        events += await fixture.poll(monitor)
        #expect(events.count == 1)

        try fixture.recordVerdict(threads: fixture.liveThreads)
        events += await fixture.poll(monitor)
        events += await fixture.poll(monitor)
        #expect(events.count == 1)
        try fixture.write("threads", contextA)
        events += await fixture.poll(monitor)
        #expect(events.count == 2)

        // A fresh manual review of A must permit a later A→B refresh, even though
        // head, note IDs, bodies and receipt fingerprint now repeat the first case.
        try fixture.recordVerdict(threads: contextA)
        events += await fixture.poll(monitor)
        events += await fixture.poll(monitor)
        let restarted = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        events += await fixture.poll(restarted)
        #expect(events.count == 2)
        try fixture.write("threads", fixture.liveThreads)
        events += await fixture.poll(restarted)
        #expect(events.count == 3)
        #expect(Set(events.map(\.identity)).count == 3)
        events += await fixture.poll(restarted)
        #expect(events.count == 3)
    }

    @Test func changedReviewReceiptsPermitDiscussionCyclesWithoutAnIntermediateCoveredPoll() async throws {
        let fixture = try FreshnessFixture(request: mergeRequest(13, sha: String(repeating: "a", count: 40), author: 2))
        defer { fixture.cleanUp() }
        let contextA = fixture.liveThreads.replacingOccurrences(of: "Other reviewer's condition", with: "Baseline condition")
        try fixture.recordVerdict(threads: contextA)
        let monitor = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        var events: [MergeWorkflowEvent] = []
        events += await fixture.poll(monitor)
        #expect(events.count == 1)

        // Each worker saves a fresh verdict, but the next discussion edit wins
        // the race before any poll can observe that verdict covering live text.
        try fixture.recordVerdict(threads: fixture.liveThreads)
        try fixture.write("threads", contextA)
        events += await fixture.poll(monitor)
        #expect(events.count == 2)
        try fixture.recordVerdict(threads: contextA)
        try fixture.write("threads", fixture.liveThreads)
        let restarted = MergeWorkflowMonitor(defaults: fixture.defaults, verdictDirectory: fixture.verdictDirectory)
        events += await fixture.poll(restarted)
        #expect(events.count == 3)
        #expect(Set(events.map(\.identity)).count == 3)
        events += await fixture.poll(restarted)
        #expect(events.count == 3)
    }

    @MainActor private final class FreshnessFixture {
        let directory: URL
        let defaults: UserDefaults
        let suite = "ReviewFreshness.\(UUID())"
        let gitlab = InMemoryGitLab()
        let glab: GlabService
        var verdictDirectory: URL { directory.appending(path: "verdicts") }
        let reviewedThreads = #"[{"id":"mine","notes":[{"id":100,"author":{"id":1},"system":false,"body":"Use a safe fallback","resolvable":true,"resolved":true},{"id":101,"author":{"id":2},"system":false,"body":"Fallback implemented"}]}]"#
        var liveThreads: String {
            String(reviewedThreads.dropLast()) + #",{"id":"other","notes":[{"id":200,"author":{"id":3},"system":false,"body":"Other reviewer's condition","resolvable":true,"resolved":false}]}]"#
        }

        init(request: String) throws {
            directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defaults = try #require(UserDefaults(suiteName: suite))
            glab = gitlab.service(host: "gitlab.example.test", username: "owner")
            try write("request", request)
            try write("threads", liveThreads)
            try write("drafts", "[]")
            try write("diff", "diff --git a/A b/A\nindex 1111111..2222222 100644\n@@ -1 +1,2 @@\n context\n+added line\n")
            try recordVerdict(threads: reviewedThreads)
            gitlab.handler = { [gitlab] call in
                #expect(call.method == "GET")
                switch call.endpoint {
                case let path where path.contains("reviewer_id=1"): return InMemoryGitLab.output("[\(gitlab.text("request"))]")
                case let path where path.contains("/reviewers?"): return InMemoryGitLab.output(#"[{"user":{"id":1},"state":"review_started"}]"#)
                case let path where path.contains("/discussions?"): return try gitlab.response("threads")
                case let path where path.contains("/draft_notes?"): return try gitlab.response("drafts")
                case "/projects/7/merge_requests/13/approvals": return InMemoryGitLab.output(#"{"approved_by":[]}"#)
                case "/projects/7/merge_requests/13/raw_diffs": return try gitlab.response("diff")
                case "/projects/7/merge_requests/13": return try gitlab.response("request")
                default: return try gitlab.unexpected(call)
                }
            }
        }

        func recordVerdict(threads: String, runID: UUID? = nil) throws {
            let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(threads.utf8))
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("request"))
            let verdict = ReviewVerdict(version: 1, host: "gitlab.example.test", projectID: 7, iid: 13,
                headSHA: String(repeating: "a", count: 40), verdict: .noObjections,
                discussionFingerprint: ReviewVerdict.fingerprint(discussions), username: "owner", userID: 1, runID: runID,
                semanticContextFingerprint: request.semanticContextFingerprint)
            let file = ReviewVerdictStore.fileURL(host: "gitlab.example.test", projectID: 7, iid: 13, in: verdictDirectory)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(verdict).write(to: file)
        }

        func poll(_ monitor: MergeWorkflowMonitor) async -> [MergeWorkflowEvent] {
            var events: [MergeWorkflowEvent] = []
            await monitor.poll(glab: glab, host: "gitlab.example.test", user: .init(id: 1, username: "owner"),
                authored: [], enabled: [.reviewUpdate], reviewSLA: 3600) {
                events += $0
                return true
            }
            return events
        }

        func write(_ name: String, _ content: String) throws { try content.store(in: gitlab, as: name) }
        func cleanUp() {
            gitlab.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test func renumbersStackFromTheBaseAndDropsPositionForTheLastMR() throws {
        let decoder = JSONDecoder()
        let base = try decoder.decode(GitLabMergeRequest.self, from: Data(mergeRequest(1, sha: "a", source: "base", target: "main").utf8))
        let middle = try decoder.decode(GitLabMergeRequest.self, from: Data(mergeRequest(2, sha: "b", source: "middle", target: "base").utf8))
        let leaf = try decoder.decode(GitLabMergeRequest.self, from: Data(mergeRequest(3, sha: "c", source: "leaf", target: "middle").utf8))
        let sibling = try decoder.decode(GitLabMergeRequest.self, from: Data(mergeRequest(4, sha: "d", source: "sibling", target: "base").utf8))
        #expect(MergeRequestStackSnapshot(requests: [leaf, base, sibling, middle], defaultBranch: "main").positions
            == [1: "1/3", 2: "2/3", 3: "3/3", 4: "2/2"])
        #expect(MergeRequestStackSnapshot(requests: [leaf, middle], defaultBranch: "main").positions
            == [2: "1/2", 3: "2/2"])
        #expect(MergeRequestStackSnapshot(requests: [leaf], defaultBranch: "main").positions.isEmpty)
        #expect(MergeRequestStackSnapshot.title("repo !3 (Own)", iid: 3, position: "2/2") == "repo !3 2/2 (Own)")
    }

    @Test func discoversNewEventsOnceAcrossPollsAndAppRestart() async throws {
        let suite = "MergeWorkflowMonitorTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let sha1 = String(repeating: "a", count: 40)
        let sha2 = String(repeating: "b", count: 40)
        let created = try #require(ISO8601DateFormatter().date(from: "2026-01-01T00:00:00Z"))
        let decoder = JSONDecoder()
        let selected = Set(MergeWorkflowTrigger.allCases)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: host, username: user.username)
        gitlab.handler = { call in
            #expect(call.method == "GET")
            switch call.endpoint {
            case let path where path.contains("reviewer_id=1"): return try gitlab.response("assigned")
            case let path where path.contains("/11/discussions?"): return try gitlab.response("discussions")
            case let path where path.contains("/11/reviewers?"): return try gitlab.response("waiting")
            case let path where path.contains("/13/reviewers?"): return try gitlab.response("reviewer")
            case let path where path.hasSuffix("/approvals"): return InMemoryGitLab.output(#"{"approved_by":[]}"#)
            case let path where path.contains("/pipelines/310/jobs?"): return try gitlab.response("jobs")
            case let path where path.contains("/merge_trains?"): return try gitlab.response("train")
            case "/projects/7/merge_requests/12": return try gitlab.response("parent")
            case "/projects/7/merge_requests/14": return try gitlab.response("release")
            case "/projects/7": return try gitlab.response("project")
            case let path where path.contains("/blocks?") || path.contains("/discussions?") || path.contains("/reviewers?"):
                return InMemoryGitLab.output("[]")
            default: return try gitlab.unexpected(call)
            }
        }

        let parentJSON = mergeRequest(12, sha: sha1, source: "parent", target: "main")
        let parent = try decoder.decode(GitLabMergeRequest.self, from: Data(parentJSON.utf8))
        let release = try decoder.decode(GitLabMergeRequest.self, from: Data(
            mergeRequest(14, sha: sha1, source: "main", target: "release").utf8
        ))
        let ordinary = try decoder.decode(GitLabMergeRequest.self, from: Data(
            mergeRequest(15, sha: sha1, source: "ordinary", target: "main").utf8
        ))
        gitlab.write("project", #"{"default_branch":"main"}"#)
        gitlab.write("assigned", "[\(mergeRequest(13, sha: sha1, author: 2))]")
        gitlab.write("reviewer", #"[{"user":{"id":1},"state":"reviewed","created_at":"2026-01-01T00:00:00Z"}]"#)
        gitlab.write("waiting", #"[{"user":{"id":3},"state":"unreviewed","created_at":"2026-01-01T00:00:00Z"}]"#)
        gitlab.write("discussions", #"[{"notes":[{"id":100,"author":{"id":3},"system":false,"resolvable":true,"resolved":false}]}]"#)
        gitlab.write("train", #"[{"merge_request":{"iid":11,"project_id":7}}]"#)

        let running = mergeRequest(11, sha: sha1, pipeline: "running")
        let child = try decoder.decode(GitLabMergeRequest.self, from: Data(running.utf8))
        let monitor = MergeWorkflowMonitor(defaults: defaults)
        var delivered: [MergeWorkflowEvent] = []
        await monitor.poll(glab: glab, host: host, user: user, authored: [child, parent, release, ordinary],
                           enabled: selected, reviewSLA: 7_200, now: created.addingTimeInterval(3_600)) {
            delivered += $0
            return true
        }
        #expect(delivered.isEmpty)

        gitlab.write("assigned", "[\(mergeRequest(13, sha: sha2, author: 2))]")
        gitlab.write("reviewer", #"[{"user":{"id":1},"state":"unreviewed","created_at":"2026-01-01T00:00:00Z"}]"#)
        gitlab.write("discussions", """
        [{"notes":[{"id":100,"author":{"id":3},"system":false,"resolvable":true,"resolved":false},
                   {"id":101,"author":{"id":3},"system":false,"resolvable":true,"resolved":false},
                   {"id":102,"author":{"id":1},"system":false,"resolvable":true,"resolved":false}]}]
        """)
        gitlab.write("train", "[]")
        gitlab.write("parent", mergeRequest(12, sha: sha1, source: "parent", target: "main", state: "merged"))
        gitlab.write("release", mergeRequest(14, sha: sha1, source: "main", target: "release", state: "merged"))
        gitlab.write("jobs", #"[{"id":42,"status":"failed","allow_failure":false,"failure_reason":"runner_system_failure"}]"#)
        let blocked = mergeRequest(11, sha: sha1, blocker: "requested_changes", pipeline: "failed")
        let updated = try decoder.decode(GitLabMergeRequest.self, from: Data(blocked.utf8))
        let now = created.addingTimeInterval(10_800)
        await monitor.poll(glab: glab, host: host, user: user, authored: [updated, ordinary],
                           enabled: selected, reviewSLA: 7_200, now: now) {
            delivered += $0
            return true
        }
        #expect(delivered.count == 6)
        #expect(Set(delivered.map(\.kind)) == selected)
        let failure = try #require(delivered.first { $0.kind == .pipelineFailure })
        #expect(failure.pipelineProjectID == 7)
        #expect(failure.pipelineID == 310)
        #expect(failure.jobID == 42)
        #expect(failure.isInfrastructureFailure)
        let discussion = try #require(delivered.first { $0.kind == .newDiscussion })
        #expect(discussion.noteIDs == [101])
        #expect(delivered.first { $0.kind == .reviewUpdate }?.mergeRequest.sha == sha2)

        let restarted = MergeWorkflowMonitor(defaults: defaults)
        delivered.removeAll()
        await restarted.poll(glab: glab, host: host, user: user, authored: [updated, ordinary],
                             enabled: selected, reviewSLA: 7_200, now: now) {
            delivered += $0
            return true
        }
        #expect(delivered.isEmpty)
    }

    private func mergeRequest(
        _ iid: Int,
        sha: String,
        author: Int = 1,
        source: String = "child",
        target: String = "parent",
        state: String = "opened",
        blocker: String = "mergeable",
        pipeline: String? = nil
    ) -> String {
        let head = pipeline.map { #"{"id":310,"project_id":7,"status":"\#($0)","sha":"\#(sha)"}"# } ?? "null"
        return """
        {"project_id":7,"iid":\(iid),"author":{"id":\(author),"username":"owner","name":"Owner"},
        "title":"Sample","web_url":"https://gitlab.example.test/group/repo/-/merge_requests/\(iid)","state":"\(state)",
        "draft":false,"sha":"\(sha)","source_project_id":7,"source_branch":"\(source)",
        "target_project_id":7,"target_branch":"\(target)","detailed_merge_status":"\(blocker)",
        "has_conflicts":false,"labels":[],"head_pipeline":\(head),"user":{"can_merge":true}}
        """
    }

    @Test(arguments: [true, false])
    func failedDetailReadPreservesUnassignedReviewCheckpoint(headChanged: Bool) async throws {
        let suite = "RetainedReviewDetailFailure.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let before = String(repeating: "a", count: 40)
        let after = headChanged ? String(repeating: "b", count: 40) : before
        let request = mergeRequest(13, sha: before, author: 2)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        gitlab.write("assigned", "[\(request)]")
        gitlab.write("threads", #"[{"id":"mine","notes":[{"id":100,"author":{"id":1},"system":false}]}]"#)
        gitlab.handler = { call in
            switch call.endpoint {
            case let path where path.contains("reviewer_id=1"):
                return try gitlab.response("assigned")
            case "/projects/7/merge_requests/13":
                if gitlab.has("detail-failure") {
                    return InMemoryGitLab.output(error: "503 Service Unavailable", code: 1)
                }
                return try gitlab.response("request")
            case "/projects/7/merge_requests/13/approvals":
                return InMemoryGitLab.output(#"{"approved_by":[]}"#)
            case let path where path.contains("/reviewers?"):
                return InMemoryGitLab.output("[]")
            case let path where path.contains("/discussions?"):
                return try gitlab.response("threads")
            default:
                return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: host, username: user.username)
        var events: [MergeWorkflowEvent] = []
        func poll(_ monitor: MergeWorkflowMonitor) async {
            await monitor.poll(glab: glab, host: host, user: user, authored: [],
                enabled: [.reviewUpdate], reviewSLA: 3_600) { events += $0; return true }
        }

        let monitor = MergeWorkflowMonitor(defaults: defaults)
        await poll(monitor)
        #expect(events.isEmpty)
        gitlab.write("assigned", "[]")
        gitlab.write("detail-failure")
        await poll(monitor)
        #expect(events.isEmpty)
        #expect(gitlab.requests.contains { $0.endpoint == "/projects/7/merge_requests/13" })

        gitlab.remove("detail-failure")
        gitlab.write("request", mergeRequest(13, sha: after, author: 2))
        gitlab.write("threads", #"[{"id":"mine","notes":[{"id":100,"author":{"id":1},"system":false},{"id":101,"author":{"id":2},"system":false}]}]"#)
        let restarted = MergeWorkflowMonitor(defaults: defaults)
        await poll(restarted)
        await poll(restarted)
        #expect(events.count == 1)
        #expect(events.first?.kind == .reviewUpdate)
        #expect(events.first?.mergeRequest.sha == after)
        #expect(events.first?.noteIDs == [101])
    }

    @Test(arguments: [true, false]) func authorRepliesTriggerReReviewWithoutANewCommitAndSurviveRestart(assigned: Bool) async throws {
        let suite = "AuthorReplyReReview.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = "gitlab.example.test"
        let user = GitLabAuthenticatedUser(id: 1, username: "owner")
        let request = mergeRequest(13, sha: String(repeating: "a", count: 40), author: 2)
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: host, username: user.username)
        gitlab.handler = { call in
            #expect(call.method == "GET")
            switch call.endpoint {
            case let path where path.contains("reviewer_id=1"): return InMemoryGitLab.output(assigned ? "[\(request)]" : "[]")
            case let path where path.contains("/reviewers?"):
                return InMemoryGitLab.output(assigned ? #"[{"user":{"id":1},"state":"reviewed"}]"# : "[]")
            case let path where path.hasSuffix("/approvals"): return InMemoryGitLab.output(#"{"approved_by":[]}"#)
            case let path where path.contains("/discussions?"): return try gitlab.response("threads")
            case "/projects/7/merge_requests/13": return InMemoryGitLab.output(request)
            default: return try gitlab.unexpected(call)
            }
        }
        let historical = #"{"id":"historical","notes":[{"id":90,"author":{"id":1},"system":false,"resolvable":true,"resolved":true},{"id":91,"author":{"id":2},"system":false,"resolvable":true,"resolved":true}]}"#
        let before = "[" + historical + #",{"id":"mine","notes":[{"id":100,"author":{"id":1},"system":false,"resolvable":true,"resolved":false}]}]"#
        let after = "[" + historical + #",{"id":"mine","notes":[{"id":100,"author":{"id":1},"system":false,"resolvable":true,"resolved":false},{"id":101,"author":{"id":2},"system":false,"body":"Resolved in the latest commit"}]}]"#
        gitlab.write("threads", before)
        let monitor = MergeWorkflowMonitor(defaults: defaults)
        var events: [MergeWorkflowEvent] = []
        func poll(_ monitor: MergeWorkflowMonitor) async {
            await monitor.poll(glab: glab, host: host, user: user, authored: [], enabled: [.reviewUpdate],
                reviewSLA: 3600, trackedReviews: [.init(host: host, projectID: 7, iid: 13)]) {
                events += $0
                return true
            }
        }
        await poll(monitor)
        #expect(events.isEmpty)
        gitlab.write("threads", after)
        await poll(monitor)
        #expect(events.count == 1)
        #expect(events.first?.kind == .reviewUpdate)
        #expect(events.first?.noteIDs == [101])
        let comments = try #require(events.first?.reviewTimeline?.comments)
        #expect(comments.summary == .authorReplies(threads: 1, replies: 1))
        #expect(comments.samples.map(\.id) == [101])
        events.removeAll()
        let restarted = MergeWorkflowMonitor(defaults: defaults)
        await poll(restarted)
        #expect(events.isEmpty)
    }

}

extension MergeWorkflowMonitorTests {
    @Test func failedAdmissionSaveLeavesTheScanReplayableUntilTheQueueAcceptsIt() async throws {
        let suite = "WorkflowAdmissionWrite.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gitlab = pipelineGitLab()
        defer { gitlab.close() }
        let host = "gitlab.example.test"
        let glab = gitlab.service(host: host, username: "owner")
        let failed = try JSONDecoder().decode(GitLabMergeRequest.self,
            from: Data(mergeRequest(11, sha: String(repeating: "a", count: 40), pipeline: "failed").utf8))
        var attempted: [[String]] = []

        for (accepted, attempts) in [(false, 1), (true, 2), (true, 2)] {
            let monitor = MergeWorkflowMonitor(defaults: defaults)
            await monitor.poll(glab: glab, host: host, user: .init(id: 1, username: "owner"),
                authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200) { batch in
                attempted.append(batch.map(\.identity))
                return accepted
            }
            #expect(attempted.count == attempts)
        }
        let id = try #require(attempted.first?.first)
        #expect(attempted == [[id], [id]])
    }

    @Test func providerMonitorsPreserveOneAnothersCheckpointsAcrossRestart() async throws {
        let suite = "WorkflowAccounts.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = DurableSettingsStore(defaults: defaults)
        let first = MergeWorkflowMonitor(persistenceStore: store)
        let second = MergeWorkflowMonitor(persistenceStore: store)
        let gitlab = pipelineGitLab()
        defer { gitlab.close() }
        var events: [String] = []
        func poll(_ monitor: MergeWorkflowMonitor, host: String) async throws {
            let glab = gitlab.service(host: host, username: "owner")
            let json = mergeRequest(11, sha: String(repeating: "a", count: 40), pipeline: "failed")
                .replacingOccurrences(of: "gitlab.example.test", with: host)
            let failed = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(json.utf8))
            await monitor.poll(glab: glab, host: host, user: .init(id: 1, username: "owner"),
                authored: [failed], enabled: [.pipelineFailure], reviewSLA: 7_200) {
                events += $0.map(\.identity)
                return true
            }
        }

        try await poll(first, host: "gitlab.example.test")
        try await poll(second, host: "another.example.test")
        try #require(Set(events).count == 2)
        let restarted = MergeWorkflowMonitor(defaults: defaults)
        try await poll(restarted, host: "gitlab.example.test")
        try await poll(restarted, host: "another.example.test")
        #expect(events.count == 2)
    }
}
