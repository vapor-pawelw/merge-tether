import Foundation
import MergeTetherRemote
import Testing
@testable import MergeTether

@MainActor
struct GitHubProviderTests {
    @Test func bothServicesImplementOneInterface() {
        let gitLab: any CodeHostProvider = CodeHostService(provider: .gitLab).api
        let gitHub: any CodeHostProvider = CodeHostService(provider: .gitHub).api
        #expect(!gitLab.submitsReviewAsUnit)
        #expect(gitHub.submitsReviewAsUnit)
    }

    @Test(arguments: ["github.com", "code.example.test"])
    func accountUsesPinnedCLIHostAndExplicitEnvironment(host: String) async throws {
        let executable = URL(fileURLWithPath: "/fixture/gh")
        let service = CodeHostService(provider: .gitHub) { tool, args, env, _, authorization in
            #expect(tool == executable)
            #expect(args == ["api", "--hostname", host, "user"])
            #expect(authorization == nil)
            #expect(env["HOME"] != nil && env["PATH"] != nil && env["GH_PROMPT_DISABLED"] == "1")
            #expect(env["GH_TOKEN"] == nil && env["GITHUB_TOKEN"] == nil && env["GH_HOST"] == nil)
            return .init(stdout: Data(#"{"login":"reader","id":9}"#.utf8), stderr: "", exitCode: 0)
        }
        service.glabPath = executable
        service.resolvedHost = host
        let error = await service.api.authenticate(executable: executable)
        #expect(error == nil)
        #expect(service.authenticatedUserID == 9)
        #expect(service.currentUsername == "reader")
        await #expect(throws: GlabError.self) {
            _ = try await service.api.readAuthenticatedUser(host: "different.example.test")
        }
    }

    @Test func authenticationExitCodeWorksWithoutEnglishDiagnostics() async {
        let service = CodeHostService(provider: .gitHub) { _, _, _, _, _ in
            .init(stdout: Data(), stderr: "", exitCode: 4)
        }
        service.executableURL = URL(fileURLWithPath: "/fixture/gh")
        service.currentUsername = "old"
        #expect(await service.recheck() == nil)
        #expect(service.authStatus == .notAuthenticated && service.currentUsername == nil)
    }

    @Test func failedNotificationsAreDiagnosableWhileSuccessfulPullReadsStayAvailable() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.authorID = api.userID
        api.additionalEndpoint = { endpoint, _, _ in
            guard endpoint.hasPrefix("notifications?") else { throw InMemoryGitHub.Failure.unexpected }
            return ProcessRunner.Output(stdout: Data(),
                stderr: "gh: resource not accessible (HTTP 403) private-repo private-token", exitCode: 1)
        }
        let service = try await api.connect()
        let inbox = await service.api.fetchInbox(host: api.host)
        guard case .failure(.nonZeroExit) = inbox else {
            Issue.record("Expected an unavailable notification feed")
            return
        }
        let requests = try await service.fetchOwnedMergeRequests(userID: api.userID, host: api.host)
        #expect(requests.map(\.webURL) == [api.url])
        let lines = service.githubRefreshDiagnostics.lines(revision: service.accountRevision).joined(separator: "\n")
        #expect(lines.contains("Notifications — gh exited with code 1, HTTP 403, resource access denied"))
        #expect(!lines.contains("private-"))
        #expect(!lines.contains("In progress"))
    }

    @Test func refreshDiagnosticsKeepConcurrentReadsSeparateAndExcludePreviousSessions() {
        let diagnostics = GitHubRefreshDiagnostics()
        let date = Date(timeIntervalSince1970: 100)
        let failed = diagnostics.begin("PR details", revision: 1, now: date)
        let pending = diagnostics.begin("PR details", revision: 1, now: date.addingTimeInterval(1))
        diagnostics.finish(failed, revision: 1, error: CodeHostError.timedOut, now: date.addingTimeInterval(5))
        diagnostics.recordCatalog(.inbox, revision: 1, failures: ["Read private review drafts — Timed out"], now: date)
        let current = diagnostics.lines(revision: 1, now: date.addingTimeInterval(6))
        #expect(current.first == "In progress: PR details (1 active, oldest 5 s)")
        #expect(current.last?.contains("Timed out (5 s)") == true)
        #expect(diagnostics.lines(revision: 2).isEmpty)
        #expect(diagnostics.catalogLines(revision: 1).last == "  Read private review drafts — Timed out (1)")
        #expect(diagnostics.catalogLines(revision: 2).isEmpty)

        let next = diagnostics.begin("Notifications", revision: 2, now: date)
        diagnostics.finish(pending, revision: 2, error: CodeHostError.notAuthenticated, now: date)
        diagnostics.finish(next, revision: 2, error: CancellationError(), now: date)
        #expect(diagnostics.lines(revision: 2).isEmpty)
        #expect(diagnostics.catalogLines(revision: 1).isEmpty)
    }

    @Test func catalogDiagnosticsCountFailuresBeyondTheDetailLimit() {
        let diagnostics = GitHubRefreshDiagnostics()
        let failures = (1...11).map { "Incomplete reviewThreads (expected=\($0), received=0)" }
        diagnostics.recordCatalog(.inbox, revision: 1, failures: failures + failures)
        let lines = diagnostics.catalogLines(revision: 1)
        #expect(lines.count == 10)
        #expect(lines.last == "  Additional failures omitted (6)")
    }

