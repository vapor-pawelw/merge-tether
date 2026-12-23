import Foundation
import Testing
@testable import MergeTether

@MainActor
struct GitHubDraftTests {
    @Test(arguments: ["last-summary", "last-inline", "interrupted-inline", "earlier-head"])
    func approvalWaitsForGitHubToClearAnEmptyPendingReview(_ scenario: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        let previousOperation: String?
        switch scenario {
        case "interrupted-inline":
            api.pendingReview = nil
            api.stopAfter = "addPullRequestReview"
            await #expect(throws: (any Error).self) {
                _ = try await GitHubProvider(service: service).createDraft(
                    .init(body: "A finding", path: "File.swift", line: 8, discussionID: nil),
                    projectID: api.project, iid: api.iid, host: api.host, user: api.userID, expectedHead: api.head) { true }
            }
            api.offline = false
            previousOperation = "addPullRequestReview"
        case "earlier-head":
            api.transformPull = { [unowned api] pull in
                guard let id = api.pendingReview else { return }
                var existing = api.review(id)
                existing["commit"] = ["oid": String(repeating: "d", count: 40)]
                pull["reviews"] = api.connection([existing])
            }
            previousOperation = nil
        default:
            if scenario == "last-summary" { api.summary = "Only summary" }
            else { api.inline(67, "Only inline draft") }
            let notes = try await api.drafts(service)
            let draft = try #require(notes.first)
            try await service.deleteDraftNote(projectID: api.project, iid: api.iid, draftID: try #require(draft.id),
                                              host: api.host, expected: draft) { true }
            previousOperation = scenario == "last-summary" ? "updatePullRequestReview" : "deletePullRequestReviewComment"
        }
        let remaining = try await api.drafts(service)
        #expect(remaining.isEmpty && api.pendingReview != nil)
        let before = try await service.fetchMergeRequestApprovalProgress(projectID: api.project, iid: api.iid, host: api.host)
        #expect(before?.userCanApprove == false)
        #expect(api.operations == [previousOperation].compactMap { $0 })
        let review = try #require(before?.emptyGitHubReview)
        let request = try await service.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        #expect(review.matches(request) && request.webURL == api.url)
        await #expect(throws: (any Error).self) {
            try await service.approveMergeRequest(projectID: api.project, iid: api.iid, headSHA: api.head,
                                                  host: api.host, userID: api.userID) { true }
        }
        #expect(api.pendingReview != nil)
        #expect(api.operations == [previousOperation].compactMap { $0 })
        #expect(api.submitted.isEmpty && api.publishedReviews.isEmpty)

        // The user clears the review on GitHub.
        api.pendingReview = nil
        let after = try await service.fetchMergeRequestApprovalProgress(projectID: api.project, iid: api.iid, host: api.host)
        #expect(after?.emptyGitHubReview == nil)
        #expect(after?.userCanApprove == true)
        try await service.approveMergeRequest(projectID: api.project, iid: api.iid, headSHA: api.head,
                                              host: api.host, userID: api.userID) { true }
        #expect(api.operations.last == "addPullRequestReview")
    }

    @Test(arguments: ["summary", "inline", "foreign", "ambiguous", "no-review", "recovering"])
    func onlyASingleEmptyOwnReviewShowsTheGitHubNotice(_ scenario: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let service = try await api.connect()
        switch scenario {
        case "summary": api.summary = " "
        case "inline": api.inline(67, "Unpublished")
        case "foreign":
            var other = api.review(80)
            other["author"] = ["login": "someone", "databaseId": 18] as InMemoryGitHub.JSON
            let reviews = api.connection([other])
            api.transformPull = { $0["reviews"] = reviews }
        case "ambiguous":
            let reviews = api.connection([api.review(80), api.review(81)])
            api.transformPull = { $0["reviews"] = reviews }
        case "no-review": api.pendingReview = nil
        default: try installRecovery(for: api)
        }
        let progress = try await service.fetchMergeRequestApprovalProgress(projectID: api.project, iid: api.iid, host: api.host)
        #expect(progress?.emptyGitHubReview == nil)
        #expect(api.operations.isEmpty)
    }

    private func installRecovery(for api: InMemoryGitHub) throws {
        var state = try api.store.load()
        state.transaction = .init(pull: "pr13", review: "review80", head: api.head, base: api.base,
                                  target: api.branch, selected: [], parked: [])
        try api.store.save(state)
    }

    @Test(arguments: [true, false])
    func readingAnInconsistentPendingReviewRetriesOnce(recoverable: Bool) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "private comment")
        var review = api.review(80)
        review["comments"] = ["totalCount": 2]
        let inconsistentReviews = api.connection([review])
        var reads = 0
        api.transformPull = { pull in
            reads += 1
            if reads == 1 || !recoverable { pull["reviews"] = inconsistentReviews }
        }
        let service = try await api.connect()
        if recoverable {
            #expect(try await api.drafts(service).compactMap(\.note) == ["private comment"])
        } else {
            await #expect(throws: GitHubProvider.PendingDraftError.incompleteCommentList) {
                try await api.drafts(service)
            }
        }
        #expect(reads == 2)
        #expect(api.operations.isEmpty)
    }

    @Test func privateDraftsLoadWhenThePublicConversationIsIncomplete() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(67, "Private inline draft")
        api.summary = "Private review summary"
        var oldReview = api.review(68, state: "COMMENTED")
        oldReview.removeValue(forKey: "fullDatabaseId")
        api.publishedReviews = [oldReview]
        api.transformPull = { pull in
            pull["comments"] = ["totalCount": 1, "pageInfo": ["hasNextPage": false], "nodes": []] as InMemoryGitHub.JSON
        }
        let service = try await api.connect()
        #expect(Set(try await api.drafts(service).compactMap(\.note)) == ["Private inline draft", "Private review summary"])
        await #expect(throws: CodeHostError.self) {
            try await service.fetchMergeRequestDiscussions(projectID: api.project, iid: api.iid, host: api.host)
        }
        #expect(api.operations.isEmpty)
    }

    @Test(arguments: [true, false])
    func incompleteDraftThreadListIsRetriedOnce(recoverable: Bool) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.summary = "Private review content"
        var reads = 0
        api.transformPull = { pull in
            reads += 1
            if reads == 1 || !recoverable {
                pull["reviewThreads"] = ["totalCount": 1, "pageInfo": ["hasNextPage": false], "nodes": []] as InMemoryGitHub.JSON
            }
        }
        let service = try await api.connect()
        let result = await GitHubRefreshDiagnostics.catalogRead("Read private review drafts") {
            try await api.drafts(service)
        }

        #expect(reads == 2)
        if recoverable {
            #expect(result.value?.compactMap(\.note) == [api.summary])
            #expect(result.failure == nil)
        } else {
            #expect(result.value == nil)
            #expect(result.failure == "Read private review drafts — Incomplete reviewThreads after retry (expected=1, received=0, pages=1)")
        }
        #expect(GitHubRefreshDiagnostics.reason(CodeHostError.decoding(api.summary)) == "Invalid or incomplete GitHub response")
        #expect(api.operations.isEmpty)
    }

    @Test(arguments: ["reviews", "reviewThreads.comments"])
    func draftDiagnosticsIdentifyTheIncompleteListWithoutCopyingValues(_ field: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(67, "Private draft content")
        var reads = 0
        let first = api.connection([api.review(80)])
        var thread = api.threads[0]
        var comments = api.connection(api.comments(0))
        comments["totalCount"] = 3
        thread["comments"] = comments
        let threads = api.connection([thread])
        api.transformPull = { pull in
            reads += 1
            if field == "reviews" {
                var page = first
                page["totalCount"] = 3
                if reads.isMultiple(of: 2) {
                    page["nodes"] = []
                } else {
                    page["pageInfo"] = ["hasNextPage": true, "endCursor": "private-cursor"] as InMemoryGitHub.JSON
                }
                pull["reviews"] = page
            } else {
                pull["reviewThreads"] = threads
            }
        }
        let service = try await api.connect()
        let result = await GitHubRefreshDiagnostics.catalogRead("Read private review drafts") {
            try await api.drafts(service)
        }
        let pages = field == "reviews" ? 2 : 1
        #expect(reads == 2 * pages)
        #expect(result.value == nil)
        let failure = try #require(result.failure)
        #expect(failure == "Read private review drafts — Incomplete \(field) after retry (expected=3, received=1, pages=\(pages))")
        let diagnostics = service.githubRefreshDiagnostics
        diagnostics.recordCatalog(.inbox, revision: service.accountRevision, failures: Array(repeating: failure, count: 11))
        let report = diagnostics.catalogLines(revision: service.accountRevision).joined(separator: "\n")
        #expect(report.contains("\(failure) (11)"))
        #expect(!report.contains("private-cursor") && !report.contains("Private draft content") && !report.contains("thread67"))
        #expect(api.operations.isEmpty)
    }

    @Test func draftSyncDiagnosticsLocateMalformedGraphQLFields() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(67, "Private draft content")
        var thread = api.threads[0]
        var comment = api.comments(0)[0]
        comment.removeValue(forKey: "updatedAt")
        thread["comments"] = api.connection([comment])
        let threads = api.connection([thread])
        api.transformPull = { $0["reviewThreads"] = threads }
        let service = try await api.connect()
        await #expect(throws: CodeHostError.self) {
            try await api.drafts(service)
        }

        let report = service.githubRefreshDiagnostics.lines(revision: service.accountRevision).joined(separator: "\n")
        #expect(report.contains("PR pending review and threads — Missing field at data.node.pullRequest.reviewThreads.nodes[].comments.nodes[].updatedAt"))
        #expect(!report.contains("Private draft content"))
        #expect(!report.contains(api.url.absoluteString))
    }

    @Test func selectiveReviewPreservesIdenticalDraftsAndLogicalIDsAcrossTwoSubmissions() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "selected")
        api.inline(2, "duplicate", side: "LEFT", start: 5)
        api.inline(3, "duplicate", side: "LEFT", start: 5)
        api.inline(4, "file", subject: "FILE")
        api.summary = "private summary"
        let service = try await api.connect()
        let original = try await api.drafts(service)
        #expect(original.count == 5)
        let evidence = try JSONEncoder().encode(original)
        let file = api.store.file
        api.afterWrite = { [unowned api] name in
            if name == "deletePullRequestReviewComment" {
                let durable = try #require(api.store.load().transaction)
                #expect(!durable.attempted.isEmpty)
                #expect(!durable.parked.isEmpty)
                let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
                #expect(attributes[.posixPermissions] as? Int == 0o600)
            }
        }
        try await api.publish([original[0]], using: service)
        #expect(api.submitted == [["selected"]])
        #expect(api.pending.count == 3)
        #expect(api.pending.allSatisfy { !["node2", "node3", "node4"].contains($0["id"] as? String ?? "") })
        #expect(api.threads.contains { $0["startLine"] as? Int == 5 && $0["diffSide"] as? String == "LEFT" })
        let restarted = try await api.connect()
        let remaining = try await api.drafts(restarted)
        #expect(remaining == Array(original.dropFirst()))
        try await api.publish([remaining[0], remaining[2]], using: restarted)
        #expect(api.submitted == [["selected"], ["duplicate", "file"]])
        let persisted = try JSONDecoder().decode([ReviewDraft].self, from: evidence)
        let after = try await api.drafts(restarted)
        #expect(after == [persisted[2], persisted[4]])
        #expect(try api.store.load().transaction == nil)
        api.afterWrite = nil
        let updated = try await restarted.updateDraftNote(persisted[2], body: "edited again", projectID: api.project,
            iid: api.iid, host: api.host, shouldProceed: { true })
        #expect(updated.id == persisted[2].id)
        try await restarted.deleteDraftNote(projectID: api.project, iid: api.iid, draftID: try #require(updated.id),
            host: api.host, expected: updated, shouldProceed: { true })
        let latest = try await api.drafts(restarted)
        #expect(latest == [persisted[4]])
    }

    @Test(arguments: ["deletePullRequestReviewComment", "submitPullRequestReview", "addPullRequestReview",
                      "addPullRequestReviewThread", "updatePullRequestReviewComment"])
    func restartAfterAcceptedWriteOnlyRestoresAndNeverRepeatsSubmission(interrupted: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(21, "send")
        api.inline(22, "hold")
        let service = try await api.connect()
        let first = try await api.drafts(service)
        api.stopAfter = interrupted
        await #expect(throws: (any Error).self) { try await api.publish([first[0]], using: service) }
        #expect(api.offline)
        let journal = try #require(api.store.load().transaction)
        #expect(journal.parked.first?.body == "hold")
        let submitted = interrupted != "deletePullRequestReviewComment"
        #expect(api.submitted == (submitted ? [["send"]] : []))
        api.offline = false
        let fresh = try await api.connect()
        try await fresh.api.recoverPendingDrafts()
        try await fresh.api.recoverPendingDrafts()
        let recovered = try await api.drafts(fresh)
        #expect(recovered == (submitted ? [first[1]] : first))
        #expect(try api.store.load().transaction == nil)
        #expect(api.operations.filter { $0 == "submitPullRequestReview" }.count == (submitted ? 1 : 0))
        #expect(api.operations.filter { $0 == "addPullRequestReviewThread" }.count == 1)
        #expect(api.pending.allSatisfy { ($0["body"] as? String)?.contains("mergetether-restore") == false })
    }

    @Test func unknownResponseNeverRebindsEvidenceToAnIdenticalUserDraft() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(21, "send")
        api.inline(22, "same")
        let service = try await api.connect()
        let original = try await api.drafts(service)
        api.stopAfter = "addPullRequestReviewThread"
        await #expect(throws: (any Error).self) { try await api.publish([original[0]], using: service) }
        api.inline(24, "same")
        api.offline = false
        let fresh = try await api.connect()
        let recovered = try await api.drafts(fresh)
        #expect(recovered.count == 2)
        #expect(recovered[0] == original[1])
        #expect(recovered[1].id == GitHubCommentKind.inline.noteID(24))
        #expect(try api.store.load().aliases["node24"] == nil)
    }

    @Test func aConcurrentDraftPreventsSubmissionAndIsLeftUntouched() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "send")
        api.inline(2, "hold")
        let service = try await api.connect()
        let first = try await api.drafts(service)
        api.afterWrite = { [unowned api] op in
            if op == "deletePullRequestReviewComment" { api.inline(3, "concurrent") }
        }
        await #expect(throws: (any Error).self) { try await api.publish([first[0]], using: service) }
        let drafts = try await api.drafts(service)
        #expect(drafts.compactMap(\.note) == ["send", "hold", "concurrent"])
        #expect(api.submitted.isEmpty)
        #expect(try api.store.load().transaction == nil)
    }

    @Test func authorizationRevocationCannotStrandRemovedDrafts() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "send")
        api.inline(2, "hold")
        let service = try await api.connect()
        let first = try await api.drafts(service)
        await #expect(throws: (any Error).self) {
            try await api.publish([first[0]], using: service) { api.operations.isEmpty }
        }
        #expect(api.submitted.isEmpty)
        let restored = try await api.drafts(service)
        #expect(restored == first)
    }

    @Test func onlyOriginalAccountAndRevisionCanRecover() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "send")
        api.inline(2, "hold")
        let service = try await api.connect()
        let first = try await api.drafts(service)
        let store = api.store
        api.stopAfter = "submitPullRequestReview"
        await #expect(throws: (any Error).self) { try await api.publish([first[0]], using: service) }
        api.offline = false
        api.userID = 10
        let other = try await api.connect()
        try await other.api.recoverPendingDrafts()
        #expect(try store.load().transaction != nil)
        api.userID = 9
        let head = api.head
        api.head = String(repeating: "d", count: 40)
        await #expect(throws: (any Error).self) { try await service.api.recoverPendingDrafts() }
        #expect(try store.load().transaction != nil)
        #expect(api.pending.isEmpty)
        api.head = head
        try await service.api.recoverPendingDrafts()
        let restored = try await api.drafts(service)
        #expect(restored == [first[1]])
    }

    @Test func restoredReplyStillPointsToPublishedThread() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "send")
        api.inline(2, "question", submitted: true)
        let service = try await api.connect()
        let reply = try await service.createDraftReply(projectID: api.project, iid: api.iid, host: api.host,
            userID: api.userID, discussionID: "thread2", body: "the answer", shouldProceed: { true })
        let drafts = try await api.drafts(service)
        try await api.publish([drafts[0]], using: service)
        let restored = try await api.drafts(service)
        #expect(restored == [reply])
        #expect(restored.first?.discussionID == "thread2")
        #expect(api.submitted == [["send"]])
        try await api.publish([reply], using: service)
        let published = try await service.fetchMergeRequestDiscussions(projectID: api.project, iid: api.iid, host: api.host)
        let thread = try #require(published.first { $0.id == reply.discussionID })
        #expect(thread.notes.count == 2 && thread.notes.first?.position != nil)
        #expect(thread.notes.last?.body == reply.note && thread.notes.last?.position == reply.position)
        #expect(api.submitted == [["send"], ["the answer"]])
    }

    @Test func staleEditedOrUnrestorableDraftBlocksBeforeAnyMutation() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "café")
        api.inline(2, "hold")
        let service = try await api.connect()
        let drafts = try await api.drafts(service)
        await #expect(throws: (any Error).self) {
            try await api.publish([drafts[0].replacingBody("cafe\u{301}")], using: service)
        }
        api.threads[1]["isOutdated"] = true
        await #expect(throws: (any Error).self) { try await api.publish([drafts[0]], using: service) }
        api.threads[1]["isOutdated"] = false
        api.transformPull = { $0["reviews"] = ["totalCount": 1, "pageInfo": ["hasNextPage": false], "nodes": []] as InMemoryGitHub.JSON }
        await #expect(throws: (any Error).self) { try await api.publish([drafts[0]], using: service) }
        #expect(api.operations.isEmpty)
    }

    @Test func aThreadRootWithRepliesCannotBeTemporarilyOrPermanentlyDeleted() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "selected")
        api.inline(2, "parent")
        api.threads[1]["comments"] = api.connection(api.comments(1) + [api.comment(3, "reply", parent: "node2")])
        let service = try await api.connect()
        let drafts = try await api.drafts(service)
        #expect(drafts.count == 3)
        await #expect(throws: (any Error).self) { try await api.publish([drafts[0]], using: service) }
        await #expect(throws: (any Error).self) {
            try await service.deleteDraftNote(projectID: api.project, iid: api.iid, draftID: drafts[1].id!,
                                              host: api.host, expected: drafts[1]) { true }
        }
        #expect(api.operations.isEmpty)
        #expect(try api.store.load().transaction == nil)
    }

    @Test func aMultilineAnchorWithoutItsStartSideIsNeverRemoved() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "selected")
        api.inline(2, "missing side", start: 5)
        api.threads[1].removeValue(forKey: "startDiffSide")
        let service = try await api.connect()
        let drafts = try await api.drafts(service)
        await #expect(throws: (any Error).self) { try await api.publish([drafts[0]], using: service) }
        #expect(api.operations.isEmpty)
    }

    @Test func failedJournalWriteStopsBeforeRemovingAnything() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "send")
        api.inline(2, "hold")
        let service = try await api.connect()
        let drafts = try await api.drafts(service)
        try Data().write(to: api.directory)
        await #expect(throws: (any Error).self) { try await api.publish([drafts[0]], using: service) }
        #expect(api.operations.isEmpty)
        #expect(api.pending.count == 2)
    }
}

