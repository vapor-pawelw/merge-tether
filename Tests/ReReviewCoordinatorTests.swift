import Foundation
import Testing
@testable import MergeTether

@MainActor
struct ReReviewCoordinatorTests {
    @Test(arguments: ["fresh", "held", "answered"])
    func standaloneReviewChecksTheSameProductDecisionAsAuthorFeedback(_ scenario: String) async throws {
        // given
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = true
        let target = f.context.target
        try #require(f.settings.bindAuthenticatedAccount(.init(host: target.host, username: "me", userID: 3)))
        let head = String(repeating: "a", count: 40)
        let base = String(repeating: "b", count: 40)
        f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: #""sha":"head""#, with:
            #""sha":"\#(head)","diff_refs":{"head_sha":"\#(head)","base_sha":"\#(base)"}"#))
        let request = try f.request()
        let threads = try f.discussions()
        let question = ReReviewAssessment(notes: [try BusinessDecisionFixture.note(40)])
        var decisionID: UUID?
        if scenario != "fresh" {
            _ = try f.settings.reconcileBusinessDecisions(question, for: target, request: request, discussions: threads)
            if scenario == "answered" {
                let record = try #require(f.settings.businessDecisions(for: target).first)
                var selection = BusinessDecision.Selection()
                selection.choice = .option(0)
                let answered = try #require(record.answering(selection))
                try #require(f.settings.agentContexts.saveDecisions([answered], for: record.key))
                decisionID = answered.id
            }
        }
        var checks = 0
        let coordinator = f.coordinator(verify: { input, _, _ in
            checks += 1
            #expect(input.businessDecisions.first?.id == decisionID)
            if scenario == "fresh" { return question }
            return .init(notes: [.init(noteID: 40, state: .addressed, reason: "Verified correction and public reply.",
                appliedBusinessDecisionID: input.businessDecisions.first?.id)])
        })
        defer { coordinator.reset() }
        // when
        if scenario == "held" {
            let record = try #require(f.settings.businessDecisions(for: target).first)
            try #require(f.settings.agentContextVerifications.reserveDecision(record))
            await coordinator.refresh(for: request, feedback: try f.feedback(), draftCount: 0,
                context: f.context, user: f.user, discussions: threads)
            #expect(!coordinator.isVerifying)
            #expect(checks == 0)
            f.settings.agentContextVerifications.releaseDecision(record)
        }
        await coordinator.refresh(for: request, feedback: try f.feedback(), draftCount: 0,
            context: f.context, user: f.user, discussions: threads)
        let deadline = ContinuousClock.now + .seconds(3)
        while coordinator.isVerifying && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        // then
        #expect(checks == 1)
        #expect(f.settings.pendingBusinessNotes(for: target) == (scenario == "answered" ? [] : [40]))
        #expect(f.gitlab.text("requested").isEmpty == (scenario != "answered"))
    }