    @Test func commentReferencesAreReversibleAndDoNotCollide() throws {
        var ids: Set<Int> = []
        for kind in GitHubCommentKind.allCases {
            let id = try #require(kind.noteID(4_295_000_000))
            #expect(ids.insert(id).inserted)
            #expect(GitHubCommentKind.noteID(fragment: "\(kind.fragment)4295000000") == id)
            #expect(GitHubCommentKind.unpack(id)?.databaseID == 4_295_000_000)
            #expect(GitHubCommentKind.unpack(id)?.kind == kind)
        }
    }
}


extension GitHubProviderTests {
    @Test(arguments: [false, true])
    func listingRetriesTheFailedCursorWithSmallerPages(_ repository: Bool) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        var calls: [[String]] = []
        var nextNumber = api.iid
        api.pullListingResponse = { args in
            calls.append(args.filter { $0.hasPrefix("pageSize=") || $0.hasPrefix("cursor=") })
            if calls.count == 2 {
                return ProcessRunner.Output(stdout: Data(), stderr: "gh: server error (HTTP 502)", exitCode: 1)
            }
            let number = nextNumber
            nextNumber += 1
            var pull = api.pull()
            pull["number"] = number
            pull["id"] = "pr\(number)"
            pull["url"] = api.url.deletingLastPathComponent().appendingPathComponent(String(number)).absoluteString
            var page = api.connection([pull])
            page["totalCount"] = 3
            if number < api.iid + 2 {
                page["pageInfo"] = ["hasNextPage": true, "endCursor": "after-\(number)"]
            }
            let node: InMemoryGitHub.JSON = ["databaseId": api.project, "pullRequests": page]
            var data: InMemoryGitHub.JSON = ["viewer": api.actor]
            if repository { data["node"] = node } else { data["search"] = page }
            return ["data": data]
        }

