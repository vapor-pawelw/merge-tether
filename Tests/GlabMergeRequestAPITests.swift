import Foundation
import MergeTetherRemote
import Testing
@testable import MergeTether

@MainActor
struct GlabMergeRequestAPITests {
    @Test func unavailableApprovalsStillDeduplicateAssignedReviewers() {
        let reviewer = Todo.Author(id: 8, username: "waiting", name: "Waiting", avatarURL: nil)
        let invalid = Todo.Author(id: 0, username: "invalid", name: "Invalid", avatarURL: nil)
        let people = MergeRequestApprovalProgress.participants(reviewers: [reviewer, reviewer, invalid])
        #expect(people.map(\.author.id) == [8])
        #expect(people.map(\.approved) == [false])
    }
    @Test(arguments: [(0, 0, false), (2, 0, true), (0, 2, false), (1, 2, false), (2, 2, true), (5, 2, true)])
    func approvalSatisfactionDependsOnlyOnTheApprovalRequirement(_ example: (Int, Int, Bool)) throws {
        let progress = try #require(MergeRequestApprovalProgress(completed: example.0, required: example.1))
        #expect(progress.isSatisfied == example.2)
    }
    @Test func fiveApprovalsForTwoRequiredAreNotClampedOrDoubleCounted() throws {
        let data = Data(#"{"approvals_required":2,"approvals_left":0,"approved_by":[{"user":{"id":1}},{"user":{"id":2}},{"user":{"id":3}},{"user":{"id":4}},{"user":{"id":5}},{"user":{"id":5}}]}"#.utf8)
        let counts = try JSONDecoder().decode(GitLabMergeRequestApprovalCounts.self, from: data)
        let progress = try #require(counts.progress(projectID: 34, iid: 12))
        #expect(progress.completed == 5 && progress.required == 2)
        #expect(progress.isSatisfied)
    }

    @Test func optionalApprovalsCountActualApproversWithoutARequiredDenominator() throws {
        let counts = try JSONDecoder().decode(GitLabMergeRequestApprovalCounts.self, from: Data(#"{"approvals_required":0,"approvals_left":0,"approved_by":[{"user":{"id":7,"username":"reviewer","name":"Reviewer","avatar_url":"https://gitlab.example.test/avatar.png"}},{"user":{"id":8,"username":"other","name":"Other"}}]}"#.utf8))
        let progress = try #require(counts.progress(projectID: 34, iid: 12))
        #expect(progress.completed == 2)
        #expect(progress.required == 0)
    }

    @Test func approvalPeopleAreApprovedFirstAndAssignedReviewersAppearOnce() throws {
        // given
        let counts = try JSONDecoder().decode(GitLabMergeRequestApprovalCounts.self, from: Data(#"{"approvals_required":2,"approvals_left":1,"approved_by":[{"user":{"id":7,"username":"approved","name":"Approved","avatar_url":"https://gitlab.example.test/avatar.png"}},{"user":{"id":9,"username":"unassigned","name":"Unassigned"}},{"user":{"id":7,"username":"approved","name":"Approved"}}]}"#.utf8))
        let progress = try #require(counts.progress(projectID: 34, iid: 12))
        let assigned = [Todo.Author(id: 8, username: "waiting", name: "Waiting", avatarURL: nil),
                        Todo.Author(id: 7, username: "approved", name: "Approved", avatarURL: nil)]
        // when
        let people = progress.participants(reviewers: assigned + assigned)
        // then
        #expect(people.map(\.author.id) == [7, 9, 8])
        #expect(people.map(\.approved) == [true, true, false])
        #expect(people.first?.author.avatarURL?.absoluteString == "https://gitlab.example.test/avatar.png")
        #expect(progress.completed == 2)
    }
    @Test func mostRecentCurrentApprovalComesFirst() throws {
        // given
        let counts = try JSONDecoder().decode(GitLabMergeRequestApprovalCounts.self, from: Data(#"{"approvals_required":2,"approvals_left":0,"approved_by":[{"user":{"id":7,"username":"older"},"approved_at":"2026-01-01T12:00:00Z"},{"user":{"id":9,"username":"newer"},"approved_at":"2026-01-02T12:00:00.500Z"}]}"#.utf8))
        let progress = try #require(counts.progress(projectID: 34, iid: 12))

        // when
        let people = progress.participants(reviewers: [])

        // then
        #expect(people.map(\.id) == [9, 7])
    }

    @Test func requiredApprovalProgressCountsEveryUniqueCurrentApprover() throws {
        let data = Data(#"{"project_id":34,"iid":12,"approvals_required":2,"approvals_left":1,"approved_by":[{"user":{"id":1}},{"user":{"id":2}},{"user":{"id":3}}]}"#.utf8)
        let counts = try JSONDecoder().decode(GitLabMergeRequestApprovalCounts.self, from: data)
        let progress = try #require(counts.progress(projectID: 34, iid: 12))
        #expect(progress.completed == 3 && progress.required == 2)
        #expect(!progress.isSatisfied)
        #expect(counts.progress(projectID: 35, iid: 12) == nil)
        #expect(counts.progress(projectID: 34, iid: 13) == nil)
    }

    @Test func noRequiredApprovalsIsKnownZeroRatherThanUnavailableData() throws {
        let counts = try JSONDecoder().decode(GitLabMergeRequestApprovalCounts.self,
            from: Data(#"{"approvals_required":0,"approvals_left":0}"#.utf8))
        let progress = try #require(counts.progress(projectID: 34, iid: 12))
        #expect(progress.completed == 0 && progress.required == 0)
    }

    @Test(arguments: [#"{}"#, #"{"approvals_required":2}"#, #"{"approvals_left":1}"#,
        #"{"approvals_required":-1,"approvals_left":0}"#, #"{"approvals_required":2,"approvals_left":-1}"#,
        #"{"approvals_required":2,"approvals_left":3}"#])
    func unavailableOrInvalidApprovalCountsNeverInventProgress(_ json: String) throws {
        let counts = try JSONDecoder().decode(GitLabMergeRequestApprovalCounts.self, from: Data(json.utf8))
        #expect(counts.progress(projectID: 34, iid: 12) == nil)
    }

    @Test func approvalProgressUsesTheReadOnlyMRApprovalEndpointAndExplicitHost() async throws {
        try await withFakeGlab { glab in
            let result = try await glab.fetchMergeRequestApprovalProgress(projectID: 34, iid: 12, host: host)
            let progress = try #require(result)
            #expect(progress.completed == 1 && progress.required == 2)
        }
    }
    private let host = "gitlab.example.test"
    private let sha = "0123456789abcdef0123456789abcdef01234567"

    @Test func closingIssuesUseTheNativeEndpointAndRetainExternalReferencesWithoutURLs() async throws {
        try await withFakeGlab { glab in
            let issues = try await glab.fetchClosingIssues(projectID: 34, iid: 12, host: host)
            #expect(issues.map(\.reference) == ["#42", "PAY-73"])
            #expect(issues.first?.linkURL?.absoluteString == "https://\(host)/other/project/-/issues/42")
            #expect(issues.last?.linkURL == nil)
            #expect(issues.last?.title == "Export date")
        }
    }

    @Test func workItemCandidatesIncludeAnExplicitRelatesToLink() async throws {
        try await withFakeGlab(workItemRelations: true) { glab in
            let request = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            let candidates = try await glab.fetchIssueCandidates(for: request, host: host)
            #expect(candidates.map(\.relation) == [.related])
            #expect(candidates.first?.issue.linkURL?.absoluteString == "https://\(host)/group/repo/-/work_items/19")
            #expect(candidates.first?.description == "Implement the checked workflow")
        }
    }

    @Test func legacyGitLabSuppliesClosingAndRelatedCandidates() async throws {
        try await withFakeGlab { glab in
            let request = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            let candidates = try await glab.fetchIssueCandidates(for: request, host: host)
            #expect(candidates.map(\.issue.reference) == ["#42", "PAY-73", "#19"])
            #expect(candidates.map(\.relation) == [.closing, .closing, .related])
            #expect(candidates.last?.issue.linkURL?.absoluteString == "https://\(host)/group/repo/-/issues/19")
        }
    }

    @Test func reviewerSuggestionsSearchProjectUsersAndExcludeBlockedAccounts() async throws {
        try await withFakeGlab { glab in
            let matches = try await glab.searchProjectReviewers(projectID: 34, query: "a+b &", host: host)
            #expect(matches.map(\.username) == ["alice", "charlie"])
            #expect(matches.first?.avatarURL?.absoluteString == "https://\(host)/uploads/alice.png")
        }
    }

    @Test func reviewerSuggestionsAreAvailableBeforeTyping() async throws {
        try await withFakeGlab { glab in
            let matches = try await glab.searchProjectReviewers(projectID: 34, query: "", host: host)
            #expect(matches.map(\.username) == ["alice", "charlie"])
        }
    }

    @Test func reviewerEditsSendOnlyTheSelectedUserAndPreserveTheOtherAssignment() async throws {
        try await withFakeGlab { glab in
            let request = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            #expect(request.reviewers?.map(\.id) == [9])

            try await glab.changeMergeRequestReviewers([.init(.add, reviewerID: 8, username: "alice")], of: request,
                host: host, username: "author", shouldProceed: { true })
            let added = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            #expect(added.reviewers?.map(\.id) == [9, 8])

            let removal = ReviewerChange(.remove, reviewerID: 8, username: "alice")
            for _ in 0..<2 {
                try await glab.changeMergeRequestReviewers([removal], of: added, host: host, username: "author", shouldProceed: { true })
            }
            let removed = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            #expect(removed.reviewers?.map(\.id) == [9])
            let mutationCount = try String(contentsOfFile: try #require(glab.glabPath).path + "-reviewer-writes", encoding: .utf8)
            #expect(mutationCount == "APPEND\nREMOVE\n")
        }
    }

    @Test func reviewerEditDoesNotWriteWithStaleAccountOrPerson() async throws {
        try await withFakeGlab { glab in
            let request = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            await #expect(throws: GlabError.notAuthenticated) {
                try await glab.changeMergeRequestReviewers([.init(.remove, reviewerID: 9, username: "bob")], of: request,
                    host: host, username: "wrong-account", shouldProceed: { true })
            }
            await #expect(throws: CancellationError.self) {
                try await glab.changeMergeRequestReviewers([.init(.remove, reviewerID: 9, username: "old-bob")], of: request,
                    host: host, username: "author", shouldProceed: { true })
            }
            let executable = try #require(glab.glabPath)
            #expect(!FileManager.default.fileExists(atPath: executable.path + "-reviewer-writes"))
        }
    }

    @Test func addingSeveralReviewersAppendsOnceAndPreservesExistingAssignments() async throws {
        try await withFakeGlab { glab in
            let request = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            let changes = [ReviewerChange(.add, reviewerID: 8, username: "alice"),
                           ReviewerChange(.add, reviewerID: 11, username: "charlie")]
            for _ in 0..<2 {
                try await glab.changeMergeRequestReviewers(changes, of: request, host: host, username: "author", shouldProceed: { true })
            }
            let updated = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            #expect(updated.reviewers?.map(\.id) == [9, 8, 11])
            let mutationCount = try String(contentsOfFile: try #require(glab.glabPath).path + "-reviewer-writes", encoding: .utf8)
            #expect(mutationCount == "APPEND\n")
        }
    }

    @Test func anInvalidCandidatePreventsTheBatchFromWriting() async throws {
        try await withFakeGlab { glab in
            let request = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            let changes = [ReviewerChange(.add, reviewerID: 8, username: "alice"),
                           ReviewerChange(.add, reviewerID: 11, username: "old-charlie")]
            await #expect(throws: CancellationError.self) {
                try await glab.changeMergeRequestReviewers(changes, of: request, host: host, username: "author", shouldProceed: { true })
            }
            let executable = try #require(glab.glabPath)
            #expect(!FileManager.default.fileExists(atPath: executable.path + "-reviewer-writes"))
        }
    }

    @Test func reviewerSelectionStaysLocalUntilThePickerCloses() async throws {
        let state = ReviewerEditorState()
        let alice = ReviewerCandidate(id: 8, name: "Alice", username: "alice")
        let bob = ReviewerCandidate(id: 9, name: "Bob", username: "bob")
        let charlie = ReviewerCandidate(id: 11, name: "Charlie", username: "charlie")
        var writes: [[ReviewerChange]] = []
        state.startAdding(using: .init(search: { _ in [] }, change: { changes in
            writes.append(changes)
            return .completed
        }))
        state.add(alice)
        state.add(alice)
        state.add(bob)
        state.unselect(bob)
        state.add(charlie)

        #expect(state.pendingAdditions == [alice, charlie])
        #expect(!state.isSaving)
        #expect(writes.isEmpty)

        let save = try #require(state.finishAdding())
        #expect(state.finishAdding() == nil)
        await save.value
        #expect(writes == [[.init(.add, reviewerID: 8, username: "alice"), .init(.add, reviewerID: 11, username: "charlie")]])
    }

    @Test func readsAuthoredMergeRequestsAndTheirCurrentChecks() async throws {
        try await withFakeGlab { glab in
            let user = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: "author")
            #expect(user.id == 7)
            let authored = try await glab.fetchAuthoredMergeRequests(host: host)
            #expect(authored.map(\.iid) == [12, 13])
            let current = try await glab.fetchMergeRequest(projectID: 34, iid: 12, host: host)
            #expect(current.author.id == user.id)
            #expect(current.detailedMergeStatus == .mergeable)
            #expect(current.canMerge == true)
            #expect(current.headPipeline?.status == .success)
            #expect(current.blockingDiscussionsResolved == true)
            let approvals = try await glab.fetchMergeRequestApprovalState(projectID: 34, iid: 12, host: host)
            #expect(approvals.allRequiredRulesApproved)
            #expect(try await glab.projectRequiresResolvedDiscussions(projectID: 34, host: host))
            // The detail flag can be stale. A resolvable note without a resolved
            // value cannot prove all of the discussions are resolved.
            #expect(try await !glab.mergeRequestDiscussionsAreResolved(projectID: 34, iid: 12, host: host))
            #expect(try await glab.fetchBranchHeadSHA(projectID: 34, branch: "release/next+patch", host: host) == sha)
        }
    }

    @Test func anAccountSwitchDuringTheUserReadCancelsInsteadOfFailingAuthentication() async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: host, username: "alice")
        gitlab.handler = { call in
            guard call.endpoint == "/user" else { return try gitlab.unexpected(call) }
            glab.currentUsername = "bob"
            return InMemoryGitLab.output(#"{"id":7,"username":"alice"}"#)
        }
        await #expect(throws: CancellationError.self) {
            try await glab.fetchAuthenticatedUser(host: host, expectedUsername: "alice")
        }

        glab.currentUsername = "alice"
        let other = GitLabAccountIdentity(host: host, username: "alice", userID: 8)
        #expect(glab.confirmAuthenticatedAccount(other, revision: glab.accountRevision))
        gitlab.handler = { call in
            guard call.endpoint == "/user" else { return try gitlab.unexpected(call) }
            return InMemoryGitLab.output(#"{"id":7,"username":"alice"}"#)
        }
        // A different GitLab user behind the same session is still an authentication failure.
        await #expect(throws: GlabError.notAuthenticated) {
            try await glab.fetchAuthenticatedUser(host: host, expectedUsername: "alice")
        }
    }

    @Test func mergesOnlyAfterRecheckingAccountAndPinsSourceHead() async throws {
        try await withFakeGlab(expectMerge: true) { glab in
            let user = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: "author")
            try await glab.mergeMergeRequest(projectID: 34, iid: 12, headSHA: sha, host: host, expectedUser: user, shouldProceed: { true })
        }
    }

    @Test func personalCatalogIncludesSharedAssignmentsAndDoesNotDuplicateAuthoredRequests() async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let settings = try assignmentSettings()
        let glab = gitlab.service(host: host, username: "alice")
        glab.ownershipSettings = settings
        let mine = assignmentRequest(iid: 12, authored: true)
        let delegated = assignmentRequest(iid: 13)
        let shared = assignmentRequest(iid: 14, assignment: .shared)
        let assignedToSomeoneElse = assignmentRequest(iid: 15, assignment: .someoneElse)
        let handedOff = assignmentRequest(iid: 16, authored: true, assignment: .someoneElse)
        gitlab.handler = { call in
            switch call.endpoint {
            case "/merge_requests?scope=created_by_me&state=opened&with_merge_status_recheck=true&per_page=100":
                return InMemoryGitLab.output("[\(mine),\(handedOff)]")
            case "/merge_requests?scope=all&state=opened&assignee_id=8&with_merge_status_recheck=true&per_page=100":
                #expect(call.arguments.contains("--paginate"))
                return InMemoryGitLab.output("[\(mine),\(delegated),\(shared),\(assignedToSomeoneElse)]")
            default:
                return try gitlab.unexpected(call)
            }
        }

        let owned = try await glab.fetchOwnedMergeRequests(userID: 8, host: host)
        #expect(owned.map(\.iid) == [12, 13, 14])
        #expect(owned.last?.author.username == "author")
        settings.treatAssignedMergeRequestsAsOwn = false
        gitlab.requests.removeAll()
        #expect(try await glab.fetchOwnedMergeRequests(userID: 8, host: host).map(\.iid) == [12, 16])
        #expect(gitlab.requests.count == 1)
    }

    @Test(arguments: ["valid", "shared", "removed", "disabled", "handed-off", "shared-auto-merge-disabled"])
    func mergeRechecksAssignmentAndPreferenceAtTheWrite(_ scenario: String) async throws {
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let settings = try assignmentSettings()
        let glab = gitlab.service(host: host, username: "alice")
        glab.ownershipSettings = settings
        let assigned = assignmentRequest(iid: 12, authored: scenario == "handed-off")
        let final = switch scenario {
        case "shared", "shared-auto-merge-disabled": assignmentRequest(iid: 12, assignment: .shared)
        case "removed": assignmentRequest(iid: 12, assignment: .someoneElse)
        case "handed-off": assignmentRequest(iid: 12, authored: true, assignment: .someoneElse)
        default: assigned
        }
        var detailReads = 0
        gitlab.handler = { call in
            switch call.endpoint {
            case "/user": return InMemoryGitLab.output(#"{"id":8,"username":"alice"}"#)
            case "/projects/34/merge_requests/12":
                detailReads += 1
                return InMemoryGitLab.output(detailReads > 1 ? final : assigned)
            case "/projects/34/merge_requests?state=opened&scope=all&per_page=100":
                return InMemoryGitLab.output("[\(assigned)]")
            case "/projects/34/merge_requests/12/blocks?per_page=100": return InMemoryGitLab.output("[]")
            case "/projects/34": return InMemoryGitLab.output(#"{"default_branch":"main"}"#)
            case "/projects/34/merge_requests/12/merge":
                #expect(call.method == "PUT")
                return InMemoryGitLab.output(#"{"project_id":34,"iid":12,"state":"merged"}"#)
            default: return try gitlab.unexpected(call)
            }
        }
        let merge = {
            try await glab.mergeMergeRequest(projectID: 34, iid: 12, headSHA: sha, host: host,
                expectedUser: .init(id: 8, username: "alice"), permitsRequest: { request in
                    scenario != "shared-auto-merge-disabled" || !request.hasOtherAssignees(than: "alice")
                }, beforeWrite: { _ in
                    if scenario == "disabled" { settings.treatAssignedMergeRequestsAsOwn = false }
                }, shouldProceed: { true })
        }
        let mayMerge = scenario == "valid" || scenario == "shared"
        if mayMerge { #expect(try await merge() == .merged) }
        else { await #expect(throws: CancellationError.self) { _ = try await merge() } }
        #expect(detailReads == 2)
        #expect(gitlab.requests.contains { $0.method == "PUT" } == mayMerge)
    }

    private func assignmentSettings() throws -> SettingsManager {
        let defaults = try #require(UserDefaults(suiteName: "AssignmentAPI.\(UUID())"))
        return SettingsManager(defaults: defaults)
    }

    private enum Assignment { case currentUser, shared, someoneElse }

    private func assignmentRequest(iid: Int, authored: Bool = false, assignment: Assignment = .currentUser) -> String {
        let alice = #"{"id":8,"username":"alice","name":"Alice"}"#
        let author = #"{"id":7,"username":"author","name":"Author"}"#
        let assignees = switch assignment {
        case .currentUser: alice
        case .shared: "\(author),\(alice)"
        case .someoneElse: author
        }
        return """
        {"project_id":34,"iid":\(iid),"author":\(authored ? alice : author),"title":"Sample MR",
         "assignees":[\(assignees)],"web_url":"https://\(host)/group/repo/-/merge_requests/\(iid)",
         "state":"opened","draft":false,"sha":"\(sha)","source_project_id":34,"source_branch":"feature",
         "target_project_id":34,"target_branch":"main","detailed_merge_status":"mergeable","has_conflicts":false,
         "labels":[],"blocking_discussions_resolved":true,"head_pipeline":{"status":"success","sha":"\(sha)"},"user":{"can_merge":true}}
        """
    }

    @Test func managedRepositoryURLResolvesToTheCanonicalProjectID() async throws {
        try await withFakeGlab { glab in
            let project = try await glab.resolveAutomationProject(path: "group/repo", host: host)
            #expect(project == 34)
        }
    }

    @Test func rejectsSameUsernameWithDifferentAccountIDBeforeMerge() async throws {
        try await withFakeGlab { glab in
            let otherUser = GitLabAuthenticatedUser(id: 999, username: "author")
            await #expect(throws: GlabError.notAuthenticated) {
                try await glab.mergeMergeRequest(projectID: 34, iid: 12, headSHA: sha, host: host, expectedUser: otherUser, shouldProceed: { true })
            }
        }
    }

    @Test func cancelsBeforeMergeWhenAutomationWasDisabledDuringRecheck() async throws {
        try await withFakeGlab { glab in
            let user = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: "author")
            await #expect(throws: CancellationError.self) {
                try await glab.mergeMergeRequest(
                    projectID: 34, iid: 12, headSHA: sha, host: host, expectedUser: user,
                    shouldProceed: { false }
                )
            }
        }
    }

    @Test func zeroApprovalRulesAndUnknownRuleStatesStayDistinguishable() throws {
        let decoder = JSONDecoder()
        let noRules = try decoder.decode(GitLabMergeRequestApprovalState.self, from: Data(#"{"rules":[]}"#.utf8))
        #expect(noRules.allRequiredRulesApproved)
        let unknown = try decoder.decode(GitLabMergeRequestApprovalState.self, from: Data(#"{"rules":[{"approvals_required":1}]}"#.utf8))
        #expect(!unknown.allRequiredRulesApproved)
    }

    @Test func marksOnlyTheCurrentOwnDraftReadyUsingTheDocumentedCLIAction() async throws {
        try await withReadyGlab(expectWrites: 1) { glab, _ in
            let updated = try await glab.markMergeRequestReady(projectID: 34, iid: 12, headSHA: sha,
                host: host, expectedUser: .init(id: 7, username: "author"), shouldProceed: { true })
            #expect(updated.draft == false && updated.sha == sha && updated.author.id == 7)
        }
    }

    @Test func markingAnAlreadyReadyOwnMRIsIdempotent() async throws {
        try await withReadyGlab(overrides: ["draft": false]) { glab, _ in
            let updated = try await glab.markMergeRequestReady(projectID: 34, iid: 12, headSHA: sha,
                host: host, expectedUser: .init(id: 7, username: "author"), shouldProceed: { true })
            #expect(updated.draft == false)
        }
    }

    @Test(arguments: ["foreign", "closed", "head"])
    func readyActionRejectsChangedOwnershipStateOrHead(reason: String) async throws {
        let overrides: [String: Any] = switch reason {
        case "foreign": ["author": ["id": 8, "username": "someone_else", "name": "Other Author"]]
        case "closed": ["state": "closed"]
        default: ["sha": String(repeating: "b", count: 40)]
        }
        try await withReadyGlab(overrides: overrides) { glab, _ in
            await #expect(throws: CancellationError.self) {
                _ = try await glab.markMergeRequestReady(projectID: 34, iid: 12, headSHA: sha,
                    host: host, expectedUser: .init(id: 7, username: "author"), shouldProceed: { true })
            }
        }
    }

    @Test func readyActionRejectsTheSameUsernameWithAnotherAccountID() async throws {
        try await withReadyGlab { glab, _ in
            await #expect(throws: GlabError.notAuthenticated) {
                _ = try await glab.markMergeRequestReady(projectID: 34, iid: 12, headSHA: sha,
                    host: host, expectedUser: .init(id: 999, username: "author"), shouldProceed: { true })
            }
        }
    }

    @Test func readyActionHonorsTheCallersFinalFence() async throws {
        try await withReadyGlab { glab, _ in
            await #expect(throws: CancellationError.self) {
                _ = try await glab.markMergeRequestReady(projectID: 34, iid: 12, headSHA: sha,
                    host: host, expectedUser: .init(id: 7, username: "author"), shouldProceed: { false })
            }
        }
    }

    @Test func accountRoundTripDuringTheReadyPreflightCannotWrite() async throws {
        try await withReadyGlab(gateRead: true) { glab, directory in
            let release = directory.appending(path: "release")
            let task = Task { try await glab.markMergeRequestReady(projectID: 34, iid: 12, headSHA: sha,
                host: host, expectedUser: .init(id: 7, username: "author"), shouldProceed: { true }) }
            defer { task.cancel(); try? Data().write(to: release) }
            let entered = directory.appending(path: "entered")
            for _ in 0..<200 where !FileManager.default.fileExists(atPath: entered.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(FileManager.default.fileExists(atPath: entered.path))
            glab.currentUsername = "other"
            glab.currentUsername = "author"
            try Data().write(to: release)
            await #expect(throws: GlabError.notAuthenticated) { _ = try await task.value }
        }
    }

    @Test func readyActionRequiresLiveConfirmationAfterTheWrite() async throws {
        try await withReadyGlab(resultStillDraft: true, expectWrites: 1) { glab, _ in
            await #expect(throws: (any Error).self) {
                _ = try await glab.markMergeRequestReady(projectID: 34, iid: 12, headSHA: sha,
                    host: host, expectedUser: .init(id: 7, username: "author"), shouldProceed: { true })
            }
        }
    }

    private func withReadyGlab(
        overrides: [String: Any] = [:], resultStillDraft: Bool = false, gateRead: Bool = false,
        expectWrites: Int = 0, _ body: (GlabService, URL) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var request: [String: Any] = ["project_id": 34, "iid": 12,
            "author": ["id": 7, "username": "author", "name": "Author"], "title": "Draft: Sample MR",
            "web_url": "https://\(host)/group/repo/-/merge_requests/12", "state": "opened", "draft": true,
            "sha": sha, "source_project_id": 34, "source_branch": "feature", "target_branch": "main", "labels": []]
        for (key, value) in overrides { request[key] = value }
        try JSONSerialization.data(withJSONObject: request).write(to: directory.appending(path: "mr.json"))
        request["draft"] = resultStillDraft
        request["title"] = "Sample MR"
        try JSONSerialization.data(withJSONObject: request).write(to: directory.appending(path: "ready.json"))
        if gateRead { try Data().write(to: directory.appending(path: "gate")) }
        let executable = directory.appending(path: "glab")
        try Data("""
        #!/bin/sh
        set -eu
        root="$(dirname "$0")"
        case "$*" in
          'api /user --hostname \(host)')
            printf 'x' >> "$root/user-checks"
            printf '%s' '{"id":7,"username":"author"}' ;;
          'api /projects/34/merge_requests/12 --hostname \(host)')
            if [ -f "$root/gate" ]; then
              touch "$root/entered"
              while [ ! -f "$root/release" ]; do sleep 0.01; done
            fi
            cat "$root/mr.json" ;;
          'mr update 12 --ready --yes --repo https://\(host)/group/repo')
            test -s "$root/user-checks"
            printf '%s\\n' "$*" >> "$root/writes"
            cp "$root/ready.json" "$root/mr.json"
            printf '%s' 'Merge request is ready' ;;
          *) printf '%s' 'Unexpected fake glab command' >&2; exit 20 ;;
        esac
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let glab = GlabService()
        glab.glabPath = executable
        glab.resolvedHost = host
        glab.currentUsername = "author"
        try await body(glab, directory)
        let writes = (try? String(contentsOf: directory.appending(path: "writes"), encoding: .utf8)) ?? ""
        #expect(writes.split(separator: "\n").count == expectWrites)
    }

    private func withFakeGlab(
        expectMerge: Bool = false,
        workItemRelations: Bool = false,
        _ body: (GlabService) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "glab")
        let request = """
        {"project_id":34,"iid":12,"author":{"id":7,"username":"author","name":"Author A"},
        "title":"Sample MR","description":"Related to #19","web_url":"https://\(host)/group/repo/-/merge_requests/12","state":"opened",
        "draft":false,"sha":"\(sha)","source_project_id":34,"source_branch":"feature",
        "target_project_id":34,"target_branch":"release/next+patch","detailed_merge_status":"mergeable",
        "has_conflicts":false,"labels":["auto merge"],"blocking_discussions_resolved":true,
        "head_pipeline":{"status":"success","sha":"\(sha)"},"user":{"can_merge":true}}
        """
        let alice = #"{"id":8,"username":"alice","name":"Alice","state":"active","avatar_url":"https://\#(host)/uploads/alice.png"}"#
        let bob = #"{"id":9,"username":"bob","name":"Bob"}"#
        let charlie = #"{"id":11,"username":"charlie","name":"Charlie","state":"active"}"#
        try Data("""
        #!/bin/sh
        set -eu
        case "$*" in
          'api /user --hostname \(host)')
            printf 'x' >> "$0-user-checks"
            printf '%s' '{"id":7,"username":"author"}'
            ;;
          'api /merge_requests?scope=created_by_me&state=opened&with_merge_status_recheck=true&per_page=100 --hostname \(host) --paginate')
            printf '%s\\n' '[\(request)]' '[\(request.replacingOccurrences(of: "\"iid\":12", with: "\"iid\":13"))]'
            ;;
          'api /projects/34/merge_requests/12 --hostname \(host)')
            if test -f "$0-charlie-added"; then
              printf '%s' '\(request.dropLast()),"reviewers":[\(bob),\(alice),\(charlie)]}'
            elif test -f "$0-reviewer-added"; then
              printf '%s' '\(request.dropLast()),"reviewers":[\(bob),\(alice)]}'
            else
              printf '%s' '\(request.dropLast()),"reviewers":[\(bob)]}'
            fi
            ;;
          'api /projects/34/users?search=a%2Bb%20%26&per_page=30 --hostname \(host)'|'api /projects/34/users?per_page=100 --hostname \(host)')
            printf '%s' '[\(charlie),\(alice),{"id":10,"username":"blocked","name":"Blocked","state":"blocked"}]'
            ;;
          'api /projects/34/events?sort=desc&per_page=100 --hostname \(host)')
            printf '%s' '[{"author_id":9},{"author_id":8},{"author_id":8},{"author_id":11}]'
            ;;
          'api /users/8 --hostname \(host)')
            printf '%s' '\(alice)'
            ;;
          'api /users/11 --hostname \(host)')
            printf '%s' '\(charlie)'
            ;;
          'api graphql --hostname \(host) --raw-field query='*'reviewerUsernames: [$username0, $username1], operationMode: $mode'*' --raw-field projectPath=group/repo --raw-field iid=12 --raw-field username0=alice --raw-field username1=charlie --raw-field mode=APPEND')
            touch "$0-reviewer-added" "$0-charlie-added"
            printf '%s\\n' APPEND >> "$0-reviewer-writes"
            printf '%s' '{"data":{"mergeRequestSetReviewers":{"mergeRequest":{"iid":"12"},"errors":[]}}}'
            ;;
          'api graphql --hostname \(host) --raw-field query='*'reviewerUsernames: [$username], operationMode: $mode'*' --raw-field projectPath=group/repo --raw-field iid=12 --raw-field username=alice --raw-field mode='*)
            mode="${14#mode=}"
            case "$mode" in
              APPEND) touch "$0-reviewer-added" ;;
              REMOVE) rm "$0-reviewer-added" ;;
              *) exit 21 ;;
            esac
            printf '%s\\n' "$mode" >> "$0-reviewer-writes"
            printf '%s' '{"data":{"mergeRequestSetReviewers":{"mergeRequest":{"iid":"12"},"errors":[]}}}'
            ;;
          'api /projects/34/merge_requests/12/approval_state --hostname \(host)')
            printf '%s' '{"rules":[{"approvals_required":1,"approved":true},{"approvals_required":0,"approved":false}]}'
            ;;
          'api /projects/34/merge_requests/12/approvals --hostname \(host)')
            printf '%s' '{"project_id":34,"iid":12,"approvals_required":2,"approvals_left":1,"approved_by":[{"user":{"id":7,"username":"reviewer"}}]}'
            ;;
          'api /projects/34/merge_requests/12/closes_issues --hostname \(host) --paginate')
            printf '%s\\n' '[{"id":101,"iid":42,"title":"Prevent duplicate retries","web_url":"https://\(host)/other/project/-/issues/42"}]' '[{"id":"PAY-73","title":"Export date"}]'
            ;;
          'api /projects/34/merge_requests/12/related_issues --hostname \(host) --paginate')
            printf '%s' '[{"id":102,"iid":19,"project_id":34,"title":"Handle a related workflow"}]'
            ;;
          'api graphql --hostname \(host) --raw-field query=query MergeTetherWorkItems'*' --raw-field projectPath=group/repo --raw-field iid=12')
            if \(workItemRelations ? "true" : "false"); then
              printf '%s' '{"data":{"project":{"mergeRequest":{"workItemRelations":{"nodes":[{"linkType":"RELATED","workItem":{"iid":"19","title":"Handle the workflow","webUrl":"https://\(host)/group/repo/-/work_items/19","description":"Implement the checked workflow"}}]}}}}}'
            else
              printf '%s' '{"errors":[{"message":"Field workItemRelations does not exist"}]}'
            fi
            ;;
          'api /projects/34/merge_requests?state=opened&scope=all&per_page=100 --hostname \(host) --paginate')
            printf '%s' '[\(request)]'
            ;;
          'api /projects/34/merge_requests?state=all&scope=all&source_branch=release%2Fnext%2Bpatch&per_page=100 --hostname \(host) --paginate'|'api /projects/34/merge_requests/12/blocks?per_page=100 --hostname \(host) --paginate')
            printf '%s' '[]'
            ;;
          'api /projects/34 --hostname \(host)')
            printf '%s' '{"default_branch":"main","only_allow_merge_if_all_discussions_are_resolved":true}'
            ;;
          'api /projects/group%2Frepo --hostname \(host)')
            printf '%s' '{"id":34,"path_with_namespace":"group/repo"}'
            ;;
          'api /projects/34/merge_requests/12/discussions?per_page=100 --hostname \(host) --paginate')
            printf '%s\\n' '[{"notes":[{"resolvable":false},{"resolvable":true,"resolved":true}]}]' '[{"notes":[{"resolvable":true}]}]'
            ;;
          'api /projects/34/repository/branches/release%2Fnext%2Bpatch --hostname \(host)')
            printf '%s' '{"commit":{"id":"\(sha)"}}'
            ;;
          'api /projects/34/merge_requests/12/merge --hostname \(host) --method PUT --raw-field sha=\(sha)')
            test "$(cat "$0-user-checks")" = 'xx'
            touch "$0-merged"
            printf '%s' '{"project_id":34,"iid":12,"state":"merged"}'
            ;;
          *) printf '%s' 'Unexpected glab command' >&2; exit 20 ;;
        esac
        """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let glab = GlabService()
        glab.glabPath = executable
        glab.resolvedHost = host
        glab.currentUsername = "author"
        try await body(glab)
        #expect(FileManager.default.fileExists(atPath: executable.path + "-merged") == expectMerge)
    }
}

extension GlabMergeRequestAPITests {
    @Test(arguments: ["assigned", "missingAssignees", "differentHead", "retargeted", "differentAuthor"])
    func duplicateOwnershipListingsPreserveOnlyMatchingMergeQueueEvidence(_ scenario: String) async throws {
        let suite = "OwnedQueueEvidence.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.treatAssignedMergeRequestsAsOwn = true
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: host, username: "alice")
        glab.ownershipSettings = settings
        let original = assignmentRequest(iid: 12, authored: true)
        var duplicate = try #require(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
        duplicate["merge_when_pipeline_succeeds"] = true
        duplicate["labels"] = ["other-response"]
        if scenario == "missingAssignees" { duplicate["assignees"] = nil }
        if scenario == "differentHead" { duplicate["sha"] = String(repeating: "f", count: 40) }
        if scenario == "retargeted" { duplicate["target_branch"] = "release" }
        if scenario == "differentAuthor" { duplicate["author"] = ["id": 4, "username": "other", "name": "Other"] }
        var unassigned = duplicate
        unassigned["iid"] = 13
        unassigned["web_url"] = "https://\(host)/group/repo/-/merge_requests/13"
        unassigned["assignees"] = nil
        gitlab.handler = { call in
            if call.endpoint.contains("scope=created_by_me") { return InMemoryGitLab.output("[\(original)]") }
            if call.endpoint.contains("assignee_id=8") { return try InMemoryGitLab.json([duplicate, unassigned]) }
            return try gitlab.unexpected(call)
        }

        let owned = try await glab.fetchOwnedMergeRequests(userID: 8, host: host)

        #expect(owned.map(\.iid) == [12])
        #expect(owned.first?.labels == [])
        #expect(owned.first?.hasQueuedMerge == ["assigned", "missingAssignees"].contains(scenario))
    }
}
