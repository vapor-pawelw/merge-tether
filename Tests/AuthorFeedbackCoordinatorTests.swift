import Foundation
import Testing
import MergeTetherRemote
@testable import MergeTether

@MainActor
struct AuthorFeedbackCoordinatorTests {
    @Test(arguments: [ReReviewAssessment.Note.State.blocking, .addressed, .rejected])
    func disabledCommentsDispatchOnlyTechnicalWorkThenWaitForTheUser(_ state: ReReviewAssessment.Note.State) async throws {
        try await withFixture { f in
            f.settings.automation.applyPreset(.full, for: .codex)
            f.settings.automation.publicationMode = try #require(AutomationPublicationMode(rawValue: "disabled"))
            let target = MRAutomationScope.Target.mergeRequest(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            try f.write("discussions.json", "[\(Fixture.condition)]")
            let coordinator = f.coordinator(assessment: .init(notes: [.init(noteID: 20, state: state, reason: "Checked the rename.")]))
            defer { coordinator.cancel() }
            var dispatched: Set<Int> = []
            coordinator.onNeedsWork = { _, ids, _, _ in dispatched.formUnion(ids) }
            coordinator.prepareVerifiedReplies = { _, _, _, _, _, _, _ in
                Issue.record("Disabled comments must never prepare a reply draft")
                return []
            }

            try await f.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete)
            #expect(dispatched == (state == .blocking ? [20] : []))
            #expect(status.followUpNoteIDs == dispatched)
            #expect(status.replyNoteIDs == (state == .blocking ? [] : [20]))
            #expect(f.settings.pendingCommentReviews.contains(target) == (state != .blocking))
            #expect(f.reactionPosts == 0 && f.resolutionPosts == 0)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func anUnansweredQuestionMissingTheBaselineGetsOneFreshComparison(_ canCompare: Bool, priorHasOptions: Bool) async throws {
        // given
        try await withFixture { f in
            let settings = f.settings
            settings.automation.applyPreset(.full, for: .codex)
            try #require(settings.bindAuthenticatedAccount(.init(host: Fixture.host, username: "me", userID: 3)))
            try #require(settings.save())
            let target = MRAutomationScope.Target.mergeRequest(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            let base = String(repeating: "b", count: 40)
            let json = Fixture.request.replacingOccurrences(of: #""target_branch":"main""#, with:
                #""target_project_id":1,"target_branch":"main","diff_refs":{"head_sha":"\#(Fixture.sha)","base_sha":"\#(base)"}"#)
            try f.write("request.json", json)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(json.utf8))
            let prior = try priorHasOptions ? BusinessDecisionFixture.note() : BusinessDecisionFixture.writtenNote()
            _ = try settings.reconcileBusinessDecisions(.init(notes: [prior]), for: target,
                request: request, discussions: f.discussions())
            let old = try #require(settings.businessDecisions(for: target).first)
            let legacyKey = "|business:\(old.id.uuidString):\(Fixture.sha):main:\(base)" + (priorHasOptions ? "" : "|compare-outcomes-v2")
            #expect(settings.businessAssessmentKey(for: target, request: request) != legacyKey)
            let directory = f.directory.appending(path: "assessments")
            let result = try canCompare ? BusinessDecisionFixture.comparedNote() : prior
            let coordinator = f.coordinator(assessment: .init(notes: [result]), assessmentDirectory: directory)
            // when
            try await f.run(coordinator, requestJSON: json)
            coordinator.cancel()
            let restored = f.coordinator(assessmentDirectory: directory)
            defer { restored.cancel() }
            try await f.run(restored, requestJSON: json)
            // then
            #expect(f.inputs.count == 1)
            #expect(f.inputs.first?.businessDecisions.isEmpty == true)
            #expect(f.inputs.first?.comparisonNoteIDs == [10])
            let current = try #require(settings.businessDecisions(for: target).first)
            #expect(current.question.business?.availableOptions.count == (canCompare || priorHasOptions ? 2 : 0))
            #expect(settings.comparisonNoteIDs(for: target) == (canCompare ? [] : [10]))
            #expect(current.isPending && current.answer == nil && current.change == nil)
            #expect(settings.pendingBusinessNotes(for: target) == [10])
            #expect(settings.assistantHandoffs.isEmpty)
            #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
        }
    }

    @Test func aRecheckCannotExposeAnUnconfirmedVerdictToOtherCallers() async throws {
        // given
        try await withFixture { fixture in
            let settings = fixture.settings
            settings.automation.applyPreset(.full, for: .codex)
            try #require(settings.bindAuthenticatedAccount(.init(host: Fixture.host, username: "me", userID: 3)))
            try #require(settings.save())
            let target = MRAutomationScope.Target.mergeRequest(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            let json = Fixture.request.replacingOccurrences(of: #""target_branch":"main""#, with:
                #""target_project_id":1,"target_branch":"main","diff_refs":{"head_sha":"\#(Fixture.sha)","base_sha":"\#(String(repeating: "b", count: 40))"}"#)
            try fixture.write("request.json", json)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(json.utf8))
            let threads = try fixture.discussions()
            let fingerprint = try #require(ReviewVerdict.fingerprint(threads))
            _ = try settings.reconcileBusinessDecisions(.init(notes: [try BusinessDecisionFixture.note()]),
                for: target, request: request, discussions: threads)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .blocking, reason: "An earlier check missed the required exception.")
            ]))
            defer { coordinator.cancel() }
            // when
            try await fixture.run(coordinator, requestJSON: json)
            let assessment = try #require(coordinator.assessment(for: request, fingerprint: fingerprint))
            // then
            #expect(assessment.automaticWorkNoteIDs.isEmpty)
            #expect(assessment.notes.first?.manualDecision?.business != nil)
            let question = try #require(settings.businessDecisions(for: target).first)
            var selection = BusinessDecision.Selection()
            selection.choice = .option(0)
            let answered = try #require(question.answering(selection))
            try #require(settings.agentContexts.saveDecisions([answered], for: question.key))
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)
            #expect(coordinator.assessment(for: request, fingerprint: fingerprint) == nil)
            #expect(!fixture.resolved)
        }
    }

    @Test func aFreshProductHoldAlsoFencesDirectAndRepeatedLaunchesAfterRestart() async throws {
        // given
        try await withFixture { fixture in
            let settings = fixture.settings
            settings.automation.applyPreset(.full, for: .codex)
            let account = GitLabAccountIdentity(host: Fixture.host, username: "me", userID: 3)
            try #require(settings.bindAuthenticatedAccount(account))
            try #require(settings.save())
            let request = Fixture.request.replacingOccurrences(of: #""target_branch":"main""#, with:
                #""target_project_id":1,"target_branch":"main","diff_refs":{"head_sha":"\#(Fixture.sha)","base_sha":"\#(String(repeating: "b", count: 40))"}"#)
            try fixture.write("request.json", request)
            let coordinator = fixture.coordinator(assessment: .init(notes: [try BusinessDecisionFixture.note()]))
            defer { coordinator.cancel() }
            let work = AssistantAutomationRunner.MergeRequestWork(host: Fixture.host, projectID: 1, iid: 2)
            let jobs = AssistantJobCoordinator(execute: { _, _ in
                .init(result: .init(status: .succeeded, summary: "Unexpected execution"), output: "")
            })
            // when
            try await fixture.run(coordinator, requestJSON: request)
            let restored = SettingsManager(defaults: fixture.defaults)
            try #require(restored.bindAuthenticatedAccount(account))
            let remaining = AssistantAutomationRunner.unhandledFeedback([10, 20], work: work, username: "me", settings: restored)
            let mr = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(request.utf8))
            let attempt = try? await AssistantAutomationRunner.launch(.codex, title: "Handle", mergeRequestURL: mr.webURL,
                prompt: "Follow up", workspace: "", work: work, username: "me", settings: restored,
                feedbackNoteIDs: [10], mrWorkflow: .followUp, manual: true, expectedHeadSHA: mr.sha, jobCoordinator: jobs)
            await jobs.waitForTermination()
            // then
            #expect(coordinator.status(projectID: 1, iid: 2)?.findings.first?.manualDecision?.business != nil)
            #expect(remaining == [20])
            #expect(attempt == nil)
            #expect(restored.assistantHandoffs.isEmpty)
            let events = try [10, 20].map { id in
                Todo.FeedbackIdentity(id: id + 100, targetURL: try #require(URL(string: "\(mr.webURL)#note_\(id)")),
                    actorID: 7, action: .mentioned, createdAt: .now, updatedAt: nil)
            }
            let mixed = try await AssistantAutomationRunner.launch(.codex, title: "Handle", mergeRequestURL: mr.webURL,
                prompt: "Follow up", workspace: "", work: work, username: "me", settings: restored,
                feedbackNoteIDs: [10, 20], feedbackTodos: events, mrWorkflow: .followUp, manual: true,
                expectedHeadSHA: mr.sha, jobCoordinator: jobs)
            await jobs.waitForTermination()
            let finished = try #require(restored.assistantHandoffs.first { $0.id == mixed.id })
            #expect(mixed.feedbackNoteIDs == [20])
            #expect(finished.execution?.state == .succeeded)
            #expect(finished.deliveredFeedbackTodos == [events[1]])
            #expect(fixture.gitlab.requests.allSatisfy { $0.method == "GET" })
        }
    }


    @Test(arguments: [false, true], [ReReviewAssessment.Note.State.blocking, .uncertain])
    func manualDecisionLeavesIndependentCorrectionsInTheAutomaticWorkQueue(_ resolvesAccepted: Bool, _ state: ReReviewAssessment.Note.State) async throws {
        // given
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = resolvesAccepted
            fixture.settings.automation.authorFeedback.isEnabled = true
            try fixture.write("discussions.json", "[\(Fixture.thread),\(Fixture.condition)]")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                try FeedbackManualDecisionFixture.note(),
                .init(noteID: 20, state: state, reason: "The independent rename still needs work")
            ]))
            defer { coordinator.cancel() }
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            // when
            try await fixture.run(coordinator)
            // then
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(requested == [20])
            #expect(status.followUpNoteIDs == [20])
            #expect(status.primaryFinding?.sourceNoteID == 20)
            #expect(status.findings.contains { $0.sourceNoteID == 10 && !$0.canResolve && $0.manualDecision != nil })
            #expect(!fixture.resolved)
        }
    }

    @Test(arguments: [AssistantJobExecution.State.failed, .interrupted], [false, true])
    func recoveryRequiresTheAttemptToHaveStoppedBeforeAssessment(state: AssistantJobExecution.State, stoppedBefore: Bool) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            fixture.settings.automation.allowFollowUpPush = true
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let work = AssistantAutomationRunner.MergeRequestWork(host: Fixture.host, projectID: 1, iid: 2)
            let original = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: work, username: "me", workspace: "", access: .gitLabRead),
                title: "Running feedback", prompt: "Handle feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], verifiedFeedbackNotes: [10: UserAttentionSnapshot.digest("7\nFix A")],
                followUpPushAllowed: true, execution: .init(state: stoppedBefore ? state : .running,
                    finishedAt: stoppedBefore ? Date(timeIntervalSince1970: 2) : nil),
                mergeRequestURL: request.webURL, workflow: .followUp, expectedHeadSHA: request.sha)
            fixture.settings.assistantHandoffs = [original]
            let handler = try #require(fixture.gitlab.handler)
            fixture.gitlab.handler = { command in
                switch command.endpoint {
                case "/projects/1": return InMemoryGitLab.output(#"{"default_branch":"main"}"#)
                case let path where path.hasPrefix("/projects/1/merge_requests?"): return InMemoryGitLab.output("[]")
                default: return try await handler(command)
                }
            }
            var executed = false
            let jobs = AssistantJobCoordinator(execute: { _, _ in
                executed = true
                return .init(result: .init(status: .blocked, summary: "Unexpected stale recovery"), output: "")
            })
            let service = TodoAutomationService(canAutomate: { _ in true }, jobCoordinator: jobs, followUpDirectory: fixture.directory)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .blocking, reason: "The assessed correction still needs work.")
            ]), duringVerification: {
                if !stoppedBefore {
                    fixture.settings.assistantHandoffs[0].execution = .init(state: state, finishedAt: Date(timeIntervalSince1970: 2))
                    fixture.gitlab.write("drafts.json", #"[{"id":30,"author_id":3,"discussion_id":"thread-a","note":"Already prepared"}]"#)
                }
            })
            defer { coordinator.cancel() }
            coordinator.onNeedsWork = { _, ids, fingerprint, context in
                do {
                    _ = try await service.prepareFeedback(work: work, noteIDs: ids.sorted(), username: "me",
                        settings: fixture.settings, glab: fixture.glab, manual: false,
                        verifiedFingerprint: fingerprint, expectedHeadSHA: Fixture.sha, verifiedResidual: context,
                        shouldProceed: { true })
                } catch { Issue.record(error) }
            }

            try await fixture.run(coordinator)
            let deadline = ContinuousClock.now + .seconds(5)
            while jobs.isWorking(on: work), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }

            #expect(fixture.settings.assistantHandoffs.count == (stoppedBefore ? 2 : 1))
            #expect(executed == stoppedBefore)
            #expect(fixture.gitlab.text("drafts.json").contains("Already prepared") == !stoppedBefore)
        }
    }

    @Test(arguments: [AssistantJobExecution.State.failed, .interrupted], [false, true])
    func stoppedAttemptsRequireAPostAttemptAssessment(state: AssistantJobExecution.State, restart: Bool) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let assessments = fixture.directory.appending(path: "assessments")
            let first = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .blocking, reason: "The original correction needs work.")
            ]), assessmentDirectory: assessments)
            defer { first.cancel() }
            try await fixture.run(first)
            #expect(fixture.inputs.count == 1)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            fixture.settings.assistantHandoffs.append(.init(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Stopped feedback", prompt: "Handle feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: state, finishedAt: Date(timeIntervalSince1970: 2)),
                mergeRequestURL: request.webURL, workflow: .followUp, expectedHeadSHA: request.sha))
            let next = restart ? fixture.coordinator(assessmentDirectory: assessments) : first
            defer { next.cancel() }

            try await fixture.run(next)
            try await fixture.waitForPass(2)

            #expect(fixture.inputs.count == 2)
            try await fixture.run(next)
            #expect(fixture.inputs.count == 2)
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.blocking, .addressed])
    func claimedAssignmentChecksMyPublishedFindingWithoutAutomaticClosure(_ state: ReReviewAssessment.Note.State) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        fixture.settings.treatAssignedMergeRequestsAsOwn = true
        fixture.settings.automation.scope.treatsAssignedRequestsAsOwn = true
        let requestJSON = Fixture.request.replacingOccurrences(of: #""author":{"id":3,"username":"me","name":"Me"}"#,
            with: #""author":{"id":7,"username":"alice","name":"Alice"},"assignees":[{"id":3,"username":"me","name":"Me"}]"#)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(requestJSON.utf8))
        try #require(request.author.id == 7)
        fixture.settings.automation.scope.requiresAssignmentClaim = true
        let target = MRAutomationScope.Target.mergeRequest(host: Fixture.host, username: "me", projectID: 1, iid: 2)
        #expect(fixture.settings.confirmAssignedOwnership(request, target: target))
        try fixture.write("request.json", requestJSON)
        try fixture.write("discussions.json", #"[{"id":"ours","notes":[{"id":10,"author":{"id":3,"username":"me"},"system":false,"body":"Cover the missing case","resolvable":true,"resolved":false}]}]"#)
        let coordinator = fixture.coordinator(assessment: .init(notes: [.init(noteID: 10, state: state, reason: "Checked the current code")]))
        var launched: Set<Int> = []
        coordinator.onNeedsWork = { _, ids, _, _ in launched = ids }
        try await fixture.run(coordinator, requestJSON: requestJSON)
        let status = try #require(coordinator.status(projectID: 1, iid: 2))
        #expect(status.phase == .complete)
        #expect(status.findings.first?.id == 10)
        #expect(status.findings.first?.isOwnReviewFinding == true)
        #expect(status.findings.first?.canResolve == false)
        #expect(launched == (state == .blocking ? [10] : []))
        #expect(fixture.resolutionPosts == 0)
        let discussions = try fixture.discussions()
        let assessment = coordinator.assessment(for: request, fingerprint: status.fingerprint)
        let plan = ManualDiscussionResolution.plan(discussions: discussions, assessment: assessment,
            authorID: 3, pendingDraftCount: 0, ownReviewFindingIDs: [10])
        #expect(plan.eligibleIDs == (state == .addressed ? ["ours"] : []))
    }

    @Test func restoredFeedbackCannotInheritAnOlderDecisionsSuccessfulRun() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let target = MRAutomationScope.Target(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            let old = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Earlier decision", prompt: "Handle feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: .succeeded, finishedAt: Date(timeIntervalSince1970: 2), summary: "Handled earlier decision"),
                mergeRequestURL: request.webURL, workflow: .followUp, expectedHeadSHA: request.sha)
            let note = try #require(try fixture.discussions().first?.notes.first)
            let stored = fixture.settings.feedbackSuggestionDecisions.ignore(note,
                concernSummary: "Decline the suggestion", concernReason: "Keep the existing contract", for: target)
            let decision = try #require(stored)
            fixture.settings.feedbackSuggestionDecisions.remove(decision.id, for: target)
            let stopped = AssistantAutomationRunner.Handoff(id: UUID(), key: old.key,
                title: "Restored concern", prompt: "Handle feedback", createdAt: Date(timeIntervalSince1970: 3),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: .failed, finishedAt: Date(timeIntervalSince1970: 4)),
                mergeRequestURL: request.webURL, workflow: .followUp, expectedHeadSHA: request.sha,
                feedbackDecisionRevision: fixture.settings.feedbackSuggestionDecisions.revision(for: target))
            fixture.settings.assistantHandoffs = [old, stopped]
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .blocking, reason: "The restored concern still needs work.")
            ]))
            var context: AuthorFeedbackResidual?
            coordinator.onNeedsWork = { _, _, _, supplied in context = supplied }

            try await fixture.run(coordinator)

            #expect(context != nil)
            #expect(context?.assessedRunID == nil)
            #expect(coordinator.status(projectID: 1, iid: 2)?.completedFollowUpJobID == nil)
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.blocking, .uncertain, .addressed, .rejected])
    func unfinishedFeedbackRetainsTheAssessmentNeededToResume(_ state: ReReviewAssessment.Note.State) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            try fixture.write("discussions.json", "[\(Fixture.condition)]")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 20, state: state, reason: "The previous attempt stopped before completing this feedback.")
            ]))
            var selected: Set<Int> = []
            var context: AuthorFeedbackResidual?
            coordinator.onNeedsWork = { _, ids, _, supplied in selected = ids; context = supplied }

            try await fixture.run(coordinator)

            #expect(selected == [20])
            #expect(context?.notes.map(\.noteID) == [20])
            #expect(context?.notes.first?.state == state)
            #expect(context?.assessedRunID == nil)
        }
    }

    @Test func replacementOwnerSurvivesAnObsoleteOptionalAcknowledgementCompletion() async throws {
        try await withFixture { f in
            try f.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Review complete, looks good","resolvable":true,"resolved":false}]}]"#)
            let host = Fixture.host
            let identity = PublicationIdentity(host: host, entityID: 7, label: "@alice")
            let originalRevision = f.settings.reviewParticipationPreferences.revision(host: host, username: "me")
            var verifications = 0
            var heldOldAcknowledgement = false
            var oldDependencyReturned = false
            var release: CheckedContinuation<Bool, Never>?
            var completedRevisions: [String] = []
            let coordinator = AuthorFeedbackCoordinator(settings: f.settings, glab: f.glab, canAutomate: { _ in
                if verifications == 1, !heldOldAcknowledgement {
                    heldOldAcknowledgement = true
                    let permitted = await withCheckedContinuation { release = $0 }
                    oldDependencyReturned = true
                    return permitted
                }
                return true
            }, verify: { _, _, _ in
                verifications += 1
                f.verified = true
                return .init(notes: [.init(noteID: 10, state: .informational, reason: "No remaining expectation",
                    informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)])
            }, retryWait: { _ in })
            defer {
                if let continuation = release { release = nil; continuation.resume(returning: false) }
                coordinator.cancel()
            }
            coordinator.onRemoteChange = {
                if let status = coordinator.status(projectID: 1, iid: 2), status.phase == .complete {
                    completedRevisions.append(status.reviewParticipationRevision)
                }
            }
            try f.start(coordinator)
            let enteredDeadline = ContinuousClock.now + .seconds(3)
            while release == nil, ContinuousClock.now < enteredDeadline { try await Task.sleep(for: .milliseconds(1)) }
            try #require(release != nil)
            #expect(verifications == 1 && !oldDependencyReturned)

            f.settings.reviewParticipationPreferences.exclude(identity, username: "me")
            f.settings.save()
            let currentRevision = f.settings.reviewParticipationPreferences.revision(host: host, username: "me")
            try #require(currentRevision != originalRevision)
            coordinator.invalidate(projectID: 1, iid: 2)
            try f.start(coordinator)
            let replacement = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(replacement.phase == .checking && replacement.reviewParticipationRevision == currentRevision)

            let continuation = release; release = nil; continuation?.resume(returning: false)
            let completedDeadline = ContinuousClock.now + .seconds(3)
            while !(verifications == 2 && coordinator.status(projectID: 1, iid: 2)?.phase == .complete
                && coordinator.status(projectID: 1, iid: 2)?.reviewParticipationRevision == currentRevision),
                  ContinuousClock.now < completedDeadline { try await Task.sleep(for: .milliseconds(1)) }
            let current = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(oldDependencyReturned && verifications == 2)
            #expect(current.phase == .complete && current.reviewParticipationRevision == currentRevision)
            #expect(completedRevisions == [currentRevision])
            #expect(f.resolutionPosts == 0 && f.reactionPosts == 0)
        }
    }

    @Test(arguments: ["bot", "duoType", "service", "humanAIText", "unknown", "failedIdentity", "wrongIdentity"])
    func addressedFeedbackUsesVerifiedAuthorIdentityRatherThanAITextToDecideAcceptance(_ identity: String) async throws {
        try await withFixture { f in
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            let account: String
            switch identity {
            case "bot": account = #"{"id":7,"username":"alice","bot":true}"#
            case "duoType": account = #"{"id":7,"username":"alice","user_type":"duo_code_review_bot"}"#
            case "service": account = #"{"id":7,"username":"alice","bot":false,"user_type":"service_account"}"#
            case "humanAIText": account = #"{"id":7,"username":"alice","bot":false,"user_type":"human"}"#
            case "wrongIdentity": account = #"{"id":99,"username":"alice","bot":true}"#
            default: account = #"{"id":7,"username":"alice"}"#
            }
            try f.write("reviewer.json", account)
            if identity == "failedIdentity" { try f.write("fail-reviewer", "yes") }
            if identity == "humanAIText" {
                try f.write("discussions.json", "[" + Fixture.thread.replacingOccurrences(of: "Fix A", with: "I used AI to review this: Fix A") + "]")
            }
            let coordinator = f.coordinator()
            try await f.run(coordinator)
            let automation = ["bot", "duoType", "service"].contains(identity)
            #expect(f.resolutionPosts == (automation ? 1 : 0))
            #expect(f.resolved == automation)
            #expect(f.reactionPosts == 0)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete && status.replyNoteIDs.isEmpty && status.followUpNoteIDs.isEmpty)
            #expect(f.inputs.count == 1 && f.retryDelays.isEmpty)
            if automation { #expect(status.acceptedReviewerIDs.isEmpty) }
            if !automation { #expect(status.findings.first?.state == .waitingAcceptance) }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func anAddressedBotCannotSupplyAMixedThreadsHumanConsent(_ humanApproved: Bool, _ humanBlocking: Bool) async throws {
        try await withFixture { f in
            let thread = #"{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Fix A","resolvable":true,"resolved":false,"created_at":"2026-01-01T10:00:00Z"},{"id":11,"author":{"id":3,"username":"me"},"system":false,"body":"Fixed A","created_at":"2026-01-01T11:00:00Z"},{"id":12,"author":{"id":8,"username":"bob"},"system":false,"body":"Cover B","created_at":"2026-01-01T11:30:00Z"},{"id":13,"author":{"id":3,"username":"me"},"system":false,"body":"Covered B","created_at":"2026-01-01T12:00:00Z"}]}"#
            try f.write("discussions.json", "[" + thread + "]")
            try f.write("resolved.json", thread.replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#))
            try f.write("reviewer.json", #"{"id":7,"username":"alice","bot":true}"#)
            try f.write("peer.json", #"{"id":8,"username":"bob","bot":false,"user_type":"human"}"#)
            try f.write("approvals.json", humanApproved ? #"{"approved_by":[{"user":{"id":8,"username":"bob"}}]}"# : #"{"approved_by":[]}"#)
            let coordinator = f.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .addressed, reason: "A is verified", publishedReplyNoteID: 11),
                .init(noteID: 12, state: humanBlocking ? .blocking : .addressed,
                    reason: humanBlocking ? "B is still incorrect" : "B is verified", publishedReplyNoteID: humanBlocking ? nil : 13)]))
            try await f.run(coordinator)
            #expect(f.resolutionPosts == (humanApproved && !humanBlocking ? 1 : 0))
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            if humanBlocking { #expect(status.findings.first?.state == .needsChanges) }
            else if !humanApproved { #expect(status.findings.first?.waitingForReviewers == ["bob"]) }
        }
    }

    @Test(arguments: ["blocked", "uncertain", "missingReply", "draft", "private", "disabled", "excluded", "excludedApproved", "changedSource"])
    func verifiedBotIdentityDoesNotBypassExistingFeedbackOrWriteGates(_ gate: String) async throws {
        try await withFixture { f in
            try f.write("reviewer.json", #"{"id":7,"username":"alice","bot":true}"#)
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            if gate == "private" { f.settings.automation.allowAutomaticPublicActions = false }
            if gate == "disabled" {
                f.settings.automation.autoResolveAcceptedFeedback = false
                f.settings.automation.authorFeedback.isEnabled = true
            }
            if gate == "excluded" || gate == "excludedApproved" {
                f.settings.reviewParticipationPreferences.exclude(.init(host: Fixture.host, entityID: 7, label: "@alice"), username: "me")
            }
            if gate == "excludedApproved" { try f.write("approvals.json", #"{"approved_by":[{"user":{"id":7,"username":"alice"}}]}"#) }
            if gate == "draft" { try f.write("drafts.json", #"[{"id":30,"author_id":3,"discussion_id":"thread-a","note":"Private reply"}]"#) }
            if gate == "missingReply" {
                try f.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Fix A","resolvable":true,"resolved":false}]}]"#)
            }
            let state: ReReviewAssessment.Note.State = gate == "blocked" ? .blocking : gate == "uncertain" ? .uncertain : .addressed
            let changedRequest = Fixture.request.replacingOccurrences(of: Fixture.sha, with: String(repeating: "b", count: 40))
            let coordinator = f.coordinator(assessment: .init(notes: [.init(noteID: 10, state: state,
                reason: "Current source evidence", publishedReplyNoteID: gate == "missingReply" ? nil : 11)]), duringVerification: {
                if gate == "changedSource" {
                    f.gitlab.write("request.json", changedRequest)
                }
            })
            try await f.run(coordinator, drafts: gate == "draft" ? 1 : 0)
            #expect(f.resolutionPosts == 0 && f.reactionPosts == 0)
            #expect(!f.resolved)
        }
    }

    @Test(arguments: [false, true])
    func addressedHumanFeedbackExplainsTheThreadResolutionWaitSeparatelyFromApprovals(_ privateWork: Bool) async throws {
        try await withFixture { f in
            if privateWork { f.settings.automation.allowAutomaticPublicActions = false }
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            let coordinator = f.coordinator()
            try await f.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
                url: request.webURL, approvalProgress: .init(completed: 0, required: 2),
                mergeRequest: request, isAuthored: true)
            item.authorFeedbackStatus = status
            item.observedDiscussionFingerprint = status.fingerprint
            let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
                attentionPresentation: .init(evidence: item, humanActionRequired: false))
            let model = MRCardPresentation(row: row, reviewingContext: ReviewingContext(row: row), allowsRemoval: false, assistantReady: true)
            #expect(model.status == "Feedback addressed, waiting for thread resolution from @alice · Needs 2 more approvals")
            #expect(!model.working && model.humanAction == nil)
            let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(item, account: "me@host"), model: model)
            #expect(phone.presentation?.status == model.status)
            #expect(f.resolutionPosts == 0 && f.reactionPosts == 0)
        }
    }

    @Test(arguments: ["regular", "unknown", "failure"])
    func botIdentityIsRecheckedBeforeResolutionWithoutRepeatingTheSemanticAssessment(_ replacement: String) async throws {
        try await withFixture { f in
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            let previous = f.gitlab.handler
            var identityReads = 0
            f.gitlab.handler = { request in
                if request.endpoint == "/users/7" {
                    identityReads += 1
                    if identityReads == 1 { return InMemoryGitLab.output(#"{"id":7,"bot":true}"#) }
                    if replacement == "failure" { return InMemoryGitLab.output(error: "Unavailable", code: 1) }
                    return InMemoryGitLab.output(replacement == "regular" ? #"{"id":7,"bot":false}"# : #"{"id":7}"#)
                }
                return try await previous!(request)
            }
            let coordinator = f.coordinator()
            try await f.run(coordinator)
            #expect(identityReads >= 2)
            #expect(f.resolutionPosts == 0 && f.inputs.count == 1 && f.retryDelays.isEmpty)
            #expect(coordinator.status(projectID: 1, iid: 2)?.findings.first?.state == .waitingAcceptance)
        }
    }

    @Test(arguments: ["declared", "otherHost", "otherAccount", "removed", "excludedApproved", "revisionChanged"])
    func explicitAutomationIdentityIsScopedAndCannotOverrideNoContactOrAChangedPreference(_ scope: String) async throws {
        try await withFixture { f in
            let host = scope == "otherHost" ? "other.example.test" : Fixture.host
            let username = scope == "otherAccount" ? "other" : "me"
            let identity = PublicationIdentity(host: host, entityID: 7, label: "@alice")
            let marked = f.settings.reviewParticipationPreferences.markAutomationAuthor(identity, host: host,
                user: .init(id: 3, username: username))
            #expect(marked)
            let declaration = try #require(f.settings.reviewParticipationPreferences.localAutomationAuthors.first?.id)
            if scope == "removed" {
                let removed = f.settings.reviewParticipationPreferences.unmarkAutomationAuthor(declaration, host: host, username: username)
                #expect(removed)
            }
            if scope == "excludedApproved" { f.settings.reviewParticipationPreferences.exclude(identity, username: username) }
            f.settings.save()
            try f.write("approvals.json", scope == "excludedApproved" ? #"{"approved_by":[{"user":{"id":7,"username":"alice"}}]}"# : #"{"approved_by":[]}"#)
            let coordinator = f.coordinator(duringVerification: {
                if scope == "revisionChanged" {
                    _ = f.settings.reviewParticipationPreferences.unmarkAutomationAuthor(declaration, host: host, username: username)
                    f.settings.save()
                }
            })
            try await f.run(coordinator)
            #expect(f.resolutionPosts == (scope == "declared" ? 1 : 0))
            if scope == "declared" || scope == "excludedApproved" {
                #expect(coordinator.status(projectID: 1, iid: 2)?.acceptedReviewerIDs.isEmpty == true)
            }
        }
    }

    @Test func privateWorkStillVerifiesFeedbackButCannotReactOrResolveWithOtherwisePermissiveFlags() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.allowAutomaticPublicActions = false
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator)
            #expect(fixture.verified)
            #expect(!fixture.resolved && fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
            #expect(fixture.settings.automaticWritesAllowed && !fixture.settings.automaticPublicWritesAllowed)
        }
    }
    @Test(arguments: ["before", "duringVerification"])
    func persistenceHoldKeepsSemanticReadsButCannotResolveAcceptedFeedback(_ phase: String) async throws {
        try await withFixture { fixture in
            if phase == "before" { fixture.settings.recordPersistenceFailure("reReviewReceipts") }
            let coordinator = fixture.coordinator(duringVerification: {
                if phase == "duringVerification" { fixture.settings.recordPersistenceFailure("reReviewReceipts") }
            })
            try await fixture.run(coordinator)
            #expect(fixture.verified)
            #expect(!fixture.resolved && fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
            #expect(!fixture.settings.automaticActionsAllowed)
        }
    }

    @Test func aPrivateTechnicalQuestionIsForwardedWithoutChangingTheAddressedComment() async throws {
        // given
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let assessment = try JSONDecoder().decode(ReReviewAssessment.self, from: Data(#"{"notes":[{"noteID":10,"state":"addressed","reason":"The original correction is verified."}],"codeReviewRequests":[{"sourceNoteID":10,"sourceQuote":"Fix A","kind":"potentialDefect","summary":"Check a possible failure in the related error path.","question":"Does the changed error path expose caller data in its warning context?"}]}"#.utf8))
            let coordinator = fixture.coordinator(assessment: assessment)
            var selected: Set<Int> = []
            var context: AuthorFeedbackResidual?
            coordinator.onNeedsWork = { _, ids, _, supplied in selected = ids; context = supplied }
            // when
            try await fixture.run(coordinator)
            // then
            #expect(selected == [10])
            #expect(context != nil)
            #expect(context?.assessedRunID == nil)
            #expect(context?.notes.first?.state == .addressed)
            #expect(context?.codeReviewRequests.first?.question == assessment.reviewRequests.first?.question)
            #expect(coordinator.status(projectID: 1, iid: 2)?.followUpNoteIDs == [10])
            #expect(coordinator.status(projectID: 1, iid: 2)?.needsAttention == true)
            #expect(coordinator.status(projectID: 1, iid: 2)?.findings.allSatisfy { $0.state != .needsChanges } == true)
            #expect(assessment.notes.first?.state == .addressed)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let fingerprint = try #require(ReviewVerdict.fingerprint(try fixture.discussions()))
            #expect(coordinator.reviewContext(for: request, fingerprint: fingerprint)?.codeReviewRequests == assessment.reviewRequests)
            #expect(!fixture.resolved && fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.blocking, .addressed])
    func personalNoReplyPreferencePreservesTechnicalWorkWithoutPreparingAReply(_ state: ReReviewAssessment.Note.State) async throws {
        try await withFixture { f in
            f.settings.automation.authorFeedback.isEnabled = true
            f.settings.automation.autoResolveAcceptedFeedback = true
            f.settings.reviewParticipationPreferences.exclude(.init(host: Fixture.host, entityID: 7, label: "@alice"), username: "me")
            try f.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Fix overflow","resolvable":true,"resolved":false}]}]"#)
            let coordinator = f.coordinator(assessment: .init(notes: [.init(noteID: 10, state: state, reason: "Technical overflow concern.")]))
            var dispatched: Set<Int> = []
            coordinator.onNeedsWork = { _, ids, _, _ in dispatched.formUnion(ids) }
            try await f.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.replyNoteIDs.isEmpty)
            #expect(dispatched == (state == .blocking ? [10] : []))
            #expect(f.inputs.first?.excludedReplyAuthorIDs == [7])
            #expect(f.reactionPosts == 0 && f.resolutionPosts == 0)
        }
    }

    @Test(arguments: [false, true])
    func sharedPublishedReplyStillDispatchesTheReplyOwedInTheOriginalThread(_ approved: Bool) async throws {
        try await withFixture { fixture in
            // given
            fixture.settings.automation.authorFeedback.isEnabled = true
            if !approved { try fixture.write("approvals.json", #"{"approved_by":[]}"#) }
            try fixture.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"resolvable":true,"resolved":false,"body":"Fix shared access."}]},{"id":"thread-b","notes":[{"id":11,"author":{"id":3,"username":"me"},"system":false,"body":"The verified shared correction also answers note 10."}]}]"#)
            let assessment = try JSONDecoder().decode(ReReviewAssessment.self, from: Data(#"{"notes":[{"noteID":10,"state":"addressed","reason":"The current correction and published shared answer fully address this concern.","publishedReplyNoteID":11}]}"#.utf8))
            let coordinator = fixture.coordinator(assessment: assessment)
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, ids, _, _ in requested.formUnion(ids) }
            // when
            try await fixture.run(coordinator)
            // then
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete && status.addressedNoteIDs.isEmpty)
            #expect(status.replyNoteIDs == [10] && status.followUpNoteIDs == [10] && requested == [10])
            #expect(status.needsAttention)
            #expect(status.acceptedReviewerIDs == (approved ? [7] : []))
            #expect(fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: [false, true])
    func addressingAnotherConcernInAnIgnoredSourceStillRequiresItsPublishedReply(_ withReply: Bool) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.authorFeedback.isEnabled = true
            let source = try #require(fixture.discussions().first?.notes.first)
            let target = MRAutomationScope.Target(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            let entry = IgnoredFeedbackSuggestion(id: UUID(), target: target, sourceNoteID: source.id!, sourceAuthorID: source.author!.id,
                sourceBody: source.body!, sourceRevision: UserAttentionSnapshot.digest("\(source.author!.id)\n" + source.body!),
                concernSummary: "Decline only the optional assumption.", concernReason: "Another correction is still required.", createdAt: Date())
            fixture.settings.feedbackSuggestionDecisions = try JSONDecoder().decode(FeedbackSuggestionDecisions.self,
                from: JSONEncoder().encode(["decisions": [entry]]))
            if !withReply {
                let discussion = GitLabMergeRequestDiscussion(id: "thread-a", notes: [source])
                try fixture.write("discussions.json", String(decoding: JSONEncoder().encode([discussion]), as: UTF8.self))
            }
            let coordinator = fixture.coordinator(assessment: .init(notes: [.init(noteID: 10, state: .addressed,
                reason: "A different concern in this note is fixed; the optional assumption was user-declined.", ignoredDecisionIDs: [entry.id])]))

            try await fixture.run(coordinator)

            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete)
            #expect(status.replyNoteIDs == (withReply ? [] : [10]))
            #expect(!fixture.resolved && fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: ["ignoredOnly", "sameNoteRemaining", "siblingRemaining", "restoredDuringVerification", "addedDuringVerification", "editedSource"])
    func preciseUserDecisionsDoNotBecomeSuccessfulFixesOrHideRemainingWork(_ scenario: String) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.authorFeedback.isEnabled = true
            let target = MRAutomationScope.Target(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            let source = try #require(fixture.discussions().first?.notes.first)
            let entry = IgnoredFeedbackSuggestion(id: UUID(), target: target, sourceNoteID: source.id!, sourceAuthorID: source.author!.id,
                sourceBody: source.body!, sourceRevision: UserAttentionSnapshot.digest("\(source.author!.id)\n" + source.body!),
                concernSummary: "Decline only this optional assumption.", concernReason: "Other requested corrections remain required.", createdAt: Date())
            if scenario != "addedDuringVerification" {
                fixture.settings.feedbackSuggestionDecisions = try JSONDecoder().decode(FeedbackSuggestionDecisions.self,
                    from: JSONEncoder().encode(["decisions": [entry]]))
            }
            if scenario == "editedSource" {
                try fixture.write("discussions.json", "[" + Fixture.thread.replacingOccurrences(of: "Fix A", with: "A newly edited request") + "]")
            }
            var notes = [ReReviewAssessment.Note(noteID: 10,
                state: ["sameNoteRemaining", "addedDuringVerification"].contains(scenario) ? .blocking : .ignoredByUser,
                reason: scenario == "sameNoteRemaining" ? "Another obligation in this same comment remains." : "Only the precise declined concern remains.",
                ignoredDecisionIDs: scenario == "addedDuringVerification" ? nil : [entry.id])]
            if scenario == "siblingRemaining" {
                try fixture.write("discussions.json", "[" + Fixture.thread + "," + Fixture.condition.replacingOccurrences(of: "\"id\":7", with: "\"id\":8") + "]")
                notes.append(.init(noteID: 20, state: .blocking, reason: "A separate comment still requires correction."))
            }
            let coordinator = fixture.coordinator(assessment: .init(notes: notes), duringVerification: {
                if scenario == "restoredDuringVerification" { fixture.settings.feedbackSuggestionDecisions.remove(entry.id, for: target) }
                if scenario == "addedDuringVerification" {
                    fixture.settings.feedbackSuggestionDecisions.ignore(source, concernSummary: entry.concernSummary,
                        concernReason: entry.concernReason, for: target)
                }
            })
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, ids, _, _ in requested.formUnion(ids) }

            if ["restoredDuringVerification", "addedDuringVerification"].contains(scenario) {
                try fixture.start(coordinator)
                try await fixture.waitForVerification()
                try await Task.sleep(for: .milliseconds(100))
            } else {
                try await fixture.run(coordinator)
            }

            let status = coordinator.status(projectID: 1, iid: 2)
            if ["restoredDuringVerification", "addedDuringVerification"].contains(scenario) {
                #expect(status?.phase != .complete)
                #expect(requested.isEmpty)
            } else if scenario == "editedSource" {
                #expect(status?.ignoredNoteIDs.isEmpty != false)
                #expect(status?.phase != .complete)
                #expect(fixture.inputs.count == 3)
                #expect(fixture.retryDelays == [.seconds(2), .seconds(8)])
            } else {
                #expect(requested == (scenario == "sameNoteRemaining" ? [10] : scenario == "siblingRemaining" ? [20] : []))
                #expect(status?.ignoredNoteIDs == (scenario == "sameNoteRemaining" ? [] : [10]))
                #expect(status?.addressedNoteIDs.contains(10) == false)
                #expect(fixture.inputs.first?.ignoredSuggestions.map(\.id) == [entry.id])
            }
            #expect(!fixture.resolved && fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: [false, true])
    func onlyASourceBoundPureOptOutCanRetireAnAdministrativeBlockedAttemptWithoutReplying(_ pureOptOut: Bool) async throws {
        try await withFixture { f in
            f.settings.automation.autoResolveAcceptedFeedback = true
            f.settings.automation.authorFeedback.isEnabled = true
            let quote = "Do not invite me to reviews"
            try f.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"\#(quote)","resolvable":false,"resolved":false}]}]"#)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Administrative feedback", prompt: "Handle selected feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: .blocked, finishedAt: Date(timeIntervalSince1970: 2),
                    summary: "No code change is needed; participant already removed their review request.",
                    blocker: "Administrative acknowledgement has no source/test files."),
                workflow: .followUp, expectedHeadSHA: request.sha)
            f.settings.assistantHandoffs = [job]
            let coordinator = f.coordinator(assessment: .init(notes: [.init(noteID: 10, state: .informational,
                reason: "No technical work remains.", informationalAcknowledgementSafe: false, informationalPurpose: .other,
                reviewerOptOut: pureOptOut ? .init(sourceQuote: quote) : nil)], completedBlockedRunIDs: [job.id]))
            var dispatched = false
            coordinator.onNeedsWork = { _, _, _, _ in dispatched = true }
            try await f.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.reconciles(job, request: request, discussionFingerprint: ReviewVerdict.fingerprint(try f.discussions())) == pureOptOut)
            #expect(status.replyNoteIDs.isEmpty && !dispatched)
            #expect(f.settings.assistantHandoffs.first?.execution?.state == .blocked)
            #expect(f.reactionPosts == 0 && f.resolutionPosts == 0)
        }
    }

    @Test func changedBlockedStepRequiresANewAssessmentAtTheSameHeadAndDiscussions() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Feedback", prompt: "Handle selected feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: .blocked, finishedAt: Date(timeIntervalSince1970: 2),
                    summary: "Selected feedback is complete.", blocker: "Later release confirmation is absent."),
                workflow: .followUp, expectedHeadSHA: request.sha)
            fixture.settings.assistantHandoffs = [job]
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { input, _, _ in
                    fixture.inputs.append(input)
                    return .init(notes: [.init(noteID: 10, state: .addressed, reason: "Current correction verified")],
                        completedBlockedRunIDs: fixture.inputs.count == 1 ? [job.id] : nil)
                })
            try await fixture.run(coordinator)
            fixture.settings.assistantHandoffs[0].execution?.blocker = "A required current-task verification command failed."

            try fixture.start(coordinator)

            let deadline = ContinuousClock.now + .seconds(5)
            while fixture.inputs.count < 2 || coordinator.status(projectID: 1, iid: 2)?.phase == .checking,
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(fixture.inputs.count == 2)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            let current = try #require(fixture.settings.assistantHandoffs.first)
            #expect(!status.reconciles(current, request: request,
                discussionFingerprint: ReviewVerdict.fingerprint(try fixture.discussions())))
        }
    }

    @Test(arguments: ["exact", "missingProof", "wrongRun", "changedHead", "changedContext", "changedDiscussions", "changedBlocker", "missingReply", "unverifiedTool", "nonfeedback", "wrongAccount"])
    func blockedFeedbackRequiresFreshExactRunCompletionProof(_ scenario: String) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            if scenario == "missingReply" {
                try fixture.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Fix A and explain it.","resolvable":true,"resolved":false}]}]"#)
            }
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: scenario == "wrongAccount" ? "other" : "me",
                workspace: "", access: .gitLabRead), title: "Feedback correction", prompt: "Handle selected feedback",
                createdAt: Date(timeIntervalSince1970: 1), allowsPush: false, feedbackNoteIDs: [10],
                followUpPushAllowed: true, execution: .init(state: .blocked, finishedAt: Date(timeIntervalSince1970: 2),
                    summary: "The current correction and published explanation are complete.",
                    blocker: scenario == "unverifiedTool" ? "Required verification tool is unavailable." : "Confirm a later release dependency with its owner."),
                taskPrompt: "Handle selected feedback", mergeRequestURL: request.webURL,
                workflow: scenario == "nonfeedback" ? .review : .followUp, expectedHeadSHA: request.sha)
            fixture.settings.assistantHandoffs = [job]
            let proof: [UUID]? = ["missingProof", "unverifiedTool"].contains(scenario) ? nil : [scenario == "wrongRun" ? UUID() : job.id]
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .addressed, reason: "The current correction and published answer satisfy the assigned feedback.")
            ], completedBlockedRunIDs: proof), duringVerification: {
                if scenario == "changedBlocker" { fixture.settings.assistantHandoffs[0].execution?.blocker = "A newly failed required verification step." }
            })
            var dispatched = false
            coordinator.onNeedsWork = { _, _, _, _ in dispatched = true }

            try await fixture.run(coordinator)

            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            let checkedRequest = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(
                (scenario == "changedHead" ? Fixture.request.replacingOccurrences(of: Fixture.sha, with: String(repeating: "b", count: 40))
                 : scenario == "changedContext" ? Fixture.request.replacingOccurrences(of: "Example MR", with: "Changed requirement")
                 : Fixture.request).utf8))
            let fingerprint = scenario == "changedDiscussions" ? "different-discussions" : ReviewVerdict.fingerprint(try fixture.discussions())
            #expect(status.reconciles(job, request: checkedRequest, discussionFingerprint: fingerprint) == (scenario == "exact"))
            if scenario == "exact" {
                let context = try #require(fixture.inputs.last?.blockedFollowUps.first)
                #expect(context.runID == job.id && context.selectedFeedbackIDs == [10])
                #expect(context.blocker == job.execution?.blocker)
                #expect(status.findings.first?.state == .waitingAcceptance)
                #expect(!dispatched)
                #expect(!AssistantJobExecution.hasUnfinishedWork(in: [job], for: job.key.work, username: "me",
                    currentRequest: request, feedbackStatus: status, discussionFingerprint: fingerprint))
            }
            #expect(fixture.settings.assistantHandoffs[0].execution?.state == .blocked)
            #expect(fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: ["verified", "missingProof", "changedFinding"])
    func aPublishedReplyInAClosedDuoFindingCanRetireTheExactStoredAttempt(_ scenario: String) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let overview = "I left a recommendation about the title filter."
            let finding = "Bound the title filter."
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let target = MRAutomationScope.Target(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            let work = AssistantAutomationRunner.MergeRequestWork(host: Fixture.host, projectID: 1, iid: 2)
            let revisions = [10: UserAttentionSnapshot.digest("7\n\(overview)"), 11: UserAttentionSnapshot.digest("7\n\(finding)")]
            let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: work, username: "me", workspace: "", access: .gitLabRead),
                title: "Duo feedback", prompt: "Handle selected feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10, 11], verifiedFeedbackNotes: revisions, followUpPushAllowed: true,
                execution: .init(state: .blocked, finishedAt: Date(timeIntervalSince1970: 2),
                    summary: "The source now limits the title filter.", blocker: "Could not confirm publication of the reply."),
                mergeRequestURL: request.webURL, workflow: .followUp, expectedHeadSHA: request.sha)
            fixture.settings.assistantHandoffs = [job]
            let attempts = Set(revisions.map { AuthorFeedbackAttempt(target: target, noteID: $0.key, revision: $0.value) })
            fixture.settings.authorFeedbackAttempts = attempts
            try #require(fixture.settings.save())

            let restored = SettingsManager(defaults: fixture.defaults)
            let restoredJob = try #require(restored.assistantHandoffs.first)
            #expect(restoredJob.id == job.id && restored.authorFeedbackAttempts == attempts)
            #expect(AssistantJobExecution.hasUnfinishedWork(in: restored.assistantHandoffs, for: work, username: "me", currentRequest: request))
            let currentFinding = scenario == "changedFinding" ? "Require a stricter title filter and report the measurements." : finding
            try fixture.write("discussions.json", """
                [{"id":"overview","notes":[{"id":10,"author":{"id":7,"username":"duo"},"system":false,"body":"\(overview)","resolvable":false,"created_at":"2026-01-01T10:00:00.000Z"}]},
                 {"id":"finding","notes":[{"id":11,"author":{"id":7,"username":"duo"},"system":false,"body":"\(currentFinding)","resolvable":true,"resolved":true,"created_at":"2026-01-01T10:00:00.120Z"},
                                            {"id":14,"author":{"id":3,"username":"me"},"system":false,"body":"Added a 255-code-point limit."}]}]
                """)
            let coordinator = AuthorFeedbackCoordinator(settings: restored, glab: fixture.glab, canAutomate: { _ in true }, verify: { input, _, _ in
                fixture.inputs.append(input)
                let completed = scenario != "missingProof" ? input.blockedFollowUps.map(\.runID) : []
                return .init(notes: [.init(noteID: 10, state: .addressed,
                    reason: "The overview adds no independent request. The correction and published reply cover it in full.",
                    informationalPurpose: .reviewSummary, publishedReplyNoteID: 14)], completedBlockedRunIDs: completed)
            })
            defer { coordinator.cancel() }
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested.formUnion(notes) }

            try await fixture.run(coordinator)

            let input = try #require(fixture.inputs.first)
            #expect(input.discussions.compactMap(\.id) == ["overview"])
            #expect(input.resolvedOverviewReplyEvidence?.compactMap(\.id) == ["finding"])
            #expect(input.blockedFollowUps.map(\.selectedFeedbackIDs) == (scenario == "changedFinding" ? [] : [[10, 11]]))
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            let fingerprint = ReviewVerdict.fingerprint(try fixture.discussions())
            #expect(status.reconciles(restoredJob, request: request, discussionFingerprint: fingerprint) == (scenario == "verified"))
            #expect(AssistantJobExecution.hasUnfinishedWork(in: restored.assistantHandoffs, for: work, username: "me",
                currentRequest: request, feedbackStatus: status, discussionFingerprint: fingerprint) == (scenario != "verified"))
            #expect(restored.assistantHandoffs.map(\.id) == [job.id] && restored.assistantHandoffs.first?.execution == job.execution)
            #expect(restored.authorFeedbackAttempts == attempts && requested.isEmpty && status.replyNoteIDs.isEmpty)
            #expect(fixture.gitlab.text("drafts.json") == "[]")
            #expect(fixture.gitlab.requests.allSatisfy { $0.method == "GET" })
        }
    }

    @Test func aDefaultDraftDoesNotStartPaidFeedbackVerification() async throws {
        try await withFixture { fixture in
            let draft = Fixture.request.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true")
            try fixture.write("request.json", draft)
            let coordinator = fixture.coordinator()
            try fixture.start(coordinator, requestJSON: draft)
            await Task.yield()
            #expect(!fixture.verified && fixture.inputs.isEmpty)
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)
            #expect(!fixture.resolved && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: [false, true])
    func forceOnDraftCanRequestScopedFixesAndForceOffRevokesThem(_ revoke: Bool) async throws {
        try await withFixture { fixture in
            let target = MRAutomationScope.Target(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            fixture.settings.automation.scope.setManualChoice(.forceOn, for: target)
            let draft = Fixture.request.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true")
            try fixture.write("request.json", draft)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .blocking, reason: "A scoped correction is still required")
            ]), duringVerification: {
                if revoke { fixture.settings.automation.scope.setManualChoice(.paused, for: target) }
            })
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { request, notes, _, _ in
                #expect(request.draft == true)
                requested = notes
            }
            try await fixture.run(coordinator, requestJSON: draft)
            #expect(fixture.verified)
            #expect(requested == (revoke ? [] : [10]))
            #expect(!fixture.resolved)
        }
    }

    @Test(arguments: [0, 1])
    func forceOnDraftResolvesAcceptedFeedbackOnlyWithoutPendingReplies(_ pendingDrafts: Int) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.scope.setManualChoice(.forceOn,
                for: .init(host: Fixture.host, username: "me", projectID: 1, iid: 2))
            let draft = Fixture.request.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true")
            try fixture.write("request.json", draft)
            if pendingDrafts > 0 {
                try fixture.write("drafts.json", #"[{"id":30,"author_id":3,"discussion_id":"thread-a","note":"Private reply awaiting publication"}]"#)
            }
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator, requestJSON: draft, drafts: pendingDrafts)
            #expect(fixture.verified)
            #expect(fixture.resolved == (pendingDrafts == 0))
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == (pendingDrafts == 0 ? .complete : .waitingPublication))
        }
    }

    @Test func approvedReviewerCannotWaiveAPublishedReplyBeforeStoppedAttemptReconciliation() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            try fixture.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Fix A and explain the result.","resolvable":true,"resolved":false,"created_at":"2026-01-01T10:00:00Z"}]}]"#)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Stopped feedback", prompt: "Handle feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: .interrupted, finishedAt: Date(timeIntervalSince1970: 2)), workflow: .followUp,
                expectedHeadSHA: request.sha)
            fixture.settings.assistantHandoffs = [job]
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            let fingerprint = ReviewVerdict.fingerprint(try fixture.discussions())
            #expect(status.findings.first?.state == .needsReply)
            #expect(!status.reconciles(job, request: request, discussionFingerprint: fingerprint))
            #expect(AssistantJobExecution.hasUnfinishedWork(in: [job], for: job.key.work, username: "me",
                currentRequest: request, feedbackStatus: status, discussionFingerprint: fingerprint))
            #expect(fixture.settings.assistantHandoffs[0].execution?.state == .interrupted)
            #expect(fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: [false, true])
    func completedFollowUpReadFailureKeepsCooldownWithoutItsSuccessfulAssessmentCache(priorAssessment: Bool) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let state = RetryState()
            state.recovered = priorAssessment
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { _, _, _ in
                    state.calls += 1
                    if state.recovered { return .init(notes: [.init(noteID: 10, state: .addressed, reason: "Current evidence verified")]) }
                    throw ReReviewVerifier.VerificationError.failed
                }, retryWait: { _ in await Task.yield() }, now: { state.now })
            if priorAssessment { try await fixture.run(coordinator) }
            let baseline = state.calls
            state.recovered = false
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            fixture.settings.assistantHandoffs.append(.init(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Completed feedback", prompt: "Handle feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: .succeeded, finishedAt: Date(timeIntervalSince1970: 2)), workflow: .followUp,
                expectedHeadSHA: request.sha))
            try await fixture.run(coordinator)
            #expect(state.calls == baseline + 3)
            try await fixture.run(coordinator)
            #expect(state.calls == baseline + 3)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .failed)
            state.now = state.now.addingTimeInterval(ReadOnlyAssessmentRetry.cooldown + 1)
            state.recovered = true
            try await fixture.run(coordinator)
            #expect(state.calls == baseline + 4)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
        }
    }

    @Test func successfulNoChangeFollowUpRequiresANewAssessmentBeforeItsResidualWorkCanBeReused() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .blocking, reason: "The observed defect is independently unresolved")
            ]))
            try await fixture.run(coordinator)
            #expect(fixture.inputs.count == 1)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            fixture.settings.assistantHandoffs.append(.init(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Completed feedback", prompt: "Handle feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: .succeeded, finishedAt: Date(timeIntervalSince1970: 2), summary: "No source change"),
                taskPrompt: "Handle feedback", mergeRequestURL: request.webURL, workflow: .followUp,
                expectedHeadSHA: request.sha))

            try await fixture.run(coordinator)
            let deadline = ContinuousClock.now + .seconds(5)
            while fixture.inputs.count < 2, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(fixture.inputs.count == 2)
            #expect(fixture.inputs.last?.completedFollowUp?.runID == fixture.settings.assistantHandoffs.last?.id)
            #expect(fixture.inputs.last?.completedFollowUp?.summary == "No source change")
            try await fixture.run(coordinator)
            #expect(fixture.inputs.count == 2)
            #expect(fixture.resolutionPosts == 0)
        }
    }

    @Test(arguments: [AssistantJobExecution.State.interrupted, .cancelled, .failed])
    func freshFeedbackPostconditionsRetireOnlyTheStoppedAttemptAttention(state: AssistantJobExecution.State) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: Fixture.host, projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Stopped feedback", prompt: "Handle feedback", createdAt: Date(timeIntervalSince1970: 1),
                allowsPush: false, feedbackNoteIDs: [10], followUpPushAllowed: true,
                execution: .init(state: state, finishedAt: Date(timeIntervalSince1970: 2), error: "Original attempt"),
                taskPrompt: "Handle feedback", mergeRequestURL: request.webURL, workflow: .followUp,
                expectedHeadSHA: request.sha)
            fixture.settings.assistantHandoffs = [job]
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
                url: request.webURL, authorFeedbackStatus: status,
                observedDiscussionFingerprint: ReviewVerdict.fingerprint(try fixture.discussions()),
                mergeRequest: request, isAuthored: true)
            let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
            #expect(!row.stoppedJobNeedsAttention)
            #expect(!row.needsAttention)
            #expect(MRHumanAction(row: row, assistantReady: true) == nil)
            #expect(!AssistantJobExecution.hasUnfinishedWork(in: [job], for: job.key.work, username: "me",
                currentRequest: request, feedbackStatus: status, discussionFingerprint: item.observedDiscussionFingerprint))
            #expect(AssistantJobExecution.hasUnfinishedWork(in: [job], for: job.key.work, username: "me",
                currentRequest: request, feedbackStatus: status, discussionFingerprint: "changed conversation"))
            #expect(fixture.settings.assistantHandoffs[0].execution?.state == state)
            #expect(!fixture.resolved)

            item.catalogIssues.insert(.conflict)
            let conflict = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
            #expect(conflict.needsAttention)
            #expect(MRHumanAction(row: conflict, assistantReady: true)?.kind == .intent)

            item.catalogIssues.remove(.conflict)
            item.observedDiscussionFingerprint = "changed conversation"
            let stale = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
            #expect(stale.stoppedJobNeedsAttention)
        }
    }

    @Test(arguments: VerificationThinking.allCases)
    func passesTheSelectedThinkingToFeedbackVerification(_ thinking: VerificationThinking) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.verificationThinking = thinking
            try await fixture.run(fixture.coordinator())
            #expect(fixture.inputs.map(\.thinking) == [thinking])
        }
    }

    @MainActor private final class RetryState {
        var calls = 0
        var now = Date()
        var recovered = false
        weak var coordinator: AuthorFeedbackCoordinator?
    }

    @Test func transientVerificationFailureRetriesBeforeFeedbackActions() async throws {
        try await withFixture { fixture in
            var calls = 0
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { _, _, _ in
                    calls += 1
                    if calls == 1 { throw ReReviewVerifier.VerificationError.failed }
                    return .init(notes: [.init(noteID: 10, state: .addressed, reason: "The current fix is verified")])
                }, retryWait: { _ in await Task.yield() })
            try await fixture.run(coordinator)
            #expect(calls == 2)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
            #expect(fixture.resolutionPosts == 1)
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.uncertain, .blocking])
    func completedSemanticVerdictIsReusedWhenFinalMRReadFails(_ verdict: ReReviewAssessment.Note.State) async throws {
        try await withFixture { fixture in
            try fixture.write("fail-request-once", "yes")
            let state = RetryState()
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { _, _, _ in
                    state.calls += 1
                    return .init(notes: [.init(noteID: 10, state: verdict, reason: "A completed semantic verdict")])
                }, retryWait: { _ in await Task.yield() })
            try await fixture.run(coordinator)
            #expect(state.calls == 1)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
            #expect(fixture.resolutionPosts == 0)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let discussions = try fixture.discussions()
            let fingerprint = try #require(ReviewVerdict.fingerprint(discussions))
            #expect(coordinator.assessment(for: request, fingerprint: fingerprint)?.notes.first?.state == verdict)
        }
    }

    @Test func changedDiscussionDuringVerificationCannotStartFollowUpForTheOldComment() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.authorFeedback.isEnabled = true
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { _, _, _ in
                    try fixture.write("discussions.json", "[\(Fixture.thread.replacingOccurrences(of: "Fix A", with: "Fix B"))]")
                    fixture.verified = true
                    return .init(notes: [.init(noteID: 10, state: .blocking, reason: "Fix A remains open")])
                }, retryWait: { _ in })
            var launched = false
            coordinator.onNeedsWork = { _, _, _, _ in launched = true }

            try await fixture.run(coordinator)

            #expect(!launched)
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)
        }
    }

    @Test func failureAfterResolutionDoesNotReplayTheFeedbackProcess() async throws {
        try await withFixture { fixture in
            try fixture.write("fail-discussions-after-resolution", "yes")
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .failed)
            #expect(coordinator.status(projectID: 1, iid: 2)?.isReadOnlyFailure == false)
            try await fixture.run(coordinator)
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)
            #expect(fixture.inputs.count == 1)
            #expect(fixture.resolutionPosts == 1)
        }
    }

    @Test(arguments: ["cooldown", "dependency"], [false, true])
    func exhaustedReadOnlyBudgetStaysBoundedAcrossQueuedRefreshes(_ recovery: String, excludedParticipant: Bool) async throws {
        try await withFixture { fixture in
            if excludedParticipant {
                fixture.settings.reviewParticipationPreferences.exclude(
                    .init(host: Fixture.host, entityID: 99, label: "@observer"), username: "me")
            }
            let state = RetryState()
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { input, _, _ in
                    #expect(input.excludedReplyAuthorIDs == (excludedParticipant ? [99] : []))
                    state.calls += 1
                    if state.recovered { return .init(notes: [.init(noteID: 10, state: .addressed, reason: "Current evidence recovered")]) }
                    throw ReReviewVerifier.VerificationError.failed
                }, retryWait: { _ in
                    let running = try #require(state.coordinator)
                    #expect(running.status(projectID: 1, iid: 2)?.phase == .checking)
                    try fixture.start(running)
                    await Task.yield()
                }, now: { state.now })
            state.coordinator = coordinator
            let running = coordinator
            try await fixture.run(running)
            for _ in 0..<20 { await Task.yield() }
            try await fixture.run(running)
            #expect(state.calls == 3)
            let status = try #require(running.status(projectID: 1, iid: 2))
            #expect(status.phase == .failed && status.isReadOnlyFailure)
            #expect(status.reviewParticipationRevision == fixture.settings.reviewParticipationPreferences.revision(host: Fixture.host, username: "me"))
            #expect(status.failureReason?.isEmpty == false)
            let failures = fixture.settings.automationEvents.filter { $0.action == .verification && $0.state == .failed }
            #expect(failures.count == 1)
            #expect(failures.first?.target.iid == 2)
            #expect(failures.first?.createdAt == state.now)
            #expect(fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
            if recovery == "cooldown" { state.now = state.now.addingTimeInterval(ReadOnlyAssessmentRetry.cooldown + 1) }
            else { running.retryReadOnlyFailures() }
            state.recovered = true
            try await fixture.run(running)
            #expect(state.calls == 4)
            #expect(running.status(projectID: 1, iid: 2)?.phase == .complete)
            #expect(fixture.resolutionPosts == 1)
        }
    }

    @Test(arguments: [false, true], ["participation", "configuration"])
    func queuedStaleParticipationInputCannotLeaveCheckingOrEraseANewerSnapshot(_ refreshCurrent: Bool, change: String) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            fixture.settings.reviewParticipationPreferences.exclude(
                .init(host: Fixture.host, entityID: 99, label: "@observer"), username: "me")
            let originalRequest = Fixture.request
            func requestJSON(_ iid: Int) -> String {
                originalRequest.replacingOccurrences(of: "\"iid\":2", with: "\"iid\":\(iid)")
                    .replacingOccurrences(of: "/merge_requests/2\"", with: "/merge_requests/\(iid)\"")
            }
            let original = try #require(fixture.gitlab.handler)
            fixture.gitlab.handler = { call in
                for iid in [3, 4] where call.endpoint == "/projects/1/merge_requests/\(iid)" {
                    return InMemoryGitLab.output(requestJSON(iid))
                }
                return try await original(call)
            }
            var calls: [Int: Int] = [:]
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { input, _, _ in
                    let iid = try #require(input.target?.iid)
                    calls[iid, default: 0] += 1
                    if iid != 4 {
                        fixture.gitlab.write("entered-\(iid)")
                        try await fixture.gitlab.waitFor("release-slots")
                    }
                    return .init(notes: [.init(noteID: 10, state: .addressed, reason: "Current source and published reply verified")])
                }, retryWait: { _ in })
            try fixture.start(coordinator)
            try await fixture.gitlab.waitFor("entered-2")
            try fixture.start(coordinator, requestJSON: requestJSON(3))
            try await fixture.gitlab.waitFor("entered-3")
            try fixture.start(coordinator, requestJSON: requestJSON(4))
            #expect(coordinator.status(projectID: 1, iid: 4)?.phase == .checking)

            if change == "participation" {
                fixture.settings.reviewParticipationPreferences.exclude(
                    .init(host: Fixture.host, entityID: 100, label: "@another-observer"), username: "me")
            } else {
                let thinking = try #require(VerificationThinking.allCases.first { $0 != fixture.settings.automation.verificationThinking })
                fixture.settings.automation.verificationThinking = thinking
            }
            let currentRevision = fixture.settings.reviewParticipationPreferences.revision(host: Fixture.host, username: "me")
            if refreshCurrent { try fixture.start(coordinator, requestJSON: requestJSON(4)) }
            fixture.gitlab.write("release-slots")
            let deadline = ContinuousClock.now + .seconds(3)
            while [2, 3, 4].contains(where: { coordinator.status(projectID: 1, iid: $0)?.phase == .checking }),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect([2, 3, 4].allSatisfy { coordinator.status(projectID: 1, iid: $0)?.phase != .checking })
            #expect((calls[4] ?? 0) == (refreshCurrent ? 1 : 0))
            if refreshCurrent {
                let status = try #require(coordinator.status(projectID: 1, iid: 4))
                #expect(status.phase == .complete && status.reviewParticipationRevision == currentRevision)
            }
            #expect(fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: [false, true])
    func staleVerificationCancellationCannotEraseAReplacementSnapshot(_ invalidate: Bool) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            fixture.settings.reviewParticipationPreferences.exclude(
                .init(host: Fixture.host, entityID: 99, label: "@observer"), username: "me")
            var calls = 0
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { _, _, _ in
                    calls += 1
                    if calls == 1 {
                        fixture.gitlab.write("entered-stale-verification")
                        try await fixture.gitlab.waitFor("release-stale-verification")
                        throw CancellationError()
                    }
                    return .init(notes: [.init(noteID: 10, state: .addressed, reason: "Current source and reply verified")])
                }, retryWait: { _ in })
            try fixture.start(coordinator)
            try await fixture.gitlab.waitFor("entered-stale-verification")
            if invalidate { coordinator.invalidate(projectID: 1, iid: 2) }
            fixture.settings.reviewParticipationPreferences.exclude(
                .init(host: Fixture.host, entityID: 100, label: "@another-observer"), username: "me")
            let revision = fixture.settings.reviewParticipationPreferences.revision(host: Fixture.host, username: "me")
            try fixture.start(coordinator)
            fixture.gitlab.write("release-stale-verification")
            let deadline = ContinuousClock.now + .seconds(3)
            while coordinator.status(projectID: 1, iid: 2)?.phase != .complete, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete && status.reviewParticipationRevision == revision)
            #expect(calls == 2 && fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test func accountChangeDuringReadOnlyBackoffPreventsActionsAndFurtherAttempts() async throws {
        try await withFixture { fixture in
            var calls = 0
            let coordinator = AuthorFeedbackCoordinator(settings: fixture.settings, glab: fixture.glab,
                canAutomate: { _ in true }, verify: { _, _, _ in
                    calls += 1
                    throw ReReviewVerifier.VerificationError.failed
                }, retryWait: { _ in fixture.glab.currentUsername = "another-account" })
            try fixture.start(coordinator)
            let deadline = ContinuousClock.now + .seconds(5)
            while fixture.glab.currentUsername == "me", ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            for _ in 0..<20 { await Task.yield() }
            #expect(calls == 1)
            #expect(fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.blocking, .uncertain, .addressed])
    func unrelatedPrivateDraftDoesNotSuppressIncomingFeedback(state: ReReviewAssessment.Note.State) async throws {
        try await withFixture { fixture in
            // given
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            try fixture.write("drafts.json", #"[{"id":30,"author_id":3,"discussion_id":"thread-a","note":"An uncertain earlier reply"}]"#)
            let incoming = Fixture.condition.replacingOccurrences(of: "\"resolvable\":false", with: "\"resolvable\":true,\"resolved\":false")
            try fixture.write("discussions.json", "[\(Fixture.thread),\(incoming)]")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .uncertain, reason: "Earlier reply still needs evidence"),
                .init(noteID: 20, state: state, reason: "Independent incoming feedback needs a follow-up")
            ]))
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }

            // when
            try await fixture.run(coordinator, drafts: 1)

            // then
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(requested == [20])
            #expect(status.followUpNoteIDs == [20])
            #expect(status.phase == .waitingPublication && status.pendingDraftCount == 1)
            #expect(!fixture.resolved)
            #expect(fixture.gitlab.data("drafts.json")
                == Data(#"[{"id":30,"author_id":3,"discussion_id":"thread-a","note":"An uncertain earlier reply"}]"#.utf8))
        }
    }

    @Test(arguments: [7, 8], ["readyMissing", "readyPublished", "draftMissing", "draftPublished", "pendingDraftMissing"])
    func addressedChildKeepsThreadReplyIndicatorAndDispatchesItsExactNote(childAuthorID: Int, scenario: String) async throws {
        try await withFixture { fixture in
            let draft = scenario.hasPrefix("draft")
            let published = scenario.hasSuffix("Published")
            let pendingDrafts = scenario == "pendingDraftMissing" ? 1 : 0
            let readOnly = pendingDrafts > 0
            if draft {
                fixture.settings.automation.scope.setManualChoice(.forceOn,
                    for: .init(host: Fixture.host, username: "me", projectID: 1, iid: 2))
            }
            let requestJSON = Fixture.request.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":\(draft)")
            try fixture.write("request.json", requestJSON)
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            if pendingDrafts > 0 {
                try fixture.write("drafts.json", #"[{"id":30,"author_id":3,"discussion_id":"thread-a","note":"A private reply in the assessed thread"}]"#)
            }
            let authorReply = published ? #",{"id":30,"author":{"id":3,"username":"me"},"system":false,"body":"The scoped correction is verified.","resolvable":true,"resolved":false}"# : ""
            try fixture.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Positive acknowledgement","resolvable":true,"resolved":false},{"id":20,"author":{"id":\#(childAuthorID),"username":"reviewer"},"system":false,"body":"Please also rename X","resolvable":true,"resolved":false}\#(authorReply)]}]"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "The root requests no action"),
                .init(noteID: 20, state: .addressed, reason: "The child correction is verified")
            ]))
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            try await fixture.run(coordinator, requestJSON: requestJSON, drafts: pendingDrafts)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.replyNoteIDs == (published ? [] : [10]))
            let expectedWork: Set<Int> = !readOnly && !published ? [20] : []
            #expect(status.followUpNoteIDs == expectedWork && requested == expectedWork)
            #expect(status.phase == (pendingDrafts > 0 ? .waitingPublication : .complete))
            #expect(status.needsAttention == !published)
            if !readOnly { #expect(status.findings.first?.state == (published ? .waitingAcceptance : .needsReply)) }
            #expect(status.findings.allSatisfy { !$0.canResolve })
            #expect(!fixture.resolved)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(requestJSON.utf8))
            let discussions = try fixture.discussions()
            var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
                url: request.webURL, discussionObservation: .unresolvedIncoming, mergeRequest: request, isAuthored: true,
                feedback: discussions.flatMap(\.notes).filter { $0.author?.id != 3 })
            item.observedDiscussionFingerprint = ReviewVerdict.fingerprint(discussions)
            item.authorFeedbackStatus = status
            let visible = item.presentingVerifiedAuthorFeedback()
            #expect(visible.feedback.contains { $0.id == 20 } == !published)
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.informational, .addressed])
    func openRootRequiresAnAuthorReplyOnlyForAddressedActionableFeedback(state: ReReviewAssessment.Note.State) async throws {
        try await withFixture { fixture in
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            try fixture.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Scoped feedback","resolvable":true,"resolved":false}]}]"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: state, reason: "Current scoped feedback assessment")
            ]))
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            try await fixture.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            let requiresReply = state == .addressed
            #expect(status.phase == .complete)
            #expect(status.replyNoteIDs == (requiresReply ? [10] : []))
            #expect(status.followUpNoteIDs == (requiresReply ? [10] : []))
            #expect(requested == (requiresReply ? [10] : []))
            #expect(status.findings.first?.state == (requiresReply ? .needsReply : .waitingAcceptance))
            #expect(status.findings.allSatisfy { !$0.canResolve })
            #expect(!fixture.resolved)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
                url: request.webURL, discussionObservation: .unresolvedIncoming, mergeRequest: request, isAuthored: true,
                feedback: [try #require(fixture.discussions().first?.notes.first)])
            item.observedDiscussionFingerprint = ReviewVerdict.fingerprint(try fixture.discussions())
            item.authorFeedbackStatus = status
            let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: nil, intents: [],
                attentionPresentation: item.presentingVerifiedAuthorFeedback())
            #expect(row.needsAttention == requiresReply)
            #expect((MRHumanAction(row: row, assistantReady: true)?.action == .handleFeedback) == requiresReply)
        }
    }

    @Test(arguments: ["none", "own", "other", "ownLaterPage", "ghost"])
    func purelyInformationalThreadReceivesOneThumbsUpAndResolvesWithoutApproval(existingReaction: String) async throws {
        try await withFixture { fixture in
            let thread = #"{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"The scoped error mapping looks good.","resolvable":true,"resolved":false}]}"#
            try fixture.write("discussions.json", "[\(thread)]")
            try fixture.write("resolved.json", thread.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            let ownAward = #"[{"id":40,"name":"thumbsup","user":{"id":3,"username":"me"}}]"#
            let otherAward = #"[{"id":41,"name":"thumbsup","user":{"id":8,"username":"other"}}]"#
            if existingReaction == "own" { try fixture.write("awards.json", ownAward) }
            if existingReaction == "other" { try fixture.write("awards.json", otherAward) }
            if existingReaction == "ghost" { try fixture.write("awards.json", #"[{"id":41,"name":"thumbsup","user":null}]"#) }
            if existingReaction == "ownLaterPage" { try fixture.write("awards.json", otherAward + "\n" + ownAward) }
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "A positive acknowledgement with no request or condition", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]))
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            try await fixture.run(coordinator)
            #expect(fixture.reactionPosts == (["own", "ownLaterPage"].contains(existingReaction) ? 0 : 1))
            #expect(fixture.resolved)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete)
            #expect(status.acceptedReviewerIDs.isEmpty)
            #expect(status.replyNoteIDs.isEmpty && requested.isEmpty)
            #expect(!status.needsAttention)
        }
    }

    @Test(arguments: ["humanSummary", "humanAIHelp", "botSummary", "botNoFindings", "botCodeShape", "botConcrete", "serviceSummary", "serviceConcrete", "automatedReport", "automatedStatus", "unclearPurpose", "unknownAccount", "failedIdentity", "wrongIdentity", "legacyBotPurpose", "legacyRegularPurpose"])
    func courtesyReactionUsesAccountIdentityAndCommentPurposeIndependentlyOfResolution(_ scenario: String) async throws {
        try await withFixture { fixture in
            let isBot = scenario.hasPrefix("bot") || scenario == "legacyBotPurpose"
            let service = scenario.hasPrefix("service")
            let concrete = scenario.hasSuffix("Concrete")
            let purpose = concrete ? "concreteCodeReviewFeedback" : scenario == "automatedReport" ? "automatedReviewReport"
                : ["automatedStatus", "unclearPurpose"].contains(scenario) ? "other" : "reviewSummary"
            let body = scenario == "humanAIHelp" ? "I used AI to help review this change; it looks good."
                : concrete ? "The null guard in Parser.read now safely rejects the missing header."
                : scenario == "automatedReport" ? "No findings. Generated by Review Runner. Pipeline: https://example.test/pipelines/1"
                : scenario == "automatedStatus" ? "Changelog entry has been automatically generated and committed to your branch."
                : scenario == "botNoFindings" ? "Review complete; no findings."
                : scenario == "botCodeShape" ? "The code is organized clearly and follows the existing module structure."
                : "Review summary: checks passed and the change looks good."
            let thread = #"{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"reviewer"},"system":false,"body":"\#(body)","resolvable":true,"resolved":false}]}"#
            try fixture.write("discussions.json", "[\(thread)]")
            try fixture.write("resolved.json", thread.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            let identity = scenario == "unknownAccount" ? #"{"id":7,"username":"reviewer"}"#
                : #"{"id":\#(scenario == "wrongIdentity" ? 99 : 7),"username":"reviewer","bot":\#(isBot),"user_type":"\#(service ? "service_account" : "human")"}"#
            try fixture.write("reviewer.json", identity)
            if scenario == "failedIdentity" { try fixture.write("fail-reviewer", "yes") }
            let purposeField = ["legacyBotPurpose", "legacyRegularPurpose"].contains(scenario) ? "" : #","informationalPurpose":"\#(purpose)""#
            let assessment = try JSONDecoder().decode(ReReviewAssessment.self, from: Data(
                #"{"notes":[{"noteID":10,"state":"informational","reason":"No remaining expectation","informationalAcknowledgementSafe":true\#(purposeField)}]}"#.utf8))
            let coordinator = fixture.coordinator(assessment: assessment)

            try await fixture.run(coordinator)

            let reacts = ["humanSummary", "humanAIHelp", "botConcrete", "serviceConcrete"].contains(scenario)
            #expect(fixture.reactionPosts == (reacts ? 1 : 0))
            #expect(fixture.resolved)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete && !status.needsAttention)
        }
    }

    @Test func resolvedInformationalHistoryReceivesNoNewReactionOrLiveAcknowledgementReads() async throws {
        try await withFixture { fixture in
            try fixture.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"The mapping looks good.","resolvable":true,"resolved":true}]}]"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "A closed historical acknowledgement", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]))
            try fixture.start(coordinator)
            #expect(fixture.inputs.isEmpty)
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)
            #expect(fixture.reactionPosts == 0 && fixture.awardReads == 0 && fixture.userReads == 0)
            #expect(fixture.resolutionPosts == 0)
        }
    }

    @Test func acknowledgedSummaryDoesNotRepeatAwardOrLiveAccountReadsAfterANewHead() async throws {
        try await withFixture { fixture in
            try fixture.write("discussions.json", #"[{"id":"summary","notes":[{"id":20,"author":{"id":7,"username":"alice"},"system":false,"body":"Review complete, all good.","resolvable":false}]}]"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 20, state: .informational, reason: "A pure review acknowledgement", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]))
            try await fixture.run(coordinator)
            let reads = fixture.awardReads
            let accounts = fixture.userReads
            #expect(fixture.reactionPosts == 1 && reads == 2)
            let updated = Fixture.request.replacingOccurrences(of: Fixture.sha, with: String(repeating: "b", count: 40))
            try fixture.write("request.json", updated)
            try await fixture.run(coordinator, requestJSON: updated)
            #expect(fixture.reactionPosts == 1)
            #expect(fixture.awardReads == reads && fixture.userReads == accounts)
        }
    }

    @Test func freshInformationalWorkIsBoundedAndLaterCandidatesProgressOnNextProcess() async throws {
        try await withFixture { fixture in
            let ids = Array(20..<40)
            let summaries = ids.map { id in
                #"{"id":"summary-\#(id)","notes":[{"id":\#(id),"author":{"id":7,"username":"alice"},"system":false,"body":"Review section \#(id) looks good.","resolvable":false}]}"#
            }
            try fixture.write("discussions.json", "[" + summaries.joined(separator: ",") + "]")
            let coordinator = fixture.coordinator(assessment: .init(notes: ids.map {
                .init(noteID: $0, state: .informational, reason: "A pure positive review summary", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            }))
            try await fixture.run(coordinator)
            #expect(fixture.reactionPosts == 4 && fixture.awardReads == 8)
            #expect(fixture.userReads <= 4)
            try fixture.start(coordinator)
            let deadline = ContinuousClock.now + .seconds(15)
            while fixture.awardReads < 16 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(fixture.reactionPosts == 8 && fixture.awardReads == 16)
            #expect(fixture.userReads <= 8)
        }
    }

    @Test func pureInformationalGeneralNoteReceivesReactionWithoutResolution() async throws {
        try await withFixture { fixture in
            try fixture.write("discussions.json", #"[{"id":"summary","notes":[{"id":20,"author":{"id":7,"username":"alice"},"system":false,"body":"Review complete, all good.","resolvable":false}]}]"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 20, state: .informational, reason: "A pure review acknowledgement", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]))
            try await fixture.run(coordinator)
            #expect(fixture.reactionPosts == 1)
            #expect(!fixture.resolved)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete && !status.needsAttention)
            #expect(status.acceptedReviewerIDs.isEmpty && status.replyNoteIDs.isEmpty)
        }
    }

    @Test(arguments: ["GET", "POST"])
    func failedReactionCannotSuppressIndependentFeedbackOrReplayOnEveryPoll(_ phase: String) async throws {
        try await withFixture { fixture in
            let praise = #"{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"The scoped mapping looks good.","resolvable":true,"resolved":false}]}"#
            try fixture.write("discussions.json", "[\(praise),\(Fixture.condition)]")
            try fixture.write("resolved.json", praise.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
            try fixture.write(phase == "GET" ? "fail-award-read" : "fail-award", "yes")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "No remaining expectation in this thread", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary),
                .init(noteID: 20, state: .blocking, reason: "The independent rename still needs work")
            ]))
            var requested: Set<Int> = []
            var dispatches = 0
            coordinator.onNeedsWork = { _, notes, _, _ in requested.formUnion(notes); dispatches += 1 }
            try await fixture.run(coordinator)
            try fixture.start(coordinator)
            let deadline = ContinuousClock.now + .seconds(15)
            while dispatches < 2 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(dispatches == 2)
            #expect(requested == [20])
            #expect(fixture.reactionPosts == (phase == "GET" ? 0 : 1))
            #expect(fixture.awardReads == 1)
            #expect(fixture.resolved)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete && status.followUpNoteIDs == [20])
            #expect(!status.findings.contains { $0.id == 10 && $0.state == .needsVerification })
        }
    }

    @Test(arguments: ["denied", "responseLostButClosed"])
    func informationalResolutionFailureIsReconciledAndRemainsVisibleWhileFenced(_ scenario: String) async throws {
        try await withFixture { fixture in
            let praise = #"{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"The scoped mapping looks good.","resolvable":true,"resolved":false}]}"#
            try fixture.write("discussions.json", "[\(praise)]")
            try fixture.write("resolved.json", praise.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
            try fixture.write(scenario == "denied" ? "deny-resolve" : "lose-resolve-response", "yes")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "No remaining expectation", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]))
            try await fixture.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete)
            #expect(fixture.resolutionPosts == 1)
            if scenario == "denied" {
                #expect(!fixture.resolved)
                #expect(status.needsAttention)
                #expect(status.findings.first?.state == .needsVerification)
                #expect(status.findings.first?.reason?.isEmpty == false)
                #expect(!status.addressedNoteIDs.contains(10))
            } else {
                #expect(fixture.resolved)
                #expect(!status.needsAttention && status.findings.isEmpty)
            }
            // The cached content is unchanged. A subsequent poll must not replay the PUT or
            // replace a verified closure failure with a ready-to-resolve finding.
            try fixture.start(coordinator)
            try await Task.sleep(for: .milliseconds(250))
            #expect(fixture.resolutionPosts == 1)
            if scenario == "denied" {
                let refreshed = try #require(coordinator.status(projectID: 1, iid: 2))
                #expect(refreshed.needsAttention)
                #expect(refreshed.findings.first?.state == .needsVerification)
                fixture.gitlab.remove("deny-resolve")
                coordinator.invalidate(projectID: 1, iid: 2)
                try await fixture.run(coordinator)
                #expect(fixture.resolutionPosts == 2 && fixture.resolved)
                #expect(coordinator.status(projectID: 1, iid: 2)?.needsAttention == false)
            } else {
                #expect(coordinator.status(projectID: 1, iid: 2) == nil)
                #expect(fixture.inputs.count == 1)
            }
        }
    }

    @Test(arguments: ["head", "otherThread"])
    func unrelatedRevisionChangesDoNotReplayAFailedResolution(_ change: String) async throws {
        try await withFixture { fixture in
            let praise = #"{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"The scoped mapping looks good.","resolvable":true,"resolved":false}]}"#
            try fixture.write("discussions.json", "[\(praise),\(Fixture.condition)]")
            try fixture.write("deny-resolve", "yes")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "No remaining expectation in this thread", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary),
                .init(noteID: 20, state: .blocking, reason: "The independent rename remains outstanding")
            ]))
            try await fixture.run(coordinator)
            #expect(fixture.resolutionPosts == 1)
            #expect(coordinator.status(projectID: 1, iid: 2)?.findings.first?.state == .needsVerification)
            let updated = change == "head" ? Fixture.request.replacingOccurrences(of: Fixture.sha, with: String(repeating: "b", count: 40)) : Fixture.request
            try fixture.write("request.json", updated)
            if change == "otherThread" {
                try fixture.write("discussions.json", "[\(praise),\(Fixture.condition.replacingOccurrences(of: "rename X", with: "rename Y"))]")
            }
            try await fixture.run(coordinator, requestJSON: updated)
            #expect(fixture.resolutionPosts == 1)
            #expect(coordinator.status(projectID: 1, iid: 2)?.findings.first?.state == .needsVerification)
            // A real edit of the target thread permits a newly assessed attempt.
            let editedPraise = praise.replacingOccurrences(of: "mapping looks good.", with: "mapping and scope look good.")
            try fixture.write("discussions.json", "[\(editedPraise),\(Fixture.condition)]")
            try fixture.write("resolved.json", editedPraise.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
            fixture.gitlab.remove("deny-resolve")
            try await fixture.run(coordinator, requestJSON: updated)
            #expect(fixture.resolutionPosts == 2 && fixture.resolved)
        }
    }

    @Test func validatedResolutionDoesNotBecomeAFailureWhenItsAdditionalReadFails() async throws {
        try await withFixture { fixture in
            let praise = #"{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"The scoped mapping looks good.","resolvable":true,"resolved":false}]}"#
            try fixture.write("discussions.json", "[\(praise)]")
            try fixture.write("resolved.json", praise.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
            try fixture.write("fail-discussions-after-resolution", "yes")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "No remaining expectation", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]))
            try await fixture.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(fixture.resolutionPosts == 1 && fixture.resolved)
            #expect(status.phase == .complete && !status.needsAttention)
            #expect(status.findings.isEmpty)
        }
    }

    @Test func editedThreadAfterAwardLookupCannotReceiveReaction() async throws {
        try await withFixture { fixture in
            let thread = #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Looks good.","resolvable":true,"resolved":false}]}]"#
            try fixture.write("discussions.json", thread)
            try fixture.write("changed-discussions.json", thread.replacingOccurrences(of: "Looks good.", with: "Please also add coverage."))
            try fixture.write("change-after-award-read", "yes")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "No request or condition", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]))
            try await fixture.run(coordinator)
            #expect(fixture.reactionPosts == 0 && !fixture.resolved)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase != .complete)
        }
    }

    @Test(arguments: ["draftMR", "pendingDraft", "disabled", "head", "account", "comment"])
    func informationalAcknowledgementPreservesPolicyAndFreshEvidenceGuards(_ scenario: String) async throws {
        try await withFixture { fixture in
            let thread = #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Looks good.","resolvable":true,"resolved":false}]}]"#
            try fixture.write("discussions.json", thread)
            let request = scenario == "draftMR" ? Fixture.request.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true") : Fixture.request
            try fixture.write("request.json", request)
            let drafts = scenario == "pendingDraft" ? 1 : 0
            if drafts > 0 { try fixture.write("drafts.json", #"[{"id":30,"author_id":3,"note":"Keep my draft"}]"#) }
            if scenario == "disabled" {
                fixture.settings.automation.autoResolveAcceptedFeedback = false
                fixture.settings.automation.authorFeedback.isEnabled = true
            }
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "A positive acknowledgement", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]), duringVerification: {
                do {
                    switch scenario {
                    case "head": try fixture.write("request.json", Fixture.request.replacingOccurrences(of: Fixture.sha, with: String(repeating: "b", count: 40)))
                    case "account": try fixture.write("user.json", #"{"id":99,"username":"me"}"#)
                    case "comment": try fixture.write("discussions.json", thread.replacingOccurrences(of: "Looks good.", with: "Please add a test first."))
                    default: break
                    }
                } catch { Issue.record(error) }
            })
            try await fixture.run(coordinator, requestJSON: request, drafts: drafts)
            #expect(fixture.reactionPosts == 0)
            #expect(!fixture.resolved)
        }
    }

    @Test func informationalThreadEditedAfterReactionCannotBeResolved() async throws {
        try await withFixture { fixture in
            let thread = #"{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Looks good.","resolvable":true,"resolved":false}]}"#
            try fixture.write("discussions.json", "[\(thread)]")
            try fixture.write("changed-discussions.json", "[\(thread.replacingOccurrences(of: "Looks good.", with: "Please also add coverage."))]")
            try fixture.write("change-after-award", "yes")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "No request or condition", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary)
            ]))
            try await fixture.run(coordinator)
            #expect(fixture.reactionPosts == 1)
            #expect(!fixture.resolved)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase != .complete)
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.blocking, .uncertain])
    func informationalRootDoesNotHideAnActionableChild(state: ReReviewAssessment.Note.State) async throws {
        try await withFixture { fixture in
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            try fixture.write("discussions.json", #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Positive acknowledgement","resolvable":true,"resolved":false},{"id":20,"author":{"id":8,"username":"bob"},"system":false,"body":"One correction still needs work","resolvable":false}]}]"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .informational, reason: "No action requested", informationalAcknowledgementSafe: true, informationalPurpose: .reviewSummary),
                .init(noteID: 20, state: state, reason: "Remaining expectation needs work or verification")
            ]))
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            try await fixture.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.replyNoteIDs.isEmpty)
            #expect(status.followUpNoteIDs == [20] && requested == [20])
            #expect(status.needsAttention)
            #expect(status.findings.first?.state == (state == .blocking ? .needsChanges : .needsVerification))
            #expect(status.findings.allSatisfy { !$0.canResolve })
            #expect(!fixture.resolved)
            #expect(fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: ["missingReply", "publishedReply", "resolved", "informational"])
    func optedInDraftAssessmentKeepsAnOwedReplyVisibleAndDispatchesOnlyMissingWork(scenario: String) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            fixture.settings.automation.scope.setManualChoice(.forceOn,
                for: .init(host: Fixture.host, username: "me", projectID: 1, iid: 2))
            let draft = Fixture.request.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true")
            try fixture.write("request.json", draft)
            if scenario != "publishedReply" {
                let thread = #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Current feedback","resolvable":true,"resolved":\#(scenario == "resolved")}]}]"#
                try fixture.write("discussions.json", thread)
            }
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: scenario == "informational" ? .informational : .addressed,
                    reason: "Current code and discussion assessed")
            ]))
            var requestedWork: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requestedWork = notes }
            if scenario == "resolved" {
                try fixture.start(coordinator, requestJSON: draft)
                #expect(fixture.inputs.isEmpty)
                #expect(coordinator.status(projectID: 1, iid: 2) == nil)
                #expect(requestedWork.isEmpty)
                return
            }
            try await fixture.run(coordinator, requestJSON: draft)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(draft.utf8))
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            let missingReply = scenario == "missingReply"
            #expect(status.phase == .complete)
            #expect(status.replyNoteIDs == (missingReply ? [10] : []))
            var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 1, iid: 2), title: request.title,
                url: request.webURL, discussionObservation: .unresolvedIncoming, mergeRequest: request, isAuthored: true,
                feedback: [try #require(fixture.discussions().first?.notes.first)])
            item.observedDiscussionFingerprint = ReviewVerdict.fingerprint(try fixture.discussions())
            item.authorFeedbackStatus = status
            let visible = item.presentingVerifiedAuthorFeedback()
            #expect(visible.feedback.compactMap(\.id) == (missingReply ? [10] : []))
            #expect(visible.needsDiscussion == missingReply)
            #expect(status.needsAttention == missingReply)
            #expect(!fixture.resolved && requestedWork == (missingReply ? [10] : []))
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.addressed, .blocking])
    func pendingReplyInTheSameThreadPreventsDuplicateDispatchAndResolution(state: ReReviewAssessment.Note.State) async throws {
        try await withFixture { fixture in
            try fixture.write("drafts.json", #"[{"id":30,"author_id":3,"discussion_id":"thread-a","note":"A private reply in the assessed thread"}]"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: state, reason: "Current scoped feedback assessed")
            ]))
            var requestedWork = false
            var notified = false
            coordinator.onNeedsWork = { _, _, _, _ in requestedWork = true }
            coordinator.onRemoteChange = { notified = true }
            try await fixture.run(coordinator, drafts: 1)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let fingerprint = try #require(ReviewVerdict.fingerprint(fixture.discussions()))
            #expect(fixture.verified)
            #expect(coordinator.assessment(for: request, fingerprint: fingerprint)?.notes.first?.state == state)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .waitingPublication)
            #expect(coordinator.status(projectID: 1, iid: 2)?.pendingDraftCount == 1)
            #expect(notified)
            #expect(!fixture.resolved && !requestedWork)
        }
    }

    @Test(arguments: [false, true])
    func unrelatedDraftsDoNotBlockOldFollowUpReconciliationButPrivateRepliesNeverCompleteIt(missingPublishedReply: Bool) async throws {
        try await withFixture { fixture in
            try fixture.write("drafts.json", #"[{"id":30,"author_id":3,"note":"Unrelated private reply"}]"#)
            if missingPublishedReply {
                let thread = #"[{"id":"thread-a","notes":[{"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Fix A","resolvable":true,"resolved":false}]}]"#
                try fixture.write("discussions.json", thread)
            }
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            fixture.settings.mrActionIntents.append(.init(id: UUID(),
                target: .init(host: Fixture.host, username: "me", projectID: 1, iid: 2), kind: .followUp,
                state: .failed, todoIDs: [], noteIDs: [10], sourceEvents: [], request: request,
                headSHA: String(repeating: "b", count: 40), error: "Earlier attempt", updatedAt: Date()))
            let coordinator = fixture.coordinator()
            let router = MergeRequestTodoRouter(settings: fixture.settings, glab: fixture.glab, canAutomate: { false })
            router.followUpAssessment = { request, discussions in
                guard let fingerprint = ReviewVerdict.fingerprint(discussions) else { return nil }
                return coordinator.assessment(for: request, fingerprint: fingerprint)
            }
            try await fixture.run(coordinator, drafts: 1)
            await router.refreshCompletionEvidence(host: Fixture.host, username: "me")
            #expect(fixture.settings.mrActionIntents[0].state == (missingPublishedReply ? .failed : .completed))
            #expect(fixture.settings.mrActionIntents[0].jobID == nil)
            #expect(!fixture.resolved && fixture.settings.assistantHandoffs.isEmpty)
        }
    }

    @Test(arguments: [ReReviewAssessment.Note.State.addressed, .blocking])
    func optedInDraftWithAPendingReplyIsAssessedReadOnlyForReconciliation(state: ReReviewAssessment.Note.State) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.scope.setManualChoice(.forceOn,
                for: .init(host: Fixture.host, username: "me", projectID: 1, iid: 2))
            let draft = Fixture.request.replacingOccurrences(of: "\"draft\":false", with: "\"draft\":true")
            try fixture.write("request.json", draft)
            try fixture.write("drafts.json", #"[{"id":30,"author_id":3,"discussion_id":"thread-a","note":"Private reply awaiting publication"}]"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: state, reason: "Current evidence assessed")
            ]))
            var requestedWork = false
            coordinator.onNeedsWork = { _, _, _, _ in requestedWork = true }

            try await fixture.run(coordinator, requestJSON: draft, drafts: 1)

            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(draft.utf8))
            let fingerprint = try #require(ReviewVerdict.fingerprint(fixture.discussions()))
            #expect(fixture.verified)
            #expect(coordinator.assessment(for: request, fingerprint: fingerprint)?.notes.first?.state == state)
            #expect(!fixture.resolved)
            #expect(!requestedWork)
        }
    }

    @Test func checkingIsBoundToTheCurrentHeadDiscussionAndSemanticContext() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let coordinator = fixture.coordinator()
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let fingerprint = try #require(ReviewVerdict.fingerprint(fixture.discussions()))
            try fixture.start(coordinator)
            #expect(coordinator.isChecking(for: request, fingerprint: fingerprint))
            #expect(!coordinator.isChecking(for: request, fingerprint: "changed discussions"))
            for changed in [Fixture.request.replacingOccurrences(of: Fixture.sha, with: String(repeating: "b", count: 40)),
                            Fixture.request.replacingOccurrences(of: "Example MR", with: "Changed requirements")] {
                let edited = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(changed.utf8))
                #expect(!coordinator.isChecking(for: edited, fingerprint: fingerprint))
            }
            try await fixture.run(coordinator)
            #expect(!coordinator.isChecking(for: request, fingerprint: fingerprint))
        }
    }

    @Test func completedFeedbackVerificationNotifiesTheMRCompletionConsumer() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let monitor = MergeRequestAttentionMonitor(glab: fixture.glab, settings: fixture.settings,
                canAutomate: { _ in true }, verifyReReview: { _, _, _ in
                    .init(notes: [.init(noteID: 10, state: .addressed, reason: "Current code and existing reply verified.")])
                })
            var checked = 0
            monitor.onAuthorFeedbackChecked = { checked += 1 }
            monitor.refresh(host: Fixture.host, username: "me", todos: [])
            let coordinator = try #require(monitor.authorFeedbackCoordinator)
            try await fixture.run(coordinator)
            #expect(checked == 1)
        }
    }

    @Test func passesCurrentMergeRequestDescriptionToSemanticVerification() async throws {
        try await withFixture { fixture in
            let request = Fixture.request.replacingOccurrences(of: "\"title\":\"Example MR\"",
                with: "\"title\":\"Example MR\",\"description\":\"Documented fallback and verification steps\"")
            try fixture.write("request.json", request)
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator, requestJSON: request)
            #expect(fixture.inputs.first?.description == "Documented fallback and verification steps")
            #expect(fixture.inputs.first?.target?.host == Fixture.host)
            #expect(fixture.inputs.first?.target?.projectID == 1)
            #expect(fixture.inputs.first?.target?.iid == 2)
            #expect(fixture.inputs.first?.target?.expectedUsername == "me")
            let snapshot = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(request.utf8))
            #expect(fixture.inputs.first?.target?.url == snapshot.webURL)
            #expect(fixture.inputs.first?.semanticContextFingerprint == snapshot.semanticContextDigest)
        }
    }

    @Test func privateContextSeparatesStoredAssessmentsAndPriorFindingsAtTheSameHead() async throws {
        try await withFixture { fixture in
            let target = MRAutomationScope.Target.mergeRequest(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            let other = MRAutomationScope.Target.mergeRequest(host: Fixture.host, username: "me", projectID: 1, iid: 3)
            try #require(fixture.settings.bindAuthenticatedAccount(.init(host: Fixture.host, username: "me", userID: 3)))
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            let assessments = fixture.directory.appending(path: "assessments")
            let first = fixture.coordinator(assessmentDirectory: assessments)
            defer { first.cancel() }
            try await fixture.run(first)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            let fingerprint = try #require(ReviewVerdict.fingerprint(fixture.discussions()))
            try #require(first.assessment(for: request, fingerprint: fingerprint) != nil)
            try #require(fixture.settings.saveAgentContext("Review a separate change", for: other))
            #expect(first.assessment(for: request, fingerprint: fingerprint) != nil)
            try #require(fixture.settings.saveAgentContext("Migration is tracked in !42", for: target))
            #expect(first.assessment(for: request, fingerprint: fingerprint) == nil)
            #expect(fixture.inputs.count == 1)

            let restarted = fixture.coordinator(assessmentDirectory: assessments)
            defer { restarted.cancel() }
            try await fixture.run(restarted)
            #expect(fixture.inputs.map(\.agentContext) == [nil, "Migration is tracked in !42"])
            #expect(fixture.inputs.last?.priorAssessment == nil)
            #expect(fixture.inputs.last?.semanticContextFingerprint == request.semanticContextDigest)
            try await fixture.run(restarted)
            #expect(fixture.inputs.count == 2)

            try #require(fixture.settings.saveAgentContext("Check backwards compatibility", for: target))
            try await fixture.run(restarted)
            try #require(fixture.settings.saveAgentContext("", for: target))
            try await fixture.run(restarted)
            #expect(fixture.inputs.map(\.agentContext) == [nil, "Migration is tracked in !42", "Check backwards compatibility", nil])
            #expect(fixture.inputs.allSatisfy { $0.priorAssessment == nil })
        }
    }

    @Test(arguments: [false, true])
    func editingContextDuringFeedbackVerificationOnlyRestartsWhenRequested(_ restart: Bool) async throws {
        try await withFixture { fixture in
            let target = MRAutomationScope.Target.mergeRequest(host: Fixture.host, username: "me", projectID: 1, iid: 2)
            try #require(fixture.settings.bindAuthenticatedAccount(.init(host: Fixture.host, username: "me", userID: 3)))
            let monitor = MergeRequestAttentionMonitor(glab: fixture.glab, settings: fixture.settings,
                canAutomate: { _ in true }, verifyAuthorFeedback: { input, _, _ in
                    fixture.inputs.append(input)
                    if fixture.inputs.count == 1 {
                        fixture.gitlab.write("first-verifier")
                        try? await fixture.gitlab.waitFor("release-first")
                        #expect(Task.isCancelled == restart)
                        return .init(notes: [.init(noteID: 10, state: .addressed, reason: "Old pass")])
                    }
                    return .init(notes: [.init(noteID: 10, state: .blocking, reason: "New requirements")])
                })
            let coordinator = try #require(monitor.authorFeedbackCoordinator)
            defer { coordinator.cancel() }
            try fixture.start(coordinator)
            try await fixture.gitlab.waitFor("first-verifier")
            let ids = monitor.agentContextVerificationIDs(for: target)
            try #require(ids.count == 1)
            #expect(monitor.agentContextVerificationIDs(for: .mergeRequest(host: Fixture.host, username: "me",
                projectID: 1, iid: 3)).isEmpty)
            try #require(fixture.settings.saveAgentContext("Check the migration", for: target))
            if restart {
                #expect(await monitor.restartAgentContextVerification(for: target, ids: ids))
            }
            fixture.gitlab.write("release-first")
            let deadline = ContinuousClock.now + .seconds(5)
            while !monitor.agentContextVerificationIDs(for: target).isEmpty
                    || (restart && coordinator.status(projectID: 1, iid: 2)?.phase != .complete) {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(fixture.inputs.map(\.agentContext) == (restart ? [nil, "Check the migration"] : [nil]))
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == (restart ? .complete : nil))
            #expect(fixture.resolutionPosts == 0 && fixture.reactionPosts == 0)
        }
    }

    @Test(arguments: ["title", "description"])
    func sameHeadContextEditInvalidatesCachedSemanticAssessment(_ field: String) async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator)
            #expect(fixture.inputs.count == 1)
            let edited = Fixture.request.replacingOccurrences(of: "\"title\":\"Example MR\"",
                with: field == "title" ? "\"title\":\"Updated requirements\""
                    : "\"title\":\"Example MR\",\"description\":\"Updated requirements\"")
            try fixture.write("request.json", edited)
            try await fixture.run(coordinator, requestJSON: edited)
            #expect(fixture.inputs.count == 2)
        }
    }

    @Test(arguments: ["title", "description"])
    func contextChangedDuringVerificationCannotAuthorizeAcceptedThreadResolution(_ field: String) async throws {
        try await withFixture { fixture in
            let edited = Fixture.request.replacingOccurrences(of: "\"title\":\"Example MR\"",
                with: field == "title" ? "\"title\":\"New acceptance criteria\""
                    : "\"title\":\"Example MR\",\"description\":\"New acceptance criteria\"")
            let coordinator = fixture.coordinator(duringVerification: {
                do { try fixture.write("request.json", edited) } catch { Issue.record(error) }
            })
            try await fixture.run(coordinator)
            #expect(!fixture.resolved)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase != .complete)
        }
    }

    @Test func resolvesOnlyTheVerifiedThreadAfterFreshChecks() async throws {
        try await withFixture { fixture in
            let coordinator = fixture.coordinator()
            var refreshed = false
            coordinator.onRemoteChange = { refreshed = true }
            try await fixture.run(coordinator)
            #expect(fixture.resolved)
            #expect(refreshed)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
            #expect(coordinator.status(projectID: 1, iid: 2)?.findings.isEmpty == true)
            #expect(coordinator.status(projectID: 1, iid: 2)?.acceptedReviewerIDs.contains(7) == true)
        }
    }

    @Test func anotherReviewersApprovalDoesNotCloseTheConcern() async throws {
        try await withFixture { fixture in
            try fixture.write("approvals.json", #"{"approved_by":[{"user":{"id":8}}]}"#)
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator)
            #expect(!fixture.resolved)
            #expect(coordinator.status(projectID: 1, iid: 2)?.findings.first?.state == .waitingAcceptance)
        }
    }

    @Test func disablingAutomaticResolutionStillVerifiesAndPreparesRemainingWork() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .blocking, reason: "Fix A remains necessary")
            ]))
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            try await fixture.run(coordinator)
            #expect(fixture.verified)
            #expect(!fixture.resolved)
            #expect(requested == [10])
            #expect(coordinator.status(projectID: 1, iid: 2)?.needsAttention == true)
        }
    }

    @Test func disablingResolutionDoesNotTurnAcceptedFeedbackIntoHumanAttention() async throws {
        try await withFixture { fixture in
            fixture.settings.automation.autoResolveAcceptedFeedback = false
            fixture.settings.automation.authorFeedback.isEnabled = true
            let coordinator = fixture.coordinator()
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            try await fixture.run(coordinator)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(fixture.verified)
            #expect(!fixture.resolved)
            #expect(requested.isEmpty)
            #expect(!status.needsAttention)
            #expect(!status.findings.contains { [.needsChanges, .needsVerification].contains($0.state) })
        }
    }

    @Test func resolvedThreadDoesNotVerifyOrDispatchWork() async throws {
        try await withFixture { fixture in
            try fixture.write("discussions.json", "[\(Fixture.thread.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))]")
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .blocking, reason: "The concern was closed but fix A is still absent")
            ]))
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            try fixture.start(coordinator)
            #expect(fixture.inputs.isEmpty)
            #expect(requested.isEmpty)
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)
        }
    }

    @Test func generalOnlyInformationalReviewCompletesAssessmentWithoutRequestingChanges() async throws {
        try await withFixture { fixture in
            let summary = #"[{"id":"summary","notes":[{"id":20,"author":{"id":7,"username":"alice"},"system":false,"body":"Review complete; no changes needed.","resolvable":false}]}]"#
            try fixture.write("discussions.json", summary)
            fixture.settings.automation.authorFeedback.isEnabled = true
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 20, state: .informational, reason: "A review summary without a requested change")
            ]))
            var requested: Set<Int> = []
            coordinator.onNeedsWork = { _, notes, _, _ in requested = notes }
            try await fixture.run(coordinator)
            #expect(fixture.verified)
            #expect(requested.isEmpty)
            #expect(fixture.reactionPosts == 0)
            #expect(!fixture.resolved)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
            #expect(coordinator.status(projectID: 1, iid: 2)?.needsAttention == false)
        }
    }

    @Test func advanceApprovalKeepsGeneralConditionsOpenAndRequestsFollowUp() async throws {
        try await withFixture { fixture in
            try fixture.write("discussions.json", "[\(Fixture.thread),\(Fixture.condition)]")
            let assessment = ReReviewAssessment(notes: [
                .init(noteID: 10, state: .addressed, reason: "Original fix verified"),
                .init(noteID: 20, state: .blocking, reason: "The requested rename is still missing")
            ])
            let coordinator = fixture.coordinator(assessment: assessment)
            var requested: Set<Int> = []
            let expectedFingerprint = ReviewVerdict.fingerprint(try fixture.discussions())
            coordinator.onNeedsWork = { _, notes, fingerprint, _ in
                #expect(fingerprint == expectedFingerprint)
                requested = notes
            }
            try await fixture.run(coordinator)
            #expect(fixture.resolved)
            #expect(requested == [20])
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.needsAttention)
            #expect(status.findings.map(\.sourceNoteID) == [20])
            #expect(status.findings.map(\.state) == [.needsChanges])
        }
    }

    @Test func editedConcernInvalidatesEarlierAcceptanceEvenWithTheSameBody() async throws {
        try await withFixture { fixture in
            let acknowledgement = """
                {"id":"accepted","notes":[{"id":30,"author":{"id":7,"username":"alice"},
                 "system":false,"body":"All the requested fixes look correct","resolvable":false,
                 "created_at":"2026-01-01T12:00:00Z"}]}
                """
            let initialJSON = "[\(Fixture.thread),\(acknowledgement)]"
            let initial = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(initialJSON.utf8))
            try fixture.write("discussions.json", initialJSON.replacingOccurrences(
                of: "\"created_at\":\"2026-01-01T10:00:00Z\"",
                with: "\"created_at\":\"2026-01-01T10:00:00Z\",\"updated_at\":\"2026-01-01T13:00:00Z\""))
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            let coordinator = fixture.coordinator(assessment: .init(notes: [
                .init(noteID: 10, state: .addressed, reason: "Fix A verified", acceptanceNoteID: 30),
                .init(noteID: 30, state: .informational, reason: "Reviewer accepts fix A")
            ]))
            try await fixture.run(coordinator, initialDiscussions: initial)
            #expect(!fixture.resolved)
        }
    }

    @Test(arguments: ["head", "comment", "draft", "account", "approval"])
    func changedLiveEvidencePreventsResolution(_ changed: String) async throws {
        try await withFixture { fixture in
            switch changed {
            case "head": try fixture.write("request.json", Fixture.request.replacingOccurrences(of: Fixture.sha, with: String(repeating: "b", count: 40)))
            case "comment": try fixture.write("discussions.json", "[\(Fixture.thread.replacingOccurrences(of: "Fix A", with: "Also fix B"))]")
            case "draft": try fixture.write("drafts.json", #"[{"id":30,"author_id":3,"note":"Unpublished reply"}]"#)
            case "account": try fixture.write("user.json", #"{"id":99,"username":"me"}"#)
            default: try fixture.write("withdraw-approval", "yes")
            }
            let coordinator = fixture.coordinator()
            try await fixture.run(coordinator, initialDiscussions: [try JSONDecoder().decode(GitLabMergeRequestDiscussion.self, from: Data(Fixture.thread.utf8))])
            #expect(!fixture.resolved)
        }
    }

    @Test(arguments: ["setting", "scope", "package", "ignored"])
    func disabledPolicyDuringVerificationPreventsResolution(_ changed: String) async throws {
        try await withFixture { fixture in
            let coordinator = fixture.coordinator(duringVerification: {
                switch changed {
                case "setting": fixture.settings.automation.autoResolveAcceptedFeedback = false
                case "scope": fixture.settings.automation.scope.mode = .selected
                case "package": fixture.settings.automation.packageDecision = .disabled
                default: fixture.settings.ignoredMergeRequests.insert(.init(host: Fixture.host, username: "me", projectID: 1, iid: 2))
                }
            })
            // Disabling policy cancels work without publishing a completed assessment.
            try fixture.start(coordinator)
            try await fixture.waitForVerification()
            try await Task.sleep(for: .milliseconds(100))
            #expect(!fixture.resolved)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase != .complete)
        }
    }

    @Test func settledSnapshotIsNotRecheckedUntilAnInputChanges() async throws {
        try await withFixture { f in
            // No approval means no consent, so passes write nothing to GitLab.
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            var clock = Date(timeIntervalSince1970: 1_000_000)
            let coordinator = f.coordinator(now: { clock })
            defer { coordinator.cancel() }
            try f.start(coordinator, approvalRevision: "0/0:")
            try await f.waitForPass(1)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
            // The first repeat confirms the status; only then is the snapshot settled.
            try f.start(coordinator, approvalRevision: "0/0:")
            try await f.waitForPass(2)
            try f.start(coordinator, approvalRevision: "0/0:")
            try await Task.sleep(for: .milliseconds(200))
            #expect(f.diffReads == 2)
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)

            // A new approval rechecks at once.
            try f.start(coordinator, approvalRevision: "1/0:7")
            try await f.waitForPass(3)
            // Unknown approvals never settle a snapshot.
            try f.start(coordinator)
            try await f.waitForPass(4)
            try f.start(coordinator)
            try await f.waitForPass(5)

            try f.start(coordinator, approvalRevision: "1/0:7")
            try await f.waitForPass(6)
            try f.start(coordinator, approvalRevision: "1/0:7")
            try await Task.sleep(for: .milliseconds(200))
            #expect(f.diffReads == 6)
            clock = clock.addingTimeInterval(AuthorFeedbackCoordinator.unchangedRecheckInterval)
            try f.start(coordinator, approvalRevision: "1/0:7")
            try await f.waitForPass(7)
            #expect(f.inputs.count == 1)
        }
    }

    @Test func closedFeedbackIsSkippedAndBecomesEligibleAgainWhenReopened() async throws {
        try await withFixture { fixture in
            try fixture.write("approvals.json", #"{"approved_by":[]}"#)
            fixture.gitlab.write("resolved")
            let coordinator = fixture.coordinator()
            defer { coordinator.cancel() }

            try fixture.start(coordinator, approvalRevision: "0/0:")
            #expect(fixture.inputs.isEmpty && fixture.diffReads == 0)
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)

            fixture.gitlab.remove("resolved")
            try await fixture.run(coordinator)
            #expect(fixture.inputs.count == 1)
            #expect(coordinator.status(projectID: 1, iid: 2)?.waitingForReviewer == true)

            fixture.gitlab.write("resolved")
            try fixture.start(coordinator, approvalRevision: "0/0:")
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)
            #expect(fixture.inputs.count == 1)
            #expect(fixture.resolutionPosts == 0)
        }
    }

    @Test func laterPassesRaiseNoNewConcernsAboutAlreadyAssessedNotes() async throws {
        try await withFixture { f in
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            var passes = 0
            let coordinator = AuthorFeedbackCoordinator(settings: f.settings, glab: f.glab, canAutomate: { _ in true },
                verify: { input, _, _ in
                    passes += 1
                    f.inputs.append(input)
                    // The verifier keeps suggesting a defect for the already assessed note.
                    var requests: [ReReviewAssessment.CodeReviewRequest] = [.init(sourceNoteID: 10, sourceQuote: "Fix A",
                        kind: .potentialDefect, summary: "Possible gap in A", question: "Is A safe for empty input?")]
                    if passes >= 2 {
                        requests.append(.init(sourceNoteID: 30, sourceQuote: "Check B", kind: .potentialDefect,
                            summary: "Possible gap in B", question: "Is B safe for empty input?"))
                    }
                    return .init(notes: [.init(noteID: 10, state: .addressed, reason: "Current diff fixes A")]
                        + (passes >= 2 ? [.init(noteID: 30, state: .uncertain, reason: "B needs a check")] : []),
                        codeReviewRequests: passes == 1 ? [] : requests)
                }, retryWait: { _ in })
            defer { coordinator.cancel() }
            try await f.run(coordinator)
            #expect(f.inputs.first?.priorAssessment == nil)

            // A new comment starts a pass that sees the earlier verdict but cannot reopen it.
            try f.write("discussions.json", "[\(Fixture.thread),{\"id\":\"thread-b\",\"notes\":[{\"id\":30,\"author\":{\"id\":7,\"username\":\"alice\"},\"system\":false,\"body\":\"Check B\",\"resolvable\":true,\"resolved\":false}]}]")
            try await f.run(coordinator)
            let prior = try #require(f.inputs.last?.priorAssessment)
            #expect(prior.notes.map(\.noteID) == [10] && !prior.codeChangedSincePrior)
            let status = try #require(coordinator.status(projectID: 1, iid: 2))
            #expect(status.phase == .complete)
            #expect(status.codeReviewRequests.map(\.sourceNoteID) == [30])

            // The emergency reset assesses everything from scratch again.
            coordinator.resetAssessment(projectID: 1, iid: 2)
            try await f.run(coordinator)
            #expect(passes == 3 && f.inputs.last?.priorAssessment == nil)
            #expect(Set(coordinator.status(projectID: 1, iid: 2)?.codeReviewRequests.map(\.sourceNoteID) ?? []) == [10, 30])
        }
    }

    @Test func rebaseWithIdenticalChangesReusesTheAssessment() async throws {
        try await withFixture { f in
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            let coordinator = f.coordinator()
            defer { coordinator.cancel() }
            try await f.run(coordinator)
            #expect(f.inputs.count == 1)
            let rebased = Fixture.request.replacingOccurrences(of: Fixture.sha, with: String(repeating: "b", count: 40))
            try f.write("request.json", rebased)
            try await f.run(coordinator, requestJSON: rebased)
            #expect(coordinator.status(projectID: 1, iid: 2)?.head == String(repeating: "b", count: 40))
            #expect(coordinator.status(projectID: 1, iid: 2)?.phase == .complete)
            #expect(f.inputs.count == 1)
        }
    }

    @Test(arguments: [false, true])
    func aNewAcceptanceCriterionInTheAuthorTemplateInvalidatesThePriorPlan(_ restart: Bool) async throws {
        try await withFixture { f in
            // given
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            let directory = f.directory.appending(path: "assessments")
            let coordinator = f.coordinator(assessmentDirectory: directory)
            defer { coordinator.cancel() }
            try await f.run(coordinator)
            try #require(f.inputs.count == 1)
            try #require(!f.resolved)
            // when
            let instruction = "All three channels must send receipts, including the guest kiosk."
            f.settings.automation.authorFeedback.promptTemplate = instruction
            #expect(coordinator.status(projectID: 1, iid: 2) == nil)
            let next = restart ? f.coordinator(assessmentDirectory: directory) : coordinator
            defer { if restart { next.cancel() } }
            try await f.run(next)
            // then
            #expect(f.inputs.count == 2)
            #expect(f.inputs.last?.authorScope?.configuredInstructions == instruction)
            #expect(f.inputs.last?.priorAssessment == nil)
            try await f.run(next)
            #expect(f.inputs.count == 2)
        }
    }

    @Test func persistedAssessmentSurvivesRestartAndUnrelatedSettings() async throws {
        try await withFixture { f in
            try f.write("approvals.json", #"{"approved_by":[]}"#)
            let assessments = f.directory.appending(path: "assessments", directoryHint: .isDirectory)
            let first = f.coordinator(assessmentDirectory: assessments)
            try await f.run(first)
            #expect(first.status(projectID: 1, iid: 2)?.phase == .complete)
            #expect(f.inputs.count == 1)
            first.cancel()

            // A new launch reuses the stored assessment for the same snapshot.
            let second = f.coordinator(assessmentDirectory: assessments)
            defer { second.cancel() }
            try await f.run(second)
            let restored = try #require(second.status(projectID: 1, iid: 2))
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Fixture.request.utf8))
            #expect(restored.phase == .complete && restored.semanticContextFingerprint == request.semanticContextFingerprint)
            #expect(f.inputs.count == 1)

            // Settings that do not shape the verifier keep the assessment.
            f.settings.automation.allowFollowUpPush.toggle()
            f.settings.automation.claudeVerificationModel = .sonnet
            try await f.run(second)
            #expect(second.status(projectID: 1, iid: 2)?.phase == .complete)
            #expect(f.inputs.count == 1)

            // The verifier model is part of the assessment.
            f.settings.automation.codexVerificationModel = .sol
            try await f.run(second)
            #expect(f.inputs.count == 2)

            // An explicit retry discards the stored assessment.
            second.invalidate(projectID: 1, iid: 2)
            try await f.run(second)
            #expect(f.inputs.count == 3)
        }
    }

    private func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        try await body(fixture)
    }

    @MainActor
    private final class Fixture {
        static let host = "gitlab.example.test"
        static let sha = String(repeating: "a", count: 40)
        static let request = """
            {"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},
             "title":"Example MR","web_url":"https://\(host)/group/repo/-/merge_requests/2",
             "state":"opened","draft":false,"sha":"\(sha)","source_branch":"feature",
             "target_branch":"main","labels":[]}
            """
        static let thread = """
            {"id":"thread-a","notes":[
              {"id":10,"author":{"id":7,"username":"alice"},"system":false,"body":"Fix A",
               "resolvable":true,"resolved":false,"created_at":"2026-01-01T10:00:00Z"},
              {"id":11,"author":{"id":3,"username":"me"},"system":false,"body":"Fixed A",
               "resolvable":false,"created_at":"2026-01-01T11:00:00Z"}]}
            """
        static let condition = """
            {"id":"general-condition","notes":[{"id":20,"author":{"id":7,"username":"alice"},
             "system":false,"body":"Approved, but please also rename X","resolvable":false,
             "created_at":"2026-01-01T12:00:00Z"}]}
            """
        let directory: URL
        let defaults: UserDefaults
        let suite = "AuthorFeedbackCoordinatorTests.\(UUID())"
        let settings: SettingsManager
        let glab: GlabService
        let gitlab = InMemoryGitLab()
        var verified = false
        var inputs: [ReReviewVerifier.Input] = []
        var retryDelays: [Duration] = []
        var reactionPosts: Int { count("reaction-posts") }
        var awardReads: Int { count("award-reads") }
        var userReads: Int { count("user-reads") }
        var diffReads: Int { count("diff-reads") }
        var resolutionPosts: Int { count("resolution-posts") }
        private func count(_ name: String) -> Int {
            gitlab.text(name).split(separator: "\n").count
        }
        var resolved: Bool { gitlab.has("resolved") }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defaults = try #require(UserDefaults(suiteName: suite))
            settings = SettingsManager(defaults: defaults)
            settings.automation.selectedAssistant = .codex
            settings.automation.packageDecision = .enabled
            settings.automation.autoResolveAcceptedFeedback = true
            glab = gitlab.service(host: Self.host, username: "me")
            try write("request.json", Self.request)
            try write("user.json", #"{"id":3,"username":"me"}"#)
            try write("approvals.json", #"{"approved_by":[{"user":{"id":7,"username":"alice"}}]}"#)
            try write("discussions.json", "[\(Self.thread)]")
            try write("resolved.json", Self.thread.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true"))
            try write("drafts.json", "[]")
            try write("awards.json", "[]")
            try write("reviewer.json", #"{"id":7,"username":"alice","bot":false}"#)
            gitlab.handler = { [gitlab] request in
                let endpoint = request.endpoint
                #expect(Array(request.arguments.prefix(4)) == ["api", endpoint, "--hostname", Self.host])
                switch endpoint {
                case let path where path.hasPrefix("/merge_requests?scope=created_by_me"):
                    // The completion callback test does not supply a catalog listing.
                    return InMemoryGitLab.output(code: 100)
                case let path where path.hasPrefix("/merge_requests?scope=all"):
                    return InMemoryGitLab.output(code: 100)
                case let path where path.contains("/reviewers?"): return InMemoryGitLab.output(code: 100)
                case "/users/7":
                    if gitlab.has("fail-reviewer") { return InMemoryGitLab.output(error: "503 unavailable", code: 1) }
                    return try gitlab.response("reviewer.json")
                case "/users/8" where gitlab.has("peer.json"): return try gitlab.response("peer.json")
                case let path where path.hasPrefix("/users/"):
                    guard let id = Int(path.dropFirst("/users/".count)), id > 0 else { return try gitlab.unexpected(request) }
                    return InMemoryGitLab.output("{\"id\":\(id),\"username\":\"reviewer\(id)\",\"bot\":false,\"user_type\":\"human\"}")
                case "/user":
                    gitlab.append("user-reads", "user\n")
                    return try gitlab.response("user.json")
                case "/projects/1/merge_requests/2":
                    if gitlab.has("fail-request-once") {
                        gitlab.remove("fail-request-once")
                        return InMemoryGitLab.output(error: "503 temporarily unavailable", code: 1)
                    }
                    return try gitlab.response("request.json")
                case let path where path.contains("/award_emoji"):
                    let noteID = path.components(separatedBy: "/award_emoji")[0].split(separator: "/").last!
                    let name = "awards-\(noteID).json"
                    if request.method == "POST" {
                        gitlab.append("reaction-posts", "post\n")
                        if gitlab.has("fail-award") { return InMemoryGitLab.output(error: "403 Forbidden", code: 1) }
                        gitlab.write(name, #"[{"id":40,"name":"thumbsup","user":{"id":3,"username":"me"}}]"#)
                        if gitlab.has("change-after-award") { try gitlab.copy("changed-discussions.json", "discussions.json") }
                        return InMemoryGitLab.output(#"{"id":40,"name":"thumbsup","user":{"id":3,"username":"me"}}"#)
                    }
                    gitlab.append("award-reads", "get\n")
                    if gitlab.has("fail-award-read") { return InMemoryGitLab.output(error: "403 Forbidden", code: 1) }
                    let result = try gitlab.response(gitlab.has(name) ? name : "awards.json")
                    if gitlab.has("change-after-award-read") { try gitlab.copy("changed-discussions.json", "discussions.json") }
                    return result
                case let path where path.hasSuffix("/raw_diffs"):
                    gitlab.append("diff-reads", "get\n")
                    return InMemoryGitLab.output("diff --git a/A b/A")
                case let path where path.hasSuffix("/approvals"):
                    let withdrawn = gitlab.has("approvals-read") && gitlab.has("withdraw-approval")
                    gitlab.write("approvals-read")
                    return withdrawn ? InMemoryGitLab.output(#"{"approved_by":[]}"#) : try gitlab.response("approvals.json")
                case let path where path.contains("/draft_notes"):
                    return try gitlab.response("drafts.json")
                case let path where path.contains("/discussions?"):
                    if gitlab.has("resolved") && gitlab.has("fail-discussions-after-resolution") {
                        return InMemoryGitLab.output(error: "503 unavailable", code: 1)
                    }
                    let json = gitlab.text("discussions.json")
                    return InMemoryGitLab.output(gitlab.has("resolved") ? json.replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#) : json)
                case let path where path.hasSuffix("/discussions/thread-a"):
                    #expect(request.arguments == ["api", endpoint, "--hostname", Self.host, "--method", "PUT", "--field", "resolved=true"])
                    gitlab.append("resolution-posts", "put\n")
                    if gitlab.has("deny-resolve") { return InMemoryGitLab.output(error: "403 Forbidden", code: 1) }
                    gitlab.write("resolved")
                    if gitlab.has("lose-resolve-response") { return InMemoryGitLab.output(error: "response lost", code: 1) }
                    return try gitlab.response("resolved.json")
                default: return try gitlab.unexpected(request)
                }
            }
        }

        func coordinator(assessment: ReReviewAssessment? = nil, duringVerification: (() -> Void)? = nil,
                         now: @escaping ReadOnlyAssessmentRetry.Clock = { Date() },
                         assessmentDirectory: URL? = nil) -> AuthorFeedbackCoordinator {
            AuthorFeedbackCoordinator(settings: settings, glab: glab, canAutomate: { _ in true }, verify: { [self] input, _, _ in
                inputs.append(input)
                duringVerification?()
                verified = true
                let result = assessment ?? .init(notes: [.init(noteID: 10, state: .addressed, reason: "Current diff fixes A")])
                let closedIDs = Set(try discussions().filter(\.isResolvedForReview).flatMap(\.notes).compactMap(\.id))
                return .init(notes: result.notes.filter { !closedIDs.contains($0.noteID) },
                    completedBlockedRunIDs: result.completedBlockedRunIDs,
                    codeReviewRequests: result.codeReviewRequests?.filter { !closedIDs.contains($0.sourceNoteID) })
            }, retryWait: { [self] in retryDelays.append($0) }, now: now, assessmentDirectory: assessmentDirectory)
        }

        /// Waits for a pass that reads the diff, then for that pass to publish its status.
        func waitForPass(_ reads: Int) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while diffReads < reads, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(diffReads == reads)
            try await Task.sleep(for: .milliseconds(200))
        }

        func start(_ coordinator: AuthorFeedbackCoordinator, initialDiscussions: [GitLabMergeRequestDiscussion]? = nil,
                   requestJSON: String = Fixture.request, drafts: Int = 0, approvalRevision: String? = nil) throws {
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(requestJSON.utf8))
            coordinator.refresh(request: request, discussions: try initialDiscussions ?? discussions(), drafts: drafts,
                                host: Self.host, user: .init(id: 3, username: "me"), approvalRevision: approvalRevision)
        }

        func run(_ coordinator: AuthorFeedbackCoordinator, initialDiscussions: [GitLabMergeRequestDiscussion]? = nil,
                 requestJSON: String = Fixture.request, drafts: Int = 0) async throws {
            try start(coordinator, initialDiscussions: initialDiscussions, requestJSON: requestJSON, drafts: drafts)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(requestJSON.utf8))
            let deadline = ContinuousClock.now + .seconds(15)
            while ContinuousClock.now < deadline {
                if !settings.automation.scope.permits(request, host: Self.host, username: "me") { return }
                if let phase = coordinator.status(projectID: 1, iid: 2)?.phase, phase == .complete || phase == .failed || phase == .waitingPublication { return }
                if verified && coordinator.status(projectID: 1, iid: 2) == nil { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("Author feedback coordinator did not finish")
        }

        func waitForVerification() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !verified, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(verified)
        }

        func discussions() throws -> [GitLabMergeRequestDiscussion] {
            var json = gitlab.text("discussions.json")
            if resolved { json = json.replacingOccurrences(of: "\"resolved\":false", with: "\"resolved\":true") }
            return try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(json.utf8))
        }

        func write(_ name: String, _ content: String) throws { gitlab.write(name, content) }
        func cleanUp() {
            gitlab.close()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