        let requests = if repository {
            try await service.fetchMergeRequestStackSnapshot(projectID: api.project, host: api.host).requests
        } else {
            try await service.fetchReviewAssignedMergeRequests(userID: api.userID, host: api.host)
        }
        #expect(requests.map(\.iid) == [13, 14, 15])
        #expect(calls == [["pageSize=10"], ["pageSize=10", "cursor=after-13"],
                         ["pageSize=3", "cursor=after-13"], ["pageSize=3", "cursor=after-14"]])
    }

    @Test(arguments: [403, 502, 504])
    func persistentListingFailuresAreSurfacedWithBoundedRetries(_ status: Int) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        var calls: [String] = []
        let error = CodeHostError.nonZeroExit(code: 1, stderr: "gh: request failed (HTTP \(status))")
        api.pullListingResponse = { args in
            calls.append(try #require(args.first { $0.hasPrefix("pageSize=") }))
            return ProcessRunner.Output(stdout: Data(), stderr: "gh: request failed (HTTP \(status))", exitCode: 1)
        }

        await #expect(throws: error) {
            _ = try await service.api.branchRequests(projectID: api.project, branch: "feature", host: api.host)
        }
        #expect(calls == (status == 403 ? ["pageSize=10"] : ["pageSize=10", "pageSize=3"]))
    }

    @Test func commonRequestReadsAndOwnershipUseTheConnectedUser() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        let requested = try await service.fetchReviewAssignedMergeRequests(userID: api.userID, host: api.host)
        let request = try #require(requested.first)
        #expect(request.webURL == api.url)
        #expect(request.webURL.gitLabProjectPath == "org/example")
        #expect(request.webURL.requestReference(request.iid) == "#13")
        #expect(request.isOpen && request.sha == api.head && request.diffRefs?.baseSHA == api.base)
        #expect(request.reviewers?.first?.id == api.userID)
        #expect(request.labels == ["backend"])
        #expect(request.headPipeline?.status == .success)
        #expect(!service.owns(request, userID: api.userID))
        #expect(api.searches == ["is:pr is:open review-requested:@me"])
        api.authorID = api.userID
        let owned = try await service.fetchOwnedMergeRequests(userID: api.userID, host: api.host)
        #expect(owned.count == 1 && owned.first?.author.id == api.userID)
        #expect(api.searches.last == "is:pr is:open author:@me")
        api.transformPull = { $0["url"] = "https://other.example.test/org/example/pull/13" }
        await #expect(throws: (any Error).self) {
            _ = try await service.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        }
    }

    @Test(arguments: ["github.com", "hub.example.test", "org.ghe.com"])
    func notificationsAreHostScopedAndMarkOnlyTheObservedEvent(host: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.host = host
        let service = try await api.connect()
        let root = host == "github.com" || host.hasSuffix(".ghe.com") ? "https://api.\(host)" : "https://\(host)/api/v3"
        var subject: InMemoryGitHub.JSON = ["type": "PullRequest", "title": "Feature",
            "url": "\(root)/repos/org/example/pulls/13", "latest_comment_url": "\(root)/repos/org/example/pulls/comments/43"]
        let repo: InMemoryGitHub.JSON = ["id": 7, "node_id": "repo", "full_name": "org/example"]
        var stamp = api.date
        var calls: [String] = []
        api.additionalEndpoint = { target, args, _ in
            let row: InMemoryGitHub.JSON = ["id": "90214", "unread": true, "reason": "review_requested",
                                            "subject": subject, "repository": repo, "updated_at": stamp]
            if target == "notifications?all=false&per_page=100", args.contains("--slurp") { return [[row]] }
            guard target == "notifications/threads/90214" else { throw InMemoryGitHub.Failure.unexpected }
            if args.contains("PATCH") { calls.append(target); return Data() }
            return row
        }
        let result = await service.fetchTodos(host: host)
        let event = try #require(try result.get().first)
        #expect(event.actionName == .reviewRequested)
        #expect(event.targetURL.absoluteString == "\(api.url.absoluteString)#discussion_r43")
        #expect(event.linkedNoteID == GitHubCommentKind.inline.noteID(43))
        #expect(event.author.id == 0)
        stamp = "2026-04-04T10:00:00Z"
        let stale = await service.markAsDone(id: event.id, host: host, event: event) { true }
        #expect(throws: (any Error).self) { try stale.get() }
        #expect(calls.isEmpty)
        stamp = api.date
        try await service.markAsDone(id: event.id, host: host, event: event) { true }.get()
        #expect(calls.count == 1)
        subject["url"] = "https://attacker.example.test/repos/org/example/pulls/13"
        let invalid = try await service.fetchTodos(host: host).get()
        #expect(invalid.first?.targetURL.host == host)
        #expect(invalid.first?.targetType != .mergeRequest)
    }

    @Test func approvalsAreBoundToTheHeadAndNeverPublishPendingReviewComments() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        let request = try await service.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        api.summary = "A private draft"
        await #expect(throws: (any Error).self) {
            try await service.approveMergeRequest(projectID: 7, iid: 13, headSHA: api.head, host: api.host, userID: 9) { true }
        }
        #expect(api.operations.isEmpty)
        api.pendingReview = nil
        api.summary = ""
        await #expect(throws: (any Error).self) {
            try await service.approveMergeRequest(projectID: 7, iid: 13, headSHA: api.base, host: api.host, userID: 9) { true }
        }
        #expect(api.operations.isEmpty)
        try await service.approveMergeRequest(projectID: 7, iid: 13, headSHA: api.head, host: api.host, userID: 9) { true }
        #expect(try await service.hasCurrentApproval(projectID: 7, iid: 13, host: api.host, userID: 9))
        _ = try await service.removeMergeRequestApproval(from: request, host: api.host, userID: 9, willSubmit: {}) { true }
        #expect(try await !service.hasCurrentApproval(projectID: 7, iid: 13, host: api.host, userID: 9))
        #expect(api.operations == ["addPullRequestReview", "dismissPullRequestReview"])
        #expect(api.submitted.isEmpty)
    }

    @Test(arguments: ["queue", "direct", "auto"])
    func readyAndMergeRespectCurrentPolicyAndHead(_ kind: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.authorID = api.userID
        api.isDraft = true
        api.queueEnabled = kind == "queue"
        if kind == "auto" { api.checkState = "PENDING" }
        let service = try await api.connect()
        let ready = try await service.markMergeRequestReady(projectID: 7, iid: 13, headSHA: api.head,
            host: api.host, expectedUser: .init(id: 9, username: api.login)) { true }
        #expect(!ready.isDraft)
        let policy = try await service.fetchMergeActionPolicy(projectID: 7, host: api.host, request: ready)
        let action = try #require(policy.action)
        #expect(action == (kind == "direct" ? .mergeNow : .enqueue))
        await #expect(throws: (any Error).self) {
            try await service.api.submitMerge(ready, headSHA: api.base, host: api.host, action: action,
                expectedPolicy: policy, beforeWrite: { Issue.record("Stale head reached the write boundary") }) { true }
        }
        #expect(api.operations == ["markPullRequestReadyForReview"])
        var submissions = 0
        let observed = try await service.mergeMergeRequest(projectID: api.project, iid: api.iid, headSHA: api.head,
            host: api.host, expectedUser: .init(id: api.userID, username: api.login),
            expectedContext: .init(ready), expectedDiscussionFingerprint: ReviewVerdict.fingerprint([]),
            expectedSemanticContextFingerprint: ready.semanticContextFingerprint,
            action: action, expectedPolicy: policy, beforeWrite: { _ in submissions += 1 }) { true }
        #expect(submissions == 1)
        let expected: MergeSubmissionState = kind == "direct" ? .merged : kind == "auto" ? .queued : .inTrain
        #expect(observed == expected)
    }

    @Test func partialAndDuplicatePagesAreNeverTreatedAsComplete() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        let adapter = GitHubProvider(service: service)
        var calls = 0
        await #expect(throws: CodeHostError.self) {
            let _: [Int] = try await adapter.pages { cursor in
                calls += 1
                return .init(nodes: [calls], pageInfo: .init(hasNextPage: true, endCursor: "again"), totalCount: 3)
            }
        }
        #expect(calls == 2)
        api.inline(5, "comment", submitted: true)
        api.transformPull = { pull in
            var page = pull["reviewThreads"] as? InMemoryGitHub.JSON
            page?["totalCount"] = 2
            pull["reviewThreads"] = page
        }
        await #expect(throws: CodeHostError.self) {
            try await service.fetchMergeRequestDiscussions(projectID: 7, iid: 13, host: api.host)
        }
        let snapshot = await service.fetchPendingDraftRead(projectID: 7, iid: 13, host: api.host, userID: 9)
        #expect(snapshot.drafts == nil && snapshot.discussions == nil)
    }
}