extension GitHubDraftTests {
    @Test func aLateDeleteDoesNotLoseTheOnlyRecoveryCopy() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "selected")
        api.inline(2, "private")
        let session = try await api.connect()
        let drafts = try await api.drafts(session)
        let before = api.threads
        api.stopAfter = "deletePullRequestReviewComment"
        await #expect(throws: (any Error).self) { try await api.publish([drafts[0]], using: session) }
        let accepted = api.threads
        api.threads = before
        api.offline = false
        let fresh = try await api.connect()
        await #expect(throws: (any Error).self) { try await fresh.api.recoverPendingDrafts() }
        #expect(try api.store.load().transaction?.parked.first?.body == "private")
        api.threads = accepted
        try await fresh.api.recoverPendingDrafts()
        #expect(try await api.drafts(fresh) == drafts)
        #expect(api.submitted.isEmpty)
    }

    @Test func aBrokenFileDoesNotPreventIndependentJournalRecovery() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "selected")
        api.inline(2, "private")
        let session = try await api.connect()
        let original = try await api.drafts(session)
        api.stopAfter = "submitPullRequestReview"
        await #expect(throws: (any Error).self) { try await api.publish([original[0]], using: session) }
        let broken = api.directory.appendingPathComponent("broken.json")
        try Data("{".utf8).write(to: broken)
        api.offline = false
        let fresh = try await api.connect()
        await #expect(throws: (any Error).self) { try await fresh.api.recoverPendingDrafts() }
        #expect(try api.store.load().transaction == nil)
        #expect(try await api.drafts(fresh) == [original[1]])
        #expect(try Data(contentsOf: broken) == Data("{".utf8))
    }

    @Test(arguments: ["park", "edit", "delete"])
    func concurrentEditDuringAccountCheckPreventsTouchingUserContent(_ operation: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "ready")
        api.inline(2, "mine", start: 5)
        let service = try await api.connect()
        let first = try await api.drafts(service)
        #expect(first[1].position?.startLine == 5)
        api.onRead = { [unowned api] target in
            guard target == "user" else { return }
            api.onRead = nil
            var comments = api.comments(1)
            comments[0]["body"] = "new text in the web UI"
            api.threads[1]["comments"] = api.connection(comments)
        }
        await #expect(throws: (any Error).self) {
            switch operation {
            case "edit":
                _ = try await service.updateDraftNote(first[1], body: "edited", projectID: 7, iid: 13, host: api.host) { true }
            case "delete":
                try await service.deleteDraftNote(projectID: 7, iid: 13, draftID: first[1].id!, host: api.host, expected: first[1]) { true }
            default: try await api.publish([first[0]], using: service)
            }
        }
        #expect(api.operations.isEmpty)
        #expect(api.pending.last?["body"] as? String == "new text in the web UI")
        #expect(try api.store.load().transaction == nil)
    }
}