    @Test(arguments: [true, false])
    func reReviewWaitsForMatchingAuthorAssessmentAndOnlyFallsBackWithoutAResult(_ authorSucceeds: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.settings.automation.autoVerifyReReview = true
        let request = try fixture.request()
        let discussions = try fixture.discussions()
        let fingerprint = try fixture.fingerprint()
        let activeFingerprint = try #require(ReviewVerdict.fingerprint(GitLabMergeRequestDiscussion.activeForReview(discussions)))
        let feedback = try fixture.feedback()
        let verified = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed,
            reason: "Current remote code and the published reply address this feedback.")])
        var authorInFlight = true
        var authorAssessment: ReReviewAssessment?
        var standaloneCalls = 0
        let coordinator = ReReviewCoordinator(settings: fixture.settings, glab: fixture.glab,
            canAutomate: { _ in true }, verify: { _, _, _ in
                standaloneCalls += 1
                return verified
            }, authorFeedbackAssessment: { _, _ in authorAssessment },
            authorFeedbackAssessmentInFlight: { candidate, full, active in
                authorInFlight && candidate.sha == request.sha && full == fingerprint && active == activeFingerprint
            })
        defer { coordinator.reset() }

        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0,
            context: fixture.context, user: fixture.user, discussions: discussions)

        #expect(coordinator.status(for: fixture.context, authorID: fixture.user.id).state == .checking)
        #expect(!coordinator.isVerifying)
        #expect(fixture.gitlab.text("requested").isEmpty)

        authorInFlight = false
        if authorSucceeds { authorAssessment = verified }
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0,
            context: fixture.context, user: fixture.user, discussions: discussions)
        try await fixture.gitlab.waitFor("requested")

        #expect(standaloneCalls == (authorSucceeds ? 0 : 1))
        #expect(fixture.gitlab.text("requested") == "review\n")
    }

    @Test func anInFlightAuthorAssessmentForThePreviousDiscussionDoesNotDelayReReview() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.settings.automation.autoVerifyReReview = true
        let oldFingerprint = try fixture.fingerprint()
        fixture.gitlab.write("discussions", Fixture.discussionsJSON.replacingOccurrences(of: "Please fix", with: "Please fix the missing assertion"))
        let coordinator = ReReviewCoordinator(settings: fixture.settings, glab: fixture.glab,
            canAutomate: { _ in true }, verify: { _, _, _ in
                fixture.gitlab.write("verified-edited-discussion")
                return .init(notes: [.init(noteID: 40, state: .blocking, reason: "An assertion remains missing.")])
            }, authorFeedbackAssessmentInFlight: { _, currentFingerprint, _ in currentFingerprint == oldFingerprint })
        defer { coordinator.reset() }

        await coordinator.refresh(for: try fixture.request(), feedback: try fixture.feedback(), draftCount: 0,
            context: fixture.context, user: fixture.user)
        try await fixture.gitlab.waitFor("verified-edited-discussion")

        #expect(fixture.gitlab.text("requested").isEmpty)
    }

    @Test(arguments: [ReReviewAssessment.Note.State.uncertain, .blocking])
    func currentAuthorAssessmentSupersedesAnOlderStandaloneVerdict(_ initialState: ReReviewAssessment.Note.State) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.settings.automation.autoVerifyReReview = true
        var authorAssessment: ReReviewAssessment?
        let coordinator = ReReviewCoordinator(settings: fixture.settings, glab: fixture.glab,
            canAutomate: { _ in true },
            verify: { _, _, _ in
                .init(notes: [.init(noteID: 40, state: initialState, reason: "The earlier check could not establish readiness.")])
            },
            authorFeedbackAssessment: { _, _ in authorAssessment })
        defer { coordinator.reset() }
        let request = try fixture.request()
        let feedback = try fixture.feedback()

        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: fixture.context, user: fixture.user)
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.isVerifying {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(coordinator.status(for: fixture.context, authorID: fixture.user.id).state?.hasConcreteConcerns == true)

        authorAssessment = .init(notes: [.init(noteID: 40, state: .addressed,
            reason: "Current remote code and the published reply address this feedback.")])
        for _ in 0..<2 {
            await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: fixture.context, user: fixture.user)
        }

        #expect(coordinator.status(for: fixture.context, authorID: fixture.user.id).state == nil)
        #expect(fixture.gitlab.text("requested") == "review\n")
    }

    @Test func aConcreteUncertaintyCannotBeManuallyConfirmed() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.settings.automation.autoVerifyReReview = true
        let coordinator = fixture.coordinator(sharedAssessment: .init(notes: [
            .init(noteID: 40, state: .uncertain, reason: "The required behavior cannot yet be verified.")
        ]))
        await coordinator.refresh(for: try fixture.request(), feedback: try fixture.feedback(), draftCount: 0,
            context: fixture.context, user: fixture.user)
        let state = try #require(coordinator.status(for: fixture.context, authorID: fixture.user.id).state)
        try #require(state.hasConcreteConcerns)

        let result = await coordinator.confirm(fixture.context, user: fixture.user, head: "head",
            fingerprint: try fixture.fingerprint())

        #expect(!state.canConfirm)
        #expect(result == .ignored)
        #expect(fixture.gitlab.text("requested").isEmpty)
    }

    @Test func aFailedVerifierRecoversOnAPollAfterCooldown() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.settings.automation.autoVerifyReReview = true
        var time = Date()
        var attempts = 0
        let coordinator = ReReviewCoordinator(settings: fixture.settings, glab: fixture.glab,
            canAutomate: { _ in true }, verify: { _, _, _ in
                attempts += 1
                if attempts == 1 { throw ReReviewVerifier.VerificationError.failed }
                return .init(notes: [.init(noteID: 40, state: .addressed, reason: "Verified the current correction.")])
            }, now: { time })
        defer { coordinator.reset() }
        let request = try fixture.request()
        let feedback = try fixture.feedback()

        func poll() async throws {
            await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: fixture.context, user: fixture.user)
            let deadline = ContinuousClock.now + .seconds(5)
            while coordinator.isVerifying {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        try await poll()
        #expect(coordinator.status(for: fixture.context, authorID: fixture.user.id).state == .failed)
        try await poll()
        #expect(attempts == 1)
        #expect(fixture.gitlab.text("requested").isEmpty)

        time.addTimeInterval(ReadOnlyAssessmentRetry.cooldown)
        try await poll()
        try await poll()
        #expect(attempts == 2)
        #expect(fixture.gitlab.text("requested") == "review\n")
    }

    @Test(arguments: ["current", "head", "discussion", "settings", "resolved"])
    func presentationOnlyUsesTheCurrentReReviewContext(_ change: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = true
        let coordinator = f.coordinator(verify: { _, _, _ in
            .init(notes: [.init(noteID: 40, state: .blocking, reason: "The merge condition is unmet")])
        })
        defer { coordinator.reset() }
        await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0, context: f.context, user: f.user)
        let deadline = ContinuousClock.now + .seconds(3)
        while coordinator.isVerifying, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        if change == "head" { f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: #""sha":"head""#, with: #""sha":"later""#)) }
        if change == "settings" { f.settings.automation.autoVerifyReReview = false }

        if change == "resolved" { f.gitlab.write("discussions", Fixture.discussionsJSON.replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#)) }
        let status = coordinator.currentStatus(for: f.context, request: try f.request(),
            fingerprint: change == "discussion" ? "later-discussion" : try f.fingerprint(),
            activeFingerprint: ReviewVerdict.fingerprint(GitLabMergeRequestDiscussion.activeForReview(try f.discussions())), authorID: f.user.id)

        #expect((status.state?.hasConcreteConcerns == true) == (change == "current"))
    }

    @Test(arguments: ["current", "head", "title", "discussion", "resolved", "settings", "account"])
    func discussionFeedbackRetainsTheCurrentStandaloneVerdictAfterReReviewWasRequested(_ change: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = true
        let coordinator = f.coordinator(verify: { _, _, _ in
            .init(notes: [.init(noteID: 40, state: .addressed, reason: "Verified the current correction.")])
        })
        defer { coordinator.reset() }

        await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0, context: f.context, user: f.user)
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.isVerifying {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(f.gitlab.text("requested") == "review\n")

        if change == "head" { f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: #""sha":"head""#, with: #""sha":"later""#)) }
        if change == "title" { f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: #""title":"Fix""#, with: #""title":"Changed""#)) }
        if change == "resolved" { f.gitlab.write("discussions", Fixture.discussionsJSON.replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#)) }
        if change == "settings" { f.settings.automation.autoVerifyReReview = false }
        let context = change == "account"
            ? ReReviewCoordinator.Context(host: f.context.host, username: "other", revision: f.context.revision, projectID: 1, iid: 2)
            : f.context
        let assessment = coordinator.discussionAssessment(for: try f.request(),
            fingerprint: change == "discussion" ? "different comment text" : try f.fingerprint(),
            activeFingerprint: try #require(ReviewVerdict.fingerprint(GitLabMergeRequestDiscussion.activeForReview(f.discussions()))),
            context: context)

        #expect(assessment?.notes.first?.state == (change == "current" ? .addressed : nil))
    }

    @Test func withdrawnFeedbackDoesNotKeepAnOldReReviewBlockerAfterEligibilityEnds() async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = true
        let coordinator = f.coordinator(verify: { _, _, _ in
            .init(notes: [.init(noteID: 40, state: .blocking, reason: "The merge condition is unmet")])
        })
        defer { coordinator.reset() }
        await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0, context: f.context, user: f.user)
        let deadline = ContinuousClock.now + .seconds(3)
        while coordinator.isVerifying, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(coordinator.status(for: f.context, authorID: f.user.id).state?.hasConcreteConcerns == true)
        f.gitlab.write("reviewers", "[]")
        f.gitlab.write("discussions", "[]")

        await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0, context: f.context, user: f.user)

        #expect(coordinator.status(for: f.context, authorID: f.user.id).state == nil)
    }

    @Test(arguments: ["/projects/1/merge_requests/2/reviewers?per_page=100",
                      "/projects/1/merge_requests/2/approvals", "/users/8"])
    func temporaryReviewerEvidenceFailureRecoversOnTheNextPoll(_ endpoint: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = true
        f.gitlab.write("discussions", "[]")
        let handler = try #require(f.gitlab.handler)
        var failRead = true
        f.gitlab.handler = { call in
            if failRead, call.endpoint == endpoint {
                return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1)
            }
            return try await handler(call)
        }
        var verifications = 0
        let coordinator = f.coordinator(verify: { _, _, _ in
            verifications += 1
            return .init(notes: [])
        })
        defer { coordinator.reset() }
        let request = try f.request()
        let feedback = try f.feedback()

        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        #expect(coordinator.status(for: f.context, authorID: f.user.id).state == .failed)
        #expect(verifications == 0 && f.gitlab.text("requested").isEmpty)
        #expect(f.settings.reReviewReceipts.isEmpty)

        failRead = false
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.isVerifying {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)

        #expect(verifications == 1)
        #expect(f.gitlab.text("requested") == "review\n")
        let receipt = try #require(f.settings.reReviewReceipts.values.first)
        #expect(f.settings.reReviewReceipts.count == 1 && receipt.requested == true && !receipt.unconfirmed)
    }

    @Test(arguments: [false, true])
    func localAutomationDesignationSuppressesHumanReReviewUntilRemoved(_ automatic: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = automatic
        try f.declareAutomationAuthor()
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed,
            reason: "The technical correction and substantive author reply are verified.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        let request = try f.request()
        let feedback = try f.feedback()
        let fingerprint = try f.fingerprint()

        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        _ = await coordinator.confirm(f.context, user: f.user, head: "head", fingerprint: fingerprint)

        #expect(f.gitlab.text("requested").isEmpty)
        #expect(f.settings.reReviewReceipts.isEmpty)
        #expect(!f.gitlab.requests.contains { $0.endpoint == "/users/8" })
        #expect(coordinator.status(for: f.context, authorID: f.user.id).state?.canConfirm != true)
        f.settings.reviewParticipationPreferences = .init()
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        if !automatic {
            let result = await coordinator.confirm(f.context, user: f.user, head: "head", fingerprint: fingerprint)
            #expect(result == .confirmed)
        }
        #expect(f.gitlab.text("requested") == "review\n")
        #expect(coordinator.status(for: f.context, authorID: f.user.id).requested)
    }

    @Test(arguments: ["host", "account"])
    func localAutomationDesignationDoesNotSuppressAnotherScope(_ other: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = true
        try f.declareAutomationAuthor(host: other == "host" ? "other.example.test" : f.context.host,
            username: other == "account" ? "other" : "me")
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed,
            reason: "The technical correction and substantive author reply are verified.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0, context: f.context, user: f.user)
        #expect(f.gitlab.text("requested") == "review\n")
    }

    @Test(arguments: [false, true])
    func localAutomationDesignationDuringIdentityReadStopsReReview(_ automatic: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = automatic
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed,
            reason: "The technical correction and substantive author reply are verified.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        let request = try f.request()
        let feedback = try f.feedback()
        let fingerprint = try f.fingerprint()
        if !automatic {
            await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        }
        var changed = false
        f.gitlab.beforeCommand = { call in
            guard !changed, call.endpoint == "/users/8" else { return }
            try f.declareAutomationAuthor()
            changed = true
        }
        if automatic {
            await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        } else {
            _ = await coordinator.confirm(f.context, user: f.user, head: "head", fingerprint: fingerprint)
        }
        #expect(changed)
        #expect(f.gitlab.text("requested").isEmpty)
        #expect(f.settings.reReviewReceipts.isEmpty)
    }

    @Test(arguments: [false, true])
    func anAbsentCommenterIsNotAReReviewRecipientEvenWhenTheirTechnicalFeedbackIsAddressed(_ automatic: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = automatic
        f.gitlab.write("reviewers", "[]")
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed,
            reason: "The technical correction and substantive author reply are verified.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        let request = try f.request()
        let feedback = try f.feedback()
        let fingerprint = try f.fingerprint()
        #expect(f.settings.reviewParticipationPreferences.entries.isEmpty)

        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        let beforeConfirmation = coordinator.status(for: f.context, authorID: f.user.id)
        #expect(beforeConfirmation.state?.canConfirm != true)
        let result = await coordinator.confirm(f.context, user: f.user, head: "head", fingerprint: fingerprint)

        #expect(result == .ignored)
        #expect(f.gitlab.text("requested").isEmpty)
        #expect(f.gitlab.requests.allSatisfy { $0.endpoint != "graphql" })
        #expect(f.settings.reReviewReceipts.isEmpty)
        #expect(!coordinator.status(for: f.context, authorID: f.user.id).requested)
    }

    @Test(arguments: [false, true])
    func addingACommenterToTheCurrentReviewerListRestoresOrdinaryReReviewEligibility(_ automatic: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = automatic
        f.gitlab.write("reviewers", "[]")
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed,
            reason: "The technical correction and substantive author reply are verified.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        let request = try f.request()
        let feedback = try f.feedback()
        let fingerprint = try f.fingerprint()
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        #expect(f.gitlab.text("requested").isEmpty)

        f.gitlab.write("reviewers", Fixture.assignedReviewersJSON)
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        if !automatic {
            #expect(coordinator.status(for: f.context, authorID: f.user.id).state == .manual)
            let result = await coordinator.confirm(f.context, user: f.user, head: "head", fingerprint: fingerprint)
            #expect(result == .confirmed)
        }

        #expect(f.gitlab.text("requested") == "review\n")
        #expect(f.gitlab.requests.filter { $0.endpoint == "graphql" }.allSatisfy {
            $0.arguments.contains { $0.contains("mergeRequestReviewerRereview") }
                && !$0.arguments.contains { $0.contains("mergeRequestSetReviewers") }
        })
        #expect(coordinator.status(for: f.context, authorID: f.user.id).requested)
    }

    @Test(arguments: [false, true], ["unapproved", "unreviewed", "review_started"])
    func aReviewerRemovedDuringAsynchronousPreparationIsHeldByTheFinalLiveMembershipCheck(_ automatic: Bool, state: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = automatic
        f.gitlab.write("reviewers", Fixture.assignedReviewersJSON.replacingOccurrences(of: "unapproved", with: state))
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed,
            reason: "The technical correction and substantive author reply are verified.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        let request = try f.request()
        let feedback = try f.feedback()
        let fingerprint = try f.fingerprint()
        if !automatic {
            await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
            #expect(coordinator.status(for: f.context, authorID: f.user.id).state == .manual)
        }
        var removed = false
        f.gitlab.beforeCommand = { call in
            if !removed && call.endpoint == "/user" {
                f.gitlab.write("reviewers", "[]")
                removed = true
            }
        }
        if automatic {
            await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        } else {
            _ = await coordinator.confirm(f.context, user: f.user, head: "head", fingerprint: fingerprint)
        }

        #expect(removed)
        #expect(f.gitlab.text("requested").isEmpty)
        #expect(f.gitlab.requests.allSatisfy { $0.endpoint != "graphql" })
        #expect(f.settings.reReviewReceipts.isEmpty)
        #expect(!coordinator.status(for: f.context, authorID: f.user.id).requested)
    }

    @Test(arguments: ["unreviewed", "review_started"])
    func removalDuringFinalParallelReadsCannotProduceAnAlreadyRequestedReceipt(_ state: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = true
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed, reason: "Verified technical correction and reply.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        var userReads = 0
        var draftReads = 0
        var removed = false
        f.gitlab.beforeCommand = { call in
            if call.endpoint == "/user" {
                userReads += 1
                if userReads == 2 {
                    f.gitlab.write("reviewers", Fixture.assignedReviewersJSON.replacingOccurrences(of: "unapproved", with: state))
                }
            }
            if call.endpoint.contains("/draft_notes?") {
                draftReads += 1
                if draftReads == 2 {
                    // Let concurrently launched metadata reads observe the earlier assignment.
                    for _ in 0..<8 { await Task.yield() }
                    f.gitlab.write("reviewers", "[]")
                    removed = true
                }
            }
        }
        let request = try f.request()
        let feedback = try f.feedback()
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        #expect(removed)
        #expect(f.gitlab.text("requested").isEmpty)
        #expect(f.settings.reReviewReceipts.isEmpty)
        let status = coordinator.status(for: f.context, authorID: f.user.id)
        #expect(!status.requested && !status.unconfirmed)
    }

    @Test(arguments: ["initial", "final"], ["disabled", "paused", "pendingReview"])
    func receiptShortcutsRecheckAdmissionAfterTheFreshReviewerRead(_ phase: String, change: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = true
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed, reason: "Verified technical correction and reply.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        var reviewerReads = 0
        var changed = false
        f.gitlab.beforeCommand = { call in
            guard call.endpoint.contains("/reviewers?") else { return }
            reviewerReads += 1
            guard reviewerReads == (phase == "initial" ? 2 : 3) else { return }
            f.gitlab.write("reviewers", Fixture.assignedReviewersJSON.replacingOccurrences(of: "unapproved", with: "unreviewed"))
            switch change {
            case "disabled": f.settings.automation.autoReReviewEnabled = false
            case "paused":
                var scope = f.settings.automation.scope
                scope[f.context.target] = .paused
                f.settings.automation.scope = scope
            default: f.settings.pendingCommentReviews.insert(f.context.target)
            }
            changed = true
        }
        let request = try f.request()
        let feedback = try f.feedback()
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        #expect(changed)
        #expect(f.settings.reReviewReceipts.isEmpty)
        #expect(f.gitlab.text("requested").isEmpty)
    }

    @Test(arguments: ["unapproved", "review_started"])
    func legacyUncertainReceiptAdoptsTheFirstHeadAndFencesItAcrossRestart(_ initialReviewerState: String) async throws {
        let f = try Fixture()
        defer { f.close() }
        let key = ReReviewReceipt.Key(host: f.context.host, authorID: f.user.id, projectID: 1, iid: 2, reviewerID: 8)
        f.settings.reReviewReceipts[key] = .init(noteID: 40, unconfirmed: true)
        let coordinator = f.coordinator()
        let request = try f.request()
        let feedback = try f.feedback()
        f.gitlab.write("reviewers", Fixture.assignedReviewersJSON.replacingOccurrences(of: "unapproved", with: initialReviewerState))
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)

        let reloaded = SettingsManager(defaults: f.defaults)
        let receipt = try #require(reloaded.reReviewReceipts[key])
        #expect(receipt.unconfirmed && receipt.requested != true)
        #expect(receipt.covers(noteID: 40, headSHA: "head"))
        #expect(!receipt.covers(noteID: 40, headSHA: "new-head"))
        let restarted = ReReviewCoordinator(settings: reloaded, glab: f.glab, canAutomate: { _ in true }, verify: { _, _, _ in
            Issue.record("Manual verification unexpectedly started an assistant")
            throw CancellationError()
        })
        await restarted.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        #expect(restarted.status(for: f.context, authorID: f.user.id).state == nil)
        #expect(reloaded.reReviewReceipts[key]?.unconfirmed == true)

        f.gitlab.write("reviewers", Fixture.assignedReviewersJSON)
        f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "head", with: "new-head"))
        await restarted.refresh(for: try f.request(), feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        #expect(restarted.status(for: f.context, authorID: f.user.id).state == .manual)
        #expect(f.gitlab.text("requested").isEmpty)

        let result = await restarted.confirm(f.context, user: f.user, head: "new-head", fingerprint: try f.fingerprint())
        #expect(result == .confirmed && f.gitlab.text("requested") == "review\n")
        #expect(reloaded.reReviewReceipts[key]?.headSHA == "new-head")
    }

    @Test(arguments: ["discussion", "partialDiscussion", "reviewers", "approvals", "account", "request", "missingHead", "changedHead"],
        [false, true])
    func invalidObservationKeepsTheLegacyUncertainFence(_ failure: String, alreadyAdopted: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        let key = ReReviewReceipt.Key(host: f.context.host, authorID: f.user.id, projectID: 1, iid: 2, reviewerID: 8)
        f.settings.reReviewReceipts[key] = .init(noteID: 40, unconfirmed: true)
        try #require(f.settings.save())
        let feedback = try f.feedback()
        let coordinator = f.coordinator()
        if alreadyAdopted {
            await coordinator.refresh(for: try f.request(), feedback: feedback, draftCount: 0, context: f.context, user: f.user)
            f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "head", with: "new-head"))
        }
        let request = try f.request()
        let original = try #require(f.gitlab.handler)
        f.gitlab.handler = { call in
            if call.endpoint.contains("/discussions?") {
                if failure == "discussion" { return InMemoryGitLab.output(code: 1) }
                if failure == "partialDiscussion" { return InMemoryGitLab.output("[[{}],") }
            }
            if (failure == "reviewers" && call.endpoint.contains("/reviewers?"))
                || (failure == "approvals" && call.endpoint.hasSuffix("/approvals")) {
                return InMemoryGitLab.output(code: 1)
            }
            if failure == "account", call.endpoint == "/user" {
                return InMemoryGitLab.output(#"{"id":4,"username":"me"}"#)
            }
            if failure == "request", call.endpoint == "/projects/1/merge_requests/2" {
                return InMemoryGitLab.output(code: 1)
            }
            return try await original(call)
        }
        if failure == "changedHead" {
            f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "head", with: "other-head"))
        } else if failure == "missingHead" {
            f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: #""sha":"head","#, with: ""))
        }

        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)

        let receipt = try #require(SettingsManager(defaults: f.defaults).reReviewReceipts[key])
        #expect(receipt.unconfirmed)
        #expect(receipt.covers(noteID: 40, headSHA: "head"))
        #expect(receipt.covers(noteID: 40, headSHA: "new-head") == !alreadyAdopted)
        #expect(f.settings.reReviewReceipts[key]?.covers(noteID: 40, headSHA: "new-head") == !alreadyAdopted)
        #expect(coordinator.status(for: f.context, authorID: f.user.id).state != .manual)
        #expect(f.gitlab.text("requested").isEmpty)
    }

    @Test(arguments: [false, true])
    func newHeadShowsOnlyItsOwnReReviewDecisionAndReceipts(_ unconfirmed: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        let coordinator = f.coordinator()
        defer { coordinator.reset() }
        let key = ReReviewReceipt.Key(host: f.context.host, authorID: f.user.id, projectID: 1, iid: 2, reviewerID: 8)
        f.settings.reReviewReceipts[key] = .init(noteID: 40, unconfirmed: unconfirmed,
            requested: unconfirmed ? nil : true, headSHA: "head")
        func currentStatus() throws -> ReReviewCoordinator.Status {
            let fingerprint = try f.fingerprint()
            return coordinator.currentStatus(for: f.context, request: try f.request(), fingerprint: fingerprint,
                activeFingerprint: fingerprint, authorID: f.user.id)
        }
        func refresh() async throws {
            await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0,
                context: f.context, user: f.user)
        }

        try await refresh()
        let original = try currentStatus()
        #expect(original.requested == !unconfirmed && original.unconfirmed == unconfirmed)

        f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "head", with: "second"))
        try await refresh()
        let pending = try currentStatus()
        let fingerprint = try f.fingerprint()
        #expect(pending.state == .manual && pending.fingerprint == fingerprint)
        #expect(!pending.requested && !pending.unconfirmed)

        // The card can receive a new revision before its asynchronous reviewer check catches up.
        f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "head", with: "third"))
        let changed = try currentStatus()
        #expect(changed.state == nil && changed.fingerprint == nil)
        #expect(!changed.requested && !changed.unconfirmed)

        // Even back at the original commit, the old request did not cover later feedback.
        f.gitlab.write("request", Fixture.requestJSON)
        f.gitlab.write("discussions", Fixture.discussionsJSON
            .replacingOccurrences(of: #""id":40"#, with: #""id":42"#)
            .replacingOccurrences(of: #""id":41"#, with: #""id":43"#))
        try await refresh()
        let moreFeedback = try currentStatus()
        #expect(moreFeedback.state == .manual)
        #expect(!moreFeedback.requested && !moreFeedback.unconfirmed)
        #expect(f.settings.reReviewReceipts[key]?.headSHA == "head")
        #expect(f.gitlab.text("requested").isEmpty)
    }

    @Test(arguments: [false, true])
    func receiptDisplayUsesCurrentMembershipWithoutDeletingItsJournal(_ unconfirmed: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        let key = ReReviewReceipt.Key(host: f.context.host, authorID: f.user.id, projectID: 1, iid: 2, reviewerID: 8)
        f.settings.reReviewReceipts[key] = .init(noteID: 40, unconfirmed: unconfirmed,
            requested: unconfirmed ? nil : true, headSHA: "head")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let saved = try encoder.encode(f.settings.reReviewReceipts)
        f.gitlab.write("reviewers", "[]")
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .addressed, reason: "Verified technical correction and reply.")])
        let coordinator = f.coordinator(sharedAssessment: assessment)
        let request = try f.request()
        let feedback = try f.feedback()
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        let absent = coordinator.status(for: f.context, authorID: f.user.id)
        #expect(!absent.requested && !absent.unconfirmed)
        let afterRemoval = try encoder.encode(f.settings.reReviewReceipts)
        #expect(afterRemoval == saved)

        f.gitlab.write("reviewers", Fixture.assignedReviewersJSON)
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0, context: f.context, user: f.user)
        let present = coordinator.status(for: f.context, authorID: f.user.id)
        #expect(present.requested == !unconfirmed && present.unconfirmed == unconfirmed)
        let afterReaddition = try encoder.encode(f.settings.reReviewReceipts)
        #expect(afterReaddition == saved && f.gitlab.text("requested").isEmpty)
        coordinator.reset()
        let reset = coordinator.status(for: f.context, authorID: f.user.id)
        #expect(!reset.requested && !reset.unconfirmed)
        let afterReset = try encoder.encode(f.settings.reReviewReceipts)
        #expect(afterReset == saved)
    }

    @Test(arguments: [false, true])
    func personalNoContactPreferenceExcludesAutomaticAndConfirmedReviewRequests(_ automatic: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = automatic
        f.settings.reviewParticipationPreferences.exclude(.init(host: f.context.host, entityID: 8, label: "@reviewer"), username: "me")
        let coordinator = f.coordinator()
        await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0, context: f.context, user: f.user)
        _ = await coordinator.confirm(f.context, user: f.user, head: "head", fingerprint: try f.fingerprint())
        #expect(f.gitlab.text("requested").isEmpty)
        #expect(f.settings.reReviewReceipts.values.allSatisfy { $0.requested != true && !$0.unconfirmed })
    }

    @Test(arguments: [false, true])
    func aSourceBoundOptOutIsNotReinvitedAfterAnAuthorAcknowledgement(_ automatic: Bool) async throws {
        let f = try Fixture()
        defer { f.close() }
        f.settings.automation.autoVerifyReReview = automatic
        f.gitlab.write("discussions", Fixture.discussionsJSON.replacingOccurrences(of: "Please fix", with: "Do not invite me to reviews"))
        let assessment = ReReviewAssessment(notes: [.init(noteID: 40, state: .informational, reason: "The participant declined reviews.",
            informationalAcknowledgementSafe: false, informationalPurpose: .other,
            reviewerOptOut: .init(sourceQuote: "Do not invite me to reviews"))])
        let coordinator = f.coordinator(verify: { _, _, _ in
            #expect(automatic)
            return assessment
        }, sharedAssessment: automatic ? nil : assessment)
        await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0, context: f.context, user: f.user)
        let deadline = ContinuousClock.now + .seconds(3)
        while coordinator.isVerifying, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        await coordinator.refresh(for: try f.request(), feedback: try f.feedback(), draftCount: 0, context: f.context, user: f.user)
        _ = await coordinator.confirm(f.context, user: f.user, head: "head", fingerprint: try f.fingerprint())
        #expect(f.gitlab.text("requested").isEmpty)
        #expect(f.settings.reReviewReceipts.values.allSatisfy { $0.requested != true && !$0.unconfirmed })
    }

    @Test func confirmedReviewIsDeduplicatedAcrossCoordinatorReplacement() async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator()
        let request = try fixture.request()
        let feedback = try fixture.feedback()
        let fingerprint = try fixture.fingerprint()
        await coordinator.refresh(for: request, feedback: feedback, draftCount: 0,
            context: fixture.context, user: fixture.user)
        #expect(coordinator.status(for: fixture.context, authorID: fixture.user.id).state == .manual)

        // when
        let result = await coordinator.confirm(fixture.context, user: fixture.user, head: "head", fingerprint: fingerprint)
        let replacement = fixture.coordinator()
        await replacement.refresh(for: request, feedback: feedback, draftCount: 0,
            context: fixture.context, user: fixture.user)
        let repeated = await replacement.confirm(fixture.context, user: fixture.user, head: "head", fingerprint: fingerprint)

        // then
        #expect(result == .confirmed && repeated == .ignored)
        #expect(fixture.gitlab.text("requested") == "review\n")
        #expect(replacement.status(for: fixture.context, authorID: fixture.user.id).requested)
        let receipt = try #require(fixture.settings.reReviewReceipts.values.first)
        #expect(receipt.covers(noteID: 40, headSHA: "head") && !receipt.unconfirmed)
    }

    @Test(arguments: ["head", "title", "discussion", "account-revision"])
    func confirmationCannotUseEvidenceFromAnEarlierContext(_ changed: String) async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.close() }
        let coordinator = fixture.coordinator()
        await coordinator.refresh(for: try fixture.request(), feedback: try fixture.feedback(), draftCount: 0,
            context: fixture.context, user: fixture.user)
        let fingerprint = try fixture.fingerprint()
        #expect(coordinator.status(for: fixture.context, authorID: fixture.user.id).state == .manual)
        switch changed {
        case "head": fixture.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "head", with: "new-head"))
        case "title": fixture.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "Fix", with: "Different scope"))
        case "discussion": fixture.gitlab.write("discussions", Fixture.discussionsJSON.replacingOccurrences(of: "Please fix", with: "New requirement"))
        default:
            fixture.glab.currentUsername = "other"
            fixture.glab.currentUsername = "me"
        }

        // when
        let result = await coordinator.confirm(fixture.context, user: fixture.user, head: "head", fingerprint: fingerprint)

        // then
        #expect(result == (changed == "account-revision" ? .ignored : .changed))
        #expect(fixture.gitlab.text("requested").isEmpty && fixture.settings.reReviewReceipts.isEmpty)
        if changed == "account-revision" {
            #expect(coordinator.status(for: fixture.context, authorID: fixture.user.id).state == nil)
        }
    }

    @Test func runtimeCancellationKeepsPublicationBaselineAndAllowsFreshVerificationAfterResume() async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.settings.automation.autoVerifyReReview = true
        let coordinator = fixture.coordinator(verify: { _, _, _ in
            if !fixture.gitlab.has("verified-once") {
                fixture.gitlab.write("verified-once")
                try await fixture.gitlab.waitFor("release-verifier")
            }
            return .init(notes: [.init(noteID: 40, state: .addressed, reason: "Verified correction")])
        })
        defer { coordinator.reset() }
        let request = try fixture.request()
        fixture.gitlab.write("discussions", Fixture.unansweredJSON)
        await coordinator.refresh(for: request, feedback: try fixture.feedback(), draftCount: 1,
            context: fixture.context, user: fixture.user)
        fixture.gitlab.write("discussions", Fixture.discussionsJSON)
        await coordinator.refresh(for: request, feedback: try fixture.feedback(), draftCount: 0,
            context: fixture.context, user: fixture.user)
        try await fixture.gitlab.waitFor("verified-once")
        #expect(coordinator.isVerifying)
        let baseline = fixture.settings.reReviewDraftBaselines[fixture.context.target]

        // when
        var paused = fixture.settings.automation.scope
        paused[fixture.context.target] = .paused
        coordinator.cancelRuntimePreparation(outsideScope: paused)
        fixture.gitlab.write("release-verifier")

        // then
        #expect(!coordinator.isVerifying)
        #expect(fixture.settings.reReviewDraftBaselines[fixture.context.target] == baseline)
        #expect(baseline == 0 && fixture.gitlab.text("requested").isEmpty)
        coordinator.cancelRuntimePreparation(outsideScope: fixture.settings.automation.scope)
        await coordinator.refresh(for: request, feedback: try fixture.feedback(), draftCount: 0,
            context: fixture.context, user: fixture.user)
        try await fixture.gitlab.waitFor("requested")
        #expect(fixture.gitlab.text("requested") == "review\n")
    }

    @Test func newAgentContextInvalidatesStandaloneReReviewAndItsLateAnswer() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.settings.automation.autoVerifyReReview = true
        let context = fixture.context
        try #require(fixture.settings.bindAuthenticatedAccount(fixture.user.account(on: context.host)))
        var inputs: [ReReviewVerifier.Input] = []
        let coordinator = fixture.coordinator { input, _, _ in
            inputs.append(input)
            if inputs.count == 1 {
                fixture.gitlab.write("first-verifier")
                try? await fixture.gitlab.waitFor("first-verifier-release")
                return .init(notes: [.init(noteID: 40, state: .addressed, reason: "Old answer")])
            }
            return .init(notes: [.init(noteID: 40, state: .blocking, reason: "The updated requirement is open")])
        }
        defer { coordinator.reset() }
        let request = try fixture.request()
        let fingerprint = try fixture.fingerprint()
        await coordinator.refresh(for: request, feedback: try fixture.feedback(), draftCount: 0,
            context: context, user: fixture.user)
        try await fixture.gitlab.waitFor("first-verifier")
        #expect(coordinator.verificationID(for: context) == inputs.first?.usageCorrelationID)
        try #require(fixture.settings.saveAgentContext("Review downside risk", for: context.target))
        #expect(await coordinator.retry(context, user: fixture.user))
        fixture.gitlab.write("first-verifier-release")
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.isVerifying {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(inputs.map(\.agentContext) == [nil, "Review downside risk"])
        let current = coordinator.discussionAssessment(for: request, fingerprint: fingerprint,
            activeFingerprint: fingerprint, context: context)
        #expect(current?.notes.first?.state == .blocking)
        #expect(fixture.gitlab.text("requested").isEmpty)
        try #require(fixture.settings.saveAgentContext("", for: context.target))
        #expect(coordinator.discussionAssessment(for: request, fingerprint: fingerprint,
            activeFingerprint: fingerprint, context: context) == nil)
    }

    @Test func restartReportsWhenItCannotRefreshTheMergeRequest() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.gitlab.handler = { _ in InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1) }
        let coordinator = fixture.coordinator()
        defer { coordinator.reset() }
        let restarted = await coordinator.retry(fixture.context, user: fixture.user)
        #expect(!restarted)
        #expect(!coordinator.isVerifying)
        #expect(fixture.gitlab.text("requested").isEmpty)
    }

    @Test func anAccountRoundTripDiscardsAndDrainsAnOldVerifierCompletion() async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.close() }
        fixture.settings.automation.autoVerifyReReview = true
        let coordinator = fixture.coordinator(verify: { _, _, _ in
            fixture.gitlab.write("verifier-entered")
            try await fixture.gitlab.waitFor("release-verifier")
            return .init(notes: [.init(noteID: 40, state: .addressed, reason: "Verified correction")])
        })
        defer { coordinator.reset() }
        var observations = 0
        coordinator.onChange = { _, _ in observations += 1 }
        await coordinator.refresh(for: try fixture.request(), feedback: try fixture.feedback(), draftCount: 0,
            context: fixture.context, user: fixture.user)
        try await fixture.gitlab.waitFor("verifier-entered")
        #expect(coordinator.isVerifying && observations > 0)
        let beforeSwitch = observations

        // when
        fixture.glab.currentUsername = "other"
        fixture.glab.currentUsername = "me"
        fixture.gitlab.write("release-verifier")
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.isVerifying, ContinuousClock.now < deadline { await Task.yield() }

        // then
        #expect(!coordinator.isVerifying && observations == beforeSwitch)
        #expect(coordinator.status(for: fixture.context, authorID: fixture.user.id).state == nil)
        #expect(fixture.gitlab.text("requested").isEmpty && fixture.settings.reReviewReceipts.isEmpty)
    }

    @MainActor private final class Fixture {
        let gitlab: InMemoryGitLab
        let glab: GlabService
        let settings: SettingsManager
        let defaults: UserDefaults
        let suite: String
        let context: ReReviewCoordinator.Context
        let user: GitLabAuthenticatedUser

        static let requestJSON = #"{"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},"title":"Fix","web_url":"https://gitlab.example.org/g/p/-/merge_requests/2","state":"opened","draft":false,"sha":"head","source_project_id":1,"source_branch":"fix","target_project_id":1,"target_branch":"main","labels":[]}"#
        static let assignedReviewersJSON = #"[{"user":{"id":8,"username":"reviewer"},"state":"unapproved"}]"#
        static let unansweredJSON = #"[{"id":"thread","notes":[{"id":40,"author":{"id":8,"username":"reviewer"},"body":"Please fix","system":false,"resolvable":true,"resolved":false}]}]"#
        static let discussionsJSON = #"[{"id":"thread","notes":[{"id":40,"author":{"id":8,"username":"reviewer"},"body":"Please fix","system":false,"resolvable":true,"resolved":false},{"id":41,"author":{"id":3,"username":"me"},"body":"Fixed and verified","system":false}]}]"#

        init() throws {
            let suite = "ReReviewCoordinatorTests.\(UUID())"
            self.suite = suite
            let gitlab = InMemoryGitLab()
            self.gitlab = gitlab
            let defaults = try #require(UserDefaults(suiteName: suite))
            self.defaults = defaults
            let settings = SettingsManager(defaults: defaults)
            self.settings = settings
            settings.automation.selectedAssistant = .codex
            settings.automation.packageDecision = .enabled
            settings.automation.autoReReviewEnabled = true
            settings.automation.autoVerifyReReview = false
            let glab = gitlab.service(host: "gitlab.example.org", username: "me")
            self.glab = glab
            context = .init(host: "gitlab.example.org", username: "me", revision: glab.accountRevision, projectID: 1, iid: 2)
            user = try JSONDecoder().decode(GitLabAuthenticatedUser.self, from: Data(#"{"id":3,"username":"me"}"#.utf8))
            gitlab.write("request", Self.requestJSON)
            gitlab.write("discussions", Self.discussionsJSON)
            gitlab.write("reviewers", Self.assignedReviewersJSON)
            let boundary = gitlab
            gitlab.handler = { call in
                switch call.endpoint {
                case "/user": return InMemoryGitLab.output(#"{"id":3,"username":"me"}"#)
                case "/projects/1/merge_requests/2": return try boundary.response("request")
                case let endpoint where endpoint.contains("/discussions?"): return try boundary.response("discussions")
                case let endpoint where endpoint.contains("/reviewers?"):
                    return try boundary.response("reviewers")
                case let endpoint where endpoint.contains("/draft_notes?"): return InMemoryGitLab.output("[]")
                case "/projects/1/merge_requests/2/approvals": return InMemoryGitLab.output(#"{"approved_by":[]}"#)
                case "/projects/1/merge_requests/2/raw_diffs": return InMemoryGitLab.output("diff")
                case "/users/8": return InMemoryGitLab.output(#"{"id":8,"username":"reviewer","bot":false,"state":"active"}"#)
                case "graphql":
                    let append = call.arguments.contains { $0.contains("mergeRequestSetReviewers") }
                    boundary.append("requested", append ? "append\n" : "review\n")
                    let mutation = append ? "mergeRequestSetReviewers" : "mergeRequestReviewerRereview"
                    return InMemoryGitLab.output("{\"data\":{\"\(mutation)\":{\"mergeRequest\":{\"iid\":\"2\"},\"errors\":[]}}}")
                default: return try boundary.unexpected(call)
                }
            }
        }

        func coordinator(verify: @escaping ReReviewCoordinator.Verify = { _, _, _ in
            Issue.record("Manual verification unexpectedly started an assistant")
            throw CancellationError()
        }, sharedAssessment: ReReviewAssessment? = nil) -> ReReviewCoordinator {
            .init(settings: settings, glab: glab, canAutomate: { _ in true }, verify: verify,
                authorFeedbackAssessment: { _, _ in sharedAssessment })
        }

        func request() throws -> GitLabMergeRequest {
            try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("request"))
        }

        func declareAutomationAuthor(host: String? = nil, username: String = "me") throws {
            let entry: [String: Any] = [
                "id": UUID().uuidString, "host": host ?? context.host, "username": username,
                "reviewerID": 8, "label": "@reviewer"
            ]
            let data = try JSONSerialization.data(withJSONObject: ["entries": [], "localAutomationAuthors": [entry]])
            settings.reviewParticipationPreferences = try JSONDecoder().decode(ReviewParticipationPreferences.self, from: data)
        }

        func feedback() throws -> ReReviewFeedback {
            .init(discussions: try discussions(), authorID: user.id)
        }

        func discussions() throws -> [GitLabMergeRequestDiscussion] {
            try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("discussions"))
        }

        func fingerprint() throws -> String {
            let threads = try discussions()
            return try #require(ReviewVerdict.fingerprint(threads))
        }

        func close() {
            gitlab.close()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