extension GitHubProviderTests {
    @Test(arguments: [true, false])
    func aGitHubApprovalMustMatchTheReviewedCommitWhenBootstrapping(_ sameCommit: Bool) async throws {
        let suite = "GitHubApprovalBootstrap.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let api = InMemoryGitHub()
        defer { api.cleanup(); defaults.removePersistentDomain(forName: suite) }
        api.pendingReview = nil
        api.publishedReviews = [api.review(27, state: "APPROVED")]
        // The pushed commit can be as old as the approved one.
        if !sameCommit { api.head = String(repeating: "d", count: 40) }
        let service = try await api.connect()
        let settings = SettingsManager(defaults: defaults)
        let monitor = MergeRequestAttentionMonitor(glab: service, settings: settings, verdictDirectory: api.directory,
            provenanceDirectory: api.directory, canAutomate: { _ in false })
        await withCheckedContinuation { continuation in
            monitor.onRefreshed = {
                monitor.onRefreshed = nil
                continuation.resume()
            }
            monitor.refresh(host: api.host, username: api.login, todos: [])
        }
        let item = try #require(monitor.currentOpenItems.first)
        #expect(item.reviewingProgress == (sameCommit ? .current : .needsReview))
        #expect(api.operations.isEmpty && api.submitted.isEmpty)
    }

    @Test func aCountedGitHubApprovalChecksOnlyLaterChangesWithoutWritingAReview() async throws {
        let suite = "GitHubApprovalDelta.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let api = InMemoryGitHub()
        defer { api.cleanup(); defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let user = GitLabAuthenticatedUser(id: api.userID, username: api.login)
        let target = MRAutomationScope.Target.mergeRequest(host: api.host, username: api.login, projectID: api.project, iid: api.iid)
        let approved = api.head
        api.pendingReview = nil
        api.publishedReviews = [api.review(27, state: "APPROVED")]
        api.additionalEndpoint = { [unowned api] path, _, _ in
            guard path == "repos/org/example/pulls/13" else { throw InMemoryGitHub.Failure.unexpected }
            let edit = api.head == approved ? "readOne()" : "deleteAll()"
            return Data("diff --git a/Client.swift b/Client.swift\n--- a/Client.swift\n+++ b/Client.swift\n@@ -1 +1 @@\n-old()\n+\(edit)\n".utf8)
        }
        let service = try await api.connect()
        let request = try await service.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        let progress = try await service.fetchMergeRequestApprovalProgress(projectID: api.project, iid: api.iid, host: api.host)
        let date = try #require(progress?.approvalDates[user.id])
        let acceptance = try #require(ReviewApprovalBaseline(request: request, approvedAt: date))
        #expect(settings.setApprovalBaseline(acceptance, for: target, user: user))
        #expect(settings.save())
        var reviews = 0
        let automation = MergeWorkflowAutomation(settings: settings, glab: service, verifyReviewChange: { _, _ in
            Issue.record("A changed edit requires review")
            throw StructuredVerifierCLI.Failure.invalidEvidence
        }, reviewAfterApproval: { input, _ in
            reviews += 1
            #expect(input.url.requestProvider == .gitHub)
            #expect(input.change.reviewedHead == approved)
            return .init(reviewedHead: approved, currentHead: api.head, decision: .blocker,
                path: "Client.swift", introducedChange: "Read replaced with delete.", impact: "Every read deletes all records.")
        })
        automation.canStartAssistant = { true }
        automation.observe([], host: api.host, user: user)
        try await automation.waitForAdmissions()
        api.head = String(repeating: "d", count: 40)
        automation.observe([], host: api.host, user: user)
        try await automation.waitForAdmissions()
        #expect(reviews == 1)
        #expect(settings.approvalBaseline(for: target, user: user)?.blocksAutomaticMerge == true)
        #expect(settings.assistantHandoffs.isEmpty)
        #expect(api.operations.isEmpty && api.submitted.isEmpty)
    }

    @Test(arguments: ["approved", "withdrawn", "reset", "changes"])
    func historyOnlyDropsTheApprovalBoundaryOnExplicitWithdrawal(_ scenario: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.pendingReview = nil
        api.publishedReviews = [api.review(27, state: scenario == "approved" ? "APPROVED" : "DISMISSED")]
        if scenario != "approved" {
            let actor: InMemoryGitHub.JSON = scenario == "withdrawn" ? api.actor : ["login": "maintainer", "databaseId": 84]
            api.dismissals = [["review": ["id": "review27"], "actor": actor, "createdAt": api.date,
                               "previousReviewState": scenario == "changes" ? "CHANGES_REQUESTED" : "APPROVED"]]
        }
        let service = try await api.connect()
        let discussions = try await service.fetchMergeRequestDiscussions(projectID: api.project, iid: api.iid, host: api.host)
        #expect(ReviewVerdict.fingerprint(discussions) == ReviewVerdict.fingerprint([]))
        let scope = await IncrementalReviewScope.approvalScope(glab: service,
            target: .mergeRequest(host: api.host, username: api.login, projectID: api.project, iid: api.iid),
            userID: api.userID, discussions: discussions, localDecision: nil)
        #expect(scope.head == (["approved", "reset"].contains(scenario) ? api.head : nil))
        #expect(scope.instructions.contains("explicitly withdrew") == (scenario == "withdrawn"))
        #expect(scope.instructions.isEmpty == (scenario == "changes"))

        let suite = "GitHubApprovalNotice.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let monitor = MergeRequestAttentionMonitor(glab: service, settings: SettingsManager(defaults: defaults),
            verdictDirectory: api.directory, provenanceDirectory: api.directory, canAutomate: { _ in false })
        await withCheckedContinuation { continuation in
            monitor.onRefreshed = {
                monitor.onRefreshed = nil
                continuation.resume()
            }
            monitor.refresh(host: api.host, username: api.login, todos: [])
        }
        let item = try #require(monitor.currentOpenItems.first)
        let loss = item.approvalProgress?.approvalLoss
        switch scenario {
        case "withdrawn": #expect(loss?.reason == .withdrawn)
        case "reset": #expect(loss?.reason == .unknown)
        default: #expect(loss == nil)
        }
        #expect(loss?.finding == nil)
        #expect(api.operations.isEmpty && api.submitted.isEmpty)
    }
}