extension GitHubDraftTests {
    @Test(arguments: ["submitPullRequestReview", "addPullRequestReviewThread"])
    func restartWaitsForOutstandingSubmissionOrRestoration(_ operation: String) async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        api.inline(1, "selected")
        api.inline(2, "private")
        let session = try await api.connect()
        let drafts = try await api.drafts(session)
        let selected = api.threads[0]
        api.stopAfter = operation
        await #expect(throws: (any Error).self) { try await api.publish([drafts[0]], using: session) }
        let accepted = api.threads
        let acceptedReview = api.pendingReview
        let published = api.publishedReviews
        if operation == "submitPullRequestReview" {
            api.pendingReview = 80
            api.threads = [selected]
            api.publishedReviews = []
        } else {
            api.threads.removeLast()
        }
        let writes = api.operations
        api.offline = false
        let fresh = try await api.connect()
        await #expect(throws: CodeHostError.self) { try await fresh.api.recoverPendingDrafts() }
        #expect(api.operations == writes)
        #expect(try api.store.load().transaction?.parked.first?.body == "private")
        api.threads = accepted
        api.pendingReview = acceptedReview
        api.publishedReviews = published
        try await fresh.api.recoverPendingDrafts()
        #expect(try await api.drafts(fresh) == [drafts[1]])
        #expect(api.submitted == [["selected"]])
        #expect(api.operations.filter { $0 == "addPullRequestReviewThread" }.count == 1)
    }

    @Test func userSummaryCreatedDuringAuthenticationIsPreserved() async throws {
        let api = InMemoryGitHub()
        defer { api.cleanup() }
        let session = try await api.connect()
        api.onRead = { [unowned api] endpoint in
            if endpoint == "user" { api.summary = "User's own pending review" }
        }
        let adapter = GitHubProvider(service: session)
        await #expect(throws: CancellationError.self) {
            _ = try await adapter.createDraft(.init(body: "A finding", path: nil, line: nil, discussionID: nil),
                projectID: api.project, iid: api.iid, host: api.host, user: api.userID, expectedHead: api.head) { true }
        }
        #expect(api.summary == "User's own pending review" && api.operations.isEmpty)
    }
}