extension GitHubProviderTests {
    @Test(arguments: ["stale", "timeout", "wrongJob", "otherHost", "status", "changedHead", "revoked", "completedDuringAuth"])
    func checksRetryOnlyAnIdentifiedInfrastructureJob(_ scenario: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.authorID = api.userID
        api.checkState = "FAILURE"
        let service = try await api.connect()
        let request = try await service.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        let pipeline = try #require(request.headPipeline?.id)
        let sha = api.head
        let host = api.host
        let base = "repos/org/example"
        let runLink = "https://\(host)/api/v3/\(base)/check-runs/83"
        let jobHost = scenario == "otherHost" ? "other.test" : host
        let checkResult = scenario == "timeout" ? "timed_out" : "stale"
        var attempts = 0
        api.additionalEndpoint = { path, args, _ in
            switch path {
            case "\(base)/commits/\(sha)/check-runs?filter=latest&per_page=100":
                let run: InMemoryGitHub.JSON = ["id": 83, "head_sha": sha, "status": "completed", "conclusion": checkResult,
                    "app": ["slug": "github-actions"], "url": runLink,
                    "details_url": "https://\(jobHost)/org/example/actions/runs/50/job/300"]
                #expect(args.contains("--paginate") && args.contains("--slurp"))
                return [["total_count": 1, "check_runs": [run]] as InMemoryGitHub.JSON]
            case "\(base)/commits/\(sha)/status?per_page=100":
                let statuses: [InMemoryGitHub.JSON] = scenario == "status"
                    ? [["state": "error", "context": "external", "id": 83]] : []
                return [["total_count": statuses.count, "statuses": statuses, "sha": sha] as InMemoryGitHub.JSON]
            case "\(base)/actions/jobs/300":
                return ["run_id": 50, "id": 300, "head_sha": sha, "status": "completed", "conclusion": checkResult,
                        "check_run_url": scenario == "wrongJob" ? "unexpected" : runLink] as InMemoryGitHub.JSON
            case "\(base)/actions/jobs/300/rerun":
                #expect(args.contains("POST"))
                attempts += 1
                return Data()
            default: throw InMemoryGitHub.Failure.unexpected
            }
        }
        let jobs = try await service.fetchPipelineFailedJobs(projectID: api.project, pipelineID: pipeline, host: host)
        #expect(jobs.first?.id == 83 && PipelineJob.blockingFailureIDs(jobs).count == (scenario == "status" ? 2 : 1))
        if scenario == "changedHead" { api.head = api.base }
        if scenario == "completedDuringAuth" {
            api.onRead = { [unowned api] path in if path == "user" { api.checkState = "SUCCESS" } }
        }
        var allowed = true
        do {
            try await service.retryVerifiedInfrastructureJob(83, pipelineID: pipeline, projectID: api.project, host: host,
                beforeRetry: { allowed = scenario != "revoked" }, shouldProceed: { allowed })
            #expect(scenario == "stale")
        } catch is CancellationError {
            #expect(scenario != "stale")
        }
        #expect(attempts == (scenario == "stale" ? 1 : 0))
    }

    @Test func diffReviewUsesTheCompleteFileListAndPinnedSource() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        let head = api.head
        let path = "Sources/a + b?.swift"
        let hunk = "@@ -8,1 +8,2 @@\n before\n+after"
        var partial = false
        api.additionalEndpoint = { target, args, _ in
            switch target {
            case "repos/org/example/pulls/13/files?per_page=100":
                #expect(args.contains("--slurp") && args.contains("--paginate"))
                return partial ? [[]] : [[["filename": path, "previous_filename": "old.swift", "patch": hunk]]]
            case "repos/org/example/contents/Sources/a%20%2B%20b%3F.swift?ref=\(head)":
                #expect(args.contains("Accept: application/vnd.github.raw+json"))
                return Data("source".utf8)
            case "repos/org/example/branches/feature%2Fplatform":
                return ["name": "feature/platform", "commit": ["sha": head]] as InMemoryGitHub.JSON
            case "repos/org/example/pulls/13":
                #expect(args.contains("Accept: application/vnd.github.diff"))
                return Data(hunk.utf8)
            default: throw InMemoryGitHub.Failure.unexpected
            }
        }
        let files = try await service.api.reviewDiffs(projectID: 7, iid: 13, host: api.host)
        let file = try #require(files.first)
        #expect(file.newPath == path && file.oldPath == "old.swift" && file.containsNewLine(9) && !file.containsNewLine(10))
        let diff = try await service.api.rawDiff(projectID: 7, iid: 13, host: api.host)
        #expect(diff == Data(hunk.utf8))
        let contents = try await service.api.fetchReviewSourceFile(projectID: 7, path: path, head: head, host: api.host)
        #expect(contents == Data("source".utf8))
        let branch = try await service.fetchBranchHeadSHA(projectID: 7, branch: "feature/platform", host: api.host)
        #expect(branch == head)
        partial = true
        await #expect(throws: CodeHostError.self) {
            _ = try await service.api.reviewDiffs(projectID: 7, iid: 13, host: api.host)
        }
        await #expect(throws: CodeHostError.self) {
            _ = try await service.api.fetchReviewSourceFile(projectID: 7, path: "../danger", head: head, host: api.host)
        }
    }

    @Test func aNewReplyDuringAuthenticationStopsResolution() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(67, "Published", submitted: true)
        let service = try await api.connect()
        api.onRead = { [unowned api] path in
            guard path == "user" else { return }
            let reply = api.comment(69, "New concern", submitted: true, parent: "node67")
            api.threads[0]["comments"] = api.connection(api.comments(0) + [reply])
        }
        await #expect(throws: CancellationError.self) {
            try await service.api.resolveAcceptedDiscussion(projectID: 7, iid: 13,
                discussionID: "thread67", host: api.host) { true }
        }
        #expect(api.operations.isEmpty)
    }

    @Test func resolvesOnlyTheRequestedPublishedThread() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(67, "Published", submitted: true)
        api.inline(68, "Private draft")
        let service = try await api.connect()
        for id in ["thread68", "otherThread"] {
            await #expect(throws: CancellationError.self) {
                try await service.api.resolveAcceptedDiscussion(projectID: 7, iid: 13, discussionID: id, host: api.host) { true }
            }
        }
        let result = try await service.api.resolveAcceptedDiscussion(projectID: 7, iid: 13,
            discussionID: "thread67", host: api.host) { true }
        #expect(result.id == "thread67" && result.isResolvedForReview)
        #expect(api.operations == ["resolveReviewThread"])
        #expect(api.pending.count == 1)
    }
}

extension GitHubProviderTests {
    @Test(arguments: ["matched", "stale", "differentPull", "missing", "updatedDuringWrite"])
    func mentionRequiresAnExactLinkedComment(_ scenario: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        let root = "https://\(api.host)/api/v3/repos/org/example"
        let subject: InMemoryGitHub.JSON = ["type": "PullRequest", "title": "Feature",
            "url": "\(root)/pulls/13", "latest_comment_url": "\(root)/issues/comments/517"]
        let repo: InMemoryGitHub.JSON = ["id": 7, "node_id": "repo", "full_name": "org/example"]
        let date = api.date
        let later = "2026-03-20T13:03:00Z"
        var stamp = date
        var patched = false
        let number = scenario == "differentPull" ? 22 : 13
        let html = "https://\(api.host)/org/example/pull/\(number)#issuecomment-517"
        api.additionalEndpoint = { target, args, _ in
            let row: InMemoryGitHub.JSON = ["id": "90214", "unread": true, "reason": "mention",
                                            "subject": subject, "repository": repo, "updated_at": stamp]
            switch target {
            case "notifications?all=false&per_page=100": return [[row]]
            case "repos/org/example/issues/comments/517":
                if scenario == "missing" { throw InMemoryGitHub.Failure.unexpected }
                return ["id": 517, "html_url": html, "updated_at": scenario == "stale" ? later : date,
                        "user": ["id": 16, "login": "contributor"] as InMemoryGitHub.JSON] as InMemoryGitHub.JSON
            case "notifications/threads/90214":
                if args.contains("PATCH") { patched = true; return Data() }
                return row
            default: throw InMemoryGitHub.Failure.unexpected
            }
        }
        let result = try await service.fetchTodos(host: api.host).get()
        let event = try #require(result.first)
        #expect(event.actionName == .mentioned && event.linkedNoteID == GitHubCommentKind.issue.noteID(517))
        #expect(event.author.id == (["matched", "updatedDuringWrite"].contains(scenario) ? 16 : 0))
        if scenario == "updatedDuringWrite" {
            api.onRead = { if $0 == "user" { stamp = later } }
            let result = await service.markAsDone(id: event.id, host: api.host, event: event) { true }
            #expect(throws: (any Error).self) { try result.get() }
            #expect(!patched)
        }
    }

    @Test func anOutstandingReviewRequestExistsBeforeAnyReviewAndHasItsOwnStartDate() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.pendingReview = nil
        let date = "2026-03-19T13:42:00Z"
        api.transformPull = { [unowned api] in
            $0["timelineItems"] = api.connection([
                ["requestedReviewer": api.actor, "createdAt": "2026-01-02T03:04:05Z"],
                ["requestedReviewer": api.actor, "createdAt": date],
                ["requestedReviewer": ["databaseId": 18], "createdAt": "2026-03-20T14:00:00Z"]
            ])
        }
        let service = try await api.connect()
        let reviewers = try await service.fetchMergeRequestReviewers(projectID: 7, iid: 13, host: api.host)
        #expect(reviewers.count == 1 && reviewers.first?.user.id == api.userID)
        #expect(reviewers.first?.state == .unreviewed && reviewers.first?.createdAt == date)
        api.pendingReview = 20
        let started = try await service.fetchMergeRequestReviewers(projectID: 7, iid: 13, host: api.host)
        #expect(started.count == 1 && started.first?.state == .reviewStarted)
        api.pendingReview = nil
        api.publishedReviews = [api.review(20, state: "COMMENTED")]
        api.transformPull = { [unowned api] in $0["reviewRequests"] = api.connection([]) }
        let completed = try await service.fetchMergeRequestReviewers(projectID: 7, iid: 13, host: api.host)
        #expect(completed.count == 1 && completed.first?.state == .reviewed)
    }

    @Test func reviewerSearchAssignmentAndReRequestUseTheLiveAccount() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.authorID = api.userID
        let service = try await api.connect()
        var reviewers: [InMemoryGitHub.JSON] = []
        let person: InMemoryGitHub.JSON = ["databaseId": 18, "login": "alice", "name": "Alice"]
        var calls: [String] = []
        api.transformPull = { [unowned api] in $0["reviewRequests"] = api.connection(reviewers) }
        api.additionalEndpoint = { [unowned api] target, args, body in
            switch target {
            case "graphql":
                #expect(args.contains("term=ali"))
                let node: InMemoryGitHub.JSON = ["databaseId": 7, "assignableUsers": ["nodes": [person]]]
                return ["data": ["viewer": api.actor, "node": node]]
            case "user/18": return ["id": 18, "login": "alice", "type": "User"] as InMemoryGitHub.JSON
            case "repos/org/example/pulls/13/requested_reviewers", "repos/org/example/pulls/13/requested_reviewers/rerequest":
                #expect(body?["reviewers"] as? [String] == ["alice"])
                if args.contains("DELETE") {
                    reviewers = []
                    calls.append("remove")
                } else {
                    #expect(args.contains("POST"))
                    reviewers = [["requestedReviewer": person]]
                    calls.append(target.hasSuffix("rerequest") ? "again" : "request")
                }
                return Data()
            default: throw InMemoryGitHub.Failure.unexpected
            }
        }
        let people = try await service.searchProjectReviewers(projectID: 7, query: "ali", host: api.host)
        #expect(people.map(\.username) == ["alice"])
        let request = try await service.fetchMergeRequest(projectID: 7, iid: 13, host: api.host)
        await #expect(throws: CancellationError.self) {
            _ = try await service.changeMergeRequestReviewers([.init(.add, reviewerID: 18, username: "stale")],
                of: request, host: api.host, username: api.login) { true }
        }
        let added = try await service.changeMergeRequestReviewers([.init(.add, reviewerID: 18, username: "alice")],
            of: request, host: api.host, username: api.login) { true }
        #expect(added.reviewers?.first?.id == 18)
        try await service.requestReReview(of: added, userID: 18, host: api.host) { true }
        let removed = try await service.changeMergeRequestReviewers([.init(.remove, reviewerID: 18, username: "alice")],
            of: added, host: api.host, username: api.login) { true }
        #expect(removed.reviewers?.isEmpty == true)
        #expect(calls == ["request", "again", "remove"])
    }

    @Test func authorFollowUpKeepsNativeLinksAndScriptVariables() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.authorID = api.userID
        api.inline(615, "Review", submitted: true)
        let service = try await api.connect()
        let request = try await service.fetchMergeRequest(projectID: 7, iid: 13, host: api.host)
        let discussions = try await service.fetchMergeRequestDiscussions(projectID: 7, iid: 13, host: api.host)
        let context = TodoAutomationContext(request: request, feedback: discussions.flatMap(\.notes))
        let title = context.render("{repo} !{iid} ({author})")
        #expect(title == "example #13 (reviewer)")
        let env = context.environment(taskTitle: title)
        #expect(env["MERGETETHER_CODE_HOST"] == "gitHub")
        #expect(env["MERGETETHER_REQUEST_NUMBER"] == "13")
        #expect(env["MERGETETHER_REQUEST_URL"] == "\(api.url.absoluteString)#discussion_r615")
        #expect(env["GITHUB_PR_URL"] == env["MERGETETHER_REQUEST_URL"])
        #expect(env["GITLAB_MR_URL"] == nil)
    }
}

extension GitHubProviderTests {
    @Test(arguments: ["account", "pull", "response"])
    func mergeReplayGuardSurvivesOnlyFailuresAfterDispatch(_ failure: String) async throws {
        let suite = "GitHubMergeReceipt.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.manual, for: .codex)
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.authorID = api.userID
        api.pendingReview = nil
        let service = try await api.connect()
        let monitor = AuthoredMergeRequestMonitor(settings: settings, glab: service)
        let request = try await service.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        let dispatched = failure == "response"
        var checkedDependencies = 0
        var checkingWrite = false
        var failedRead = false
        api.onRead = { path in
            // After the second dependency check, gh verifies the user and reads the PR again.
            if path == "repositories/7" { checkedDependencies += 1 }
            if checkedDependencies == 2, path == "user" { checkingWrite = true }
            if checkingWrite, path == (failure == "account" ? "user" : "graphql"), !dispatched {
                failedRead = true
                throw InMemoryGitHub.Failure.offline
            }
        }
        if dispatched { api.stopAfter = "mergePullRequest" }
        let result = await monitor.mergeManually(request, action: .mergeNow)
        #expect(failedRead == !dispatched)
        #expect(result == (dispatched ? .uncertain : .changed))
        #expect(api.operations == (dispatched ? ["mergePullRequest"] : []))
        #expect(settings.mergeSubmissions.map(\.state) == (dispatched ? [.uncertain] : []))

        // The PR still appears open after reconnecting, even if a response was lost.
        api.onRead = nil
        api.offline = false
        api.merged = false
        let restored = SettingsManager(defaults: defaults)
        #expect(restored.mergeSubmissions.map(\.state) == (dispatched ? [.uncertain] : []))
        let restarted = AuthoredMergeRequestMonitor(settings: restored, glab: try await api.connect())
        let retry = await restarted.mergeManually(request, action: .mergeNow)
        #expect(retry == (dispatched ? .uncertain : .merged))
        #expect(api.operations == ["mergePullRequest"])
    }

    @Test(arguments: ["retarget", "newDraft", "mergeRetarget", "lostPermission"])
    func finalAccountCheckCannotAuthorizeAChangedRequest(_ scenario: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let merge = scenario == "mergeRetarget" || scenario == "lostPermission"
        if merge { api.authorID = api.userID }
        api.pendingReview = nil
        let service = try await api.connect()
        let request = try await service.fetchMergeRequest(projectID: 7, iid: 13, host: api.host)
        api.onRead = { [unowned api] path in
            guard path == "user" else { return }
            switch scenario {
            case "lostPermission": api.authorID = 404
            case "newDraft":
                api.pendingReview = 50
                api.inline(81, "Private")
            default: api.branch = "release"
            }
        }
        if merge {
            await #expect(throws: CancellationError.self) {
                try await service.api.submitMerge(request, headSHA: api.head, host: api.host,
                    action: .mergeNow, expectedPolicy: nil,
                    beforeWrite: { Issue.record("Changed PR reached the write boundary") }) { true }
            }
        } else {
            await #expect(throws: CancellationError.self) {
                try await service.approveMergeRequest(projectID: api.project, iid: api.iid, headSHA: api.head,
                                                      host: api.host, userID: api.userID) { true }
            }
        }
        #expect(api.operations.isEmpty)
    }

    @Test(arguments: ["retarget", "comment", "edited"])
    func approvalRetainsTheGateEvidenceWhileTheProviderRechecksPermissions(_ scenario: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.pendingReview = nil
        if scenario == "edited" { api.issues = [api.comment(10, "Before", submitted: true)] }
        let service = try await api.connect()
        let request = try await service.fetchMergeRequest(projectID: 7, iid: 13, host: api.host)
        let discussions = try await service.fetchMergeRequestDiscussions(projectID: 7, iid: 13, host: api.host)
        if scenario == "retarget" { api.branch = "release" }
        else { api.issues = [api.comment(10, "Changed", submitted: true)] }
        var started = false
        await #expect(throws: CancellationError.self) {
            try await service.approveMergeRequest(projectID: 7, iid: 13, headSHA: api.head,
                host: api.host, userID: api.userID, expected: request, discussions: discussions,
                willSubmit: { started = true }) { true }
        }
        #expect(!started && api.operations.isEmpty)
    }

    @Test func readQueriesRejectMutationsAndReservedFields() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let adapter = try await GitHubProvider(service: api.connect())
        let before = api.requested
        await #expect(throws: CancellationError.self) {
            let _: GitHubProvider.Viewer = try await adapter.query("mutation Write { x }", host: api.host, fields: [:])
        }
        await #expect(throws: CancellationError.self) {
            let _: GitHubProvider.Viewer = try await adapter.query("query User { viewer { login } }",
                host: api.host, fields: ["query": "mutation Write { x }"])
        }
        #expect(before == api.requested)
    }
}
