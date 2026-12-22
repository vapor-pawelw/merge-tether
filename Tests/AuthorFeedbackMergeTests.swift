import Foundation
import Testing
@testable import MergeTether

@MainActor
struct AuthorFeedbackMergeTests {
    @Test func aLateDecisionSupersedesOtherwiseValidMergeEvidence() async throws {
        // given
        var state: SettingsManager?
        try await withFixture(configure: { state = $0 }) { monitor, gitlab, _ in
            let settings = try #require(state)
            let host = "gitlab.example.org"
            try #require(settings.bindAuthenticatedAccount(.init(host: host, username: "me", userID: 3)))
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: "me", projectID: 1, iid: 2)
            monitor.authorFeedbackAllowsMerge = { request, threads, _ in
                gitlab.beforeCommand = { _ in
                    gitlab.beforeCommand = nil
                    _ = try settings.reconcileBusinessDecisions(.init(notes: [try BusinessDecisionFixture.note()]),
                        for: target, request: request, discussions: threads)
                }
                return true
            }
            // when
            try await refresh(monitor)
            // then
            #expect(settings.pendingBusinessNotes(for: target) == [10])
            #expect(!gitlab.has("merged") && !gitlab.has("queued"))
        }
    }

    @Test(arguments: ["covered", "independentRequest", "missingOriginalReply", "legacy"])
    func aCoveredSummaryDoesNotBlockMergeButItsOriginalAndIndependentObligationsStillDo(_ scenario: String) async throws {
        try await withFixture { monitor, gitlab, _ in
            let reply = scenario == "missingOriginalReply" ? "" : #",{"id":11,"author":{"id":3},"system":false,"resolvable":false,"body":"The retry correction is present; the focused regression verifies it."}"#
            let summaryBody = scenario == "independentRequest" ? "The retry finding is fixed. Document rollback before merging."
                : "The earlier review raised the retry finding, which is corrected."
            gitlab.write("discussions.json", #"[{"id":"finding","notes":[{"id":10,"author":{"id":7},"system":false,"resolvable":false,"body":"Correct retry handling."}\#(reply),{"id":12,"author":{"id":7},"system":false,"resolvable":false,"body":"The correction and regression are accepted."}]},{"id":"summary","notes":[{"id":20,"author":{"id":7},"system":false,"resolvable":false,"body":"\#(summaryBody)"}]}]"#)
            let assessment = ReReviewAssessment(notes: [
                .init(noteID: 10, state: .addressed, reason: "The correction is verified against current source.", acceptanceNoteID: 12),
                .init(noteID: 12, state: .informational, reason: "The reviewer explicitly accepts the correction."),
                .init(noteID: 20, state: scenario == "independentRequest" ? .blocking : .addressed,
                    reason: "The summary's independent expectations are checked separately.", informationalPurpose: .reviewSummary,
                    reviewSummaryCoverage: ["legacy", "independentRequest"].contains(scenario) ? nil
                        : .init(referencedNoteIDs: [10], noIndependentExpectation: true))
            ])
            monitor.authorFeedbackAllowsMerge = { _, discussions, authorID in
                assessment.hasNoRemainingAuthorWork(in: discussions, authorID: authorID)
            }
            try await refresh(monitor)
            #expect(!monitor.hasError)
            #expect(gitlab.has("merged") == (scenario == "covered"))
        }
    }

    @Test(arguments: ["missing", "sharedReply", "ownReply"])
    func automaticMergeWaitsForTheReplyInEachActionableGeneralThread(_ scenario: String) async throws {
        try await withFixture { monitor, gitlab, _ in
            let reply = #"{"id":20,"author":{"id":3,"username":"me"},"system":false,"resolvable":false,"body":"Fixed, thanks. See the verified shared correction."}"#
            let ownReply = scenario == "ownReply" ? "," + reply : ""
            let sharedThread = scenario == "sharedReply" ? #",{"id":"other-thread","notes":[\#(reply)]}"# : ""
            gitlab.write("discussions.json", #"[{"id":"general-feedback","notes":[{"id":10,"author":{"id":7,"username":"reviewer"},"system":false,"resolvable":false,"body":"Please cover the fallback."}\#(ownReply)]}\#(sharedThread)]"#)
            let assessment = ReReviewAssessment(notes: [
                .init(noteID: 10, state: .addressed, reason: "The fallback correction is verified.",
                    publishedReplyNoteID: scenario == "sharedReply" ? 20 : nil)
            ])
            let current = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self,
                from: gitlab.data("discussions.json"))
            #expect(assessment.hasNoRemainingAuthorWork(in: current, authorID: 3) == (scenario == "ownReply"))
            var assessed = false
            monitor.authorFeedbackAllowsMerge = { _, discussions, authorID in
                assessed = true
                return assessment.hasNoRemainingAuthorWork(in: discussions, authorID: authorID)
            }

            try await refresh(monitor)

            #expect(!monitor.hasError)
            #expect(assessed)
            #expect(gitlab.has("merged") == (scenario == "ownReply"))
            #expect(assessment.notes.first?.state == .addressed)
        }
    }

    @Test(arguments: ["current", "restored", "wrongDecision", "missingIDs", "remainingInSameNote", "editedSource"])
    func onlyAnActivePreciseDecisionCanSatisfyTheSemanticFeedbackGate(_ scenario: String) throws {
        let target = MRAutomationScope.Target(host: "gitlab.example.test", username: "me", projectID: 1, iid: 2)
        let body = "Please fix the regression and consider an optional later rollout approval."
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(#"[{"id":"thread","notes":[{"id":10,"author":{"id":7,"username":"reviewer"},"system":false,"resolvable":true,"resolved":false,"body":"\#(scenario == "editedSource" ? "An edited requirement" : body)"}]}]"#.utf8))
        let decision = IgnoredFeedbackSuggestion(id: UUID(), target: target, sourceNoteID: 10, sourceAuthorID: 7,
            sourceBody: body, sourceRevision: UserAttentionSnapshot.digest("7\n" + body),
            concernSummary: "Decline only the optional rollout approval.", concernReason: "The verified regression correction remains required.", createdAt: Date())
        let assessment = ReReviewAssessment(notes: [.init(noteID: 10,
            state: scenario == "remainingInSameNote" ? .blocking : .ignoredByUser,
            reason: scenario == "remainingInSameNote" ? "The regression is still unfixed." : "The code correction is verified; only the user-declined assumption remained.",
            ignoredDecisionIDs: scenario == "missingIDs" ? nil : [scenario == "wrongDecision" ? UUID() : decision.id])])

        #expect(assessment.hasNoRemainingAuthorWork(in: discussions, authorID: 3,
            ignoredSuggestions: scenario == "restored" ? [] : [decision]) == (scenario == "current"))
        #expect(AuthorFeedbackPolicy.evaluate(discussions: discussions, assessment: assessment, authorID: 3,
            approvedReviewerIDs: [7], ignoredSuggestions: scenario == "restored" ? [] : [decision]).allSatisfy { !$0.canResolve })
    }

    @Test(arguments: ["missingProof", "eligible", "draft", "approval", "pipeline", "scope", "changedDiscussion"])
    func exactBlockedWorkProofLiftsOnlyItsOwnAutomaticMergeStop(_ gate: String) async throws {
        var settings: SettingsManager?
        try await withFixture(configure: { settings = $0 }) { monitor, gitlab, _ in
            let settings = try #require(settings)
            let file = "request.json"
            if gate == "draft" || gate == "pipeline" {
                let raw = gitlab.text(file)
                try raw.replacingOccurrences(of: gate == "draft" ? #""draft":false"# : #""has_conflicts":false"#,
                    with: gate == "draft" ? #""draft":true"# : #""has_conflicts":false,"head_pipeline":{"id":8,"sha":"0123456789012345678901234567890123456789","status":"failed"}"#)
                    .store(in: gitlab, as: file)
            }
            if gate == "approval" {
                gitlab.write("approval-state.json", #"{"rules":[{"approvals_required":1,"approved":false}]}"#)
            }
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data(file))
            let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self,
                from: gitlab.data("discussions.json"))
            let job = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: "gitlab.example.org", projectID: 1, iid: 2), username: "me", workspace: "", access: .gitLabRead),
                title: "Feedback", prompt: "Complete assigned feedback", createdAt: Date(), allowsPush: false,
                feedbackNoteIDs: [10], execution: .init(state: .blocked, finishedAt: Date(),
                    summary: "The assigned correction is complete.", blocker: "Later release confirmation is absent."),
                workflow: .followUp, expectedHeadSHA: request.sha)
            settings.assistantHandoffs = [job]
            var proof = AuthorFeedbackStatus(head: request.sha!, fingerprint: ReviewVerdict.fingerprint(discussions)!,
                semanticContextFingerprint: request.semanticContextFingerprint, phase: .complete, addressedNoteIDs: [10])
            if gate != "missingProof" {
                proof.reconciledFollowUpJobIDs = [job.id]
                let context = try #require(AuthorFeedbackStatus.blockedContext(for: job))
                proof.reconciledBlockedContexts[job.id] = context
            }
            if gate == "scope" {
                settings.automation.scope.setEnabled(false,
                    for: .init(host: job.key.work.host, username: "me", projectID: 1, iid: 2))
            }
            if gate == "changedDiscussion" {
                let discussionFile = "discussions.json"
                try gitlab.text(discussionFile)
                    .replacingOccurrences(of: "regression test.", with: "regression test and another requirement.")
                    .store(in: gitlab, as: discussionFile)
            }
            monitor.authorFeedbackStatus = { _ in proof }
            monitor.authorFeedbackAllowsMerge = { _, _, _ in true }
            #expect(AssistantJobExecution.hasUnfinishedWork(in: [job], for: job.key.work, username: "me",
                currentRequest: request, feedbackStatus: proof, discussionFingerprint: proof.fingerprint) == (gate == "missingProof"))

            try await refresh(monitor)

            #expect(gitlab.has("merged") == (gate == "eligible"))
            #expect(settings.assistantHandoffs[0].execution?.state == .blocked)
        }
    }

    @Test(arguments: [3, 5])
    func automaticMergeRespectsOnlyTheSignedInReviewersBlocker(_ reviewerID: Int) async throws {
        var state: SettingsManager?
        try await withFixture(configure: { state = $0 }) { monitor, gitlab, _ in
            let settings = try #require(state)
            let target = MRAutomationScope.Target.mergeRequest(host: "gitlab.example.org", username: "me", projectID: 1, iid: 2)
            let user = GitLabAuthenticatedUser(id: reviewerID, username: "me")
            var object = try #require(JSONSerialization.jsonObject(with: gitlab.data("request.json")) as? [String: Any])
            let head = try #require(object["sha"] as? String)
            let before = String(repeating: "a", count: 40)
            let base = String(repeating: "c", count: 40)
            func request(_ revision: String) throws -> GitLabMergeRequest {
                object["sha"] = revision
                object["diff_refs"] = ["head_sha": revision, "start_sha": base, "base_sha": base]
                return try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: object))
            }
            var approval = try #require(ReviewApprovalBaseline(request: request(before), approvedAt: Date()))
            let latest = try request(head)
            approval.postApprovalReview = try #require(PostApprovalReview(request: latest,
                outcome: .blocker(.init(path: "A", introducedChange: "Removed a guard.", impact: "An empty list crashes the app."))))
            #expect(settings.setApprovalBaseline(approval, for: target, user: user))
            try JSONSerialization.data(withJSONObject: object).store(in: gitlab, as: "request.json")
            monitor.authorFeedbackAllowsMerge = { _, _, _ in true }
            try await refresh(monitor)
            #expect(gitlab.has("merged") == (reviewerID != 3))
            #expect(!gitlab.has("queued"))
        }
    }

    @Test func actualAutomaticMergeIsReportedOnlyWhileTheWriteIsInFlight() async throws {
        try await withFixture { monitor, gitlab, _ in
            let request = try JSONDecoder().decode(GitLabMergeRequest.self,
                from: gitlab.data("request.json"))
            try Data("yes".utf8).store(in: gitlab, as: "hold-merge")
            defer { try? Data("yes".utf8).store(in: gitlab, as: "release-merge") }
            monitor.authorFeedbackAllowsMerge = { _, _, _ in true }
            #expect(!monitor.isMerging(request))
            monitor.refreshIfNeeded()
            let deadline = ContinuousClock.now + .seconds(5)
            while !gitlab.has("merge-started"),
                  monitor.isLoading, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            let duringWrite = monitor.isMerging(request)
            try Data("yes".utf8).store(in: gitlab, as: "release-merge")
            while monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            #expect(gitlab.has("merged"))
            #expect(duringWrite && !monitor.isMerging(request))
        }
    }

    @Test func advanceApprovalWithGeneralConditionCannotMergeWithoutSemanticProof() async throws {
        try await withFixture { monitor, gitlab, _ in
            monitor.refreshIfNeeded()
            let deadline = ContinuousClock.now + .seconds(5)
            while monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(!monitor.isLoading)
            #expect(!monitor.hasError)
            #expect(!gitlab.has("merged"))
            #expect(monitor.requests.count == 1)
        }
    }

    @Test func semanticProofCanAuthorizeMergeOfTheVerifiedConversation() async throws {
        try await withFixture { monitor, gitlab, _ in
            var verified = false
            monitor.authorFeedbackAllowsMerge = { request, discussions, author in
                verified = request.iid == 2 && author == 3 && discussions.flatMap(\.notes).map(\.id) == [10]
                return verified
            }
            try await refresh(monitor)
            #expect(verified)
            #expect(!monitor.hasError)
            #expect(gitlab.has("merged"))
        }
    }

    @Test func rejectedSemanticProofKeepsTheMRPending() async throws {
        try await withFixture { monitor, gitlab, _ in
            monitor.authorFeedbackAllowsMerge = { _, _, _ in false }
            try await refresh(monitor)
            #expect(!monitor.hasError)
            #expect(!gitlab.has("merged"))
            #expect(monitor.requests.count == 1)
        }
    }

    enum Drift: String, CaseIterable, Sendable { case newComment, editedComment, unpublishedReply, changedHead, changedTitle, changedDescription }

    @Test(arguments: Drift.allCases)
    func finalMergeRecheckRejectsChangesAfterTheSemanticVerdict(_ drift: Drift) async throws {
        try await withFixture { monitor, gitlab, _ in
            var changed = false
            monitor.authorFeedbackAllowsMerge = { _, _, _ in
                do {
                    switch drift {
                    case .newComment:
                        let file = "discussions.json"
                        let body = gitlab.text(file)
                        let extra = #",{"id":"new-condition","notes":[{"id":11,"author":{"id":7,"username":"reviewer"},"body":"Please also document the fallback.","system":false,"resolvable":false}]}]"#
                        try (String(body.dropLast()) + extra).store(in: gitlab, as: file)
                    case .editedComment:
                        let file = "discussions.json"
                        let body = gitlab.text(file)
                        try body.replacingOccurrences(of: "regression test.", with: "regression test and documentation.")
                            .store(in: gitlab, as: file)
                    case .unpublishedReply:
                        try #"[{"id":20,"author_id":3,"note":"Pending response"}]"#
                            .store(in: gitlab, as: "drafts.json")
                    case .changedHead:
                        let file = "request.json"
                        let body = gitlab.text(file)
                        try body.replacingOccurrences(of: "0123456789012345678901234567890123456789",
                                                     with: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
                            .store(in: gitlab, as: file)
                    case .changedTitle, .changedDescription:
                        let file = "request.json"
                        let body = gitlab.text(file)
                        try body.replacingOccurrences(of: "\"title\":\"Feature\"",
                            with: drift == .changedTitle ? "\"title\":\"Changed acceptance criteria\""
                                : "\"title\":\"Feature\",\"description\":\"Changed acceptance criteria\"")
                            .store(in: gitlab, as: file)
                    }
                    changed = true
                } catch { Issue.record(error) }
                return true
            }
            try await refresh(monitor)
            #expect(changed)
            #expect(!monitor.hasError)
            #expect(!gitlab.has("merged"))
            #expect(monitor.requests.count == 1)
        }
    }

    @Test func finalMergeRejectsDescriptionEditedDuringFinalAuthentication() async throws {
        try await withFixture { monitor, gitlab, _ in
            monitor.authorFeedbackAllowsMerge = { _, _, _ in
                do { try Data("yes".utf8).store(in: gitlab, as: "edit-description-during-auth") }
                catch { Issue.record(error) }
                return true
            }

            try await refresh(monitor)

            #expect(gitlab.has("description-edited-during-auth"))
            #expect(!gitlab.has("merged"))
            #expect(monitor.requests.count == 1)
        }
    }

    @Test(arguments: ["none", "optional", "unsatisfied"])
    func automaticMergeUsesTheCurrentApprovalRulesAtSubmission(_ rules: String) async throws {
        try await withFixture { monitor, gitlab, _ in
            monitor.authorFeedbackAllowsMerge = { _, _, _ in
                let current = switch rules {
                case "none": #"{"rules":[]}"#
                case "optional": #"{"rules":[{"approvals_required":0,"approved":false}]}"#
                default: #"{"rules":[{"approvals_required":1,"approved":false}]}"#
                }
                gitlab.write("approval-state.json", current)
                return true
            }

            try await refresh(monitor)

            #expect(gitlab.requests.filter { $0.endpoint.hasSuffix("/approval_state") }.count == 2)
            #expect(gitlab.has("merged") == (rules != "unsatisfied"))
        }
    }

    @Test(arguments: ["ready", "pipeline", "global", "scope", "discussion"])
    func restoringMergeAutoUsesFreshAutomaticGatesWithoutAnotherRefresh(_ gate: String) async throws {
        var state: SettingsManager?
        let target = MRAutomationScope.Target(host: "gitlab.example.org", username: "me", projectID: 1, iid: 2)
        try await withFixture(configure: { settings in
            state = settings
            settings.autoMergeOptOuts.insert(target)
        }) { monitor, gitlab, _ in
            let settings = try #require(state)
            monitor.authorFeedbackAllowsMerge = { _, _, _ in true }
            try await refresh(monitor)
            #expect(!gitlab.has("merged"))
            #expect(monitor.requests.first?.mayAutoMerge == true)
            settings.autoMergeOptOuts.remove(target)
            if gate == "global" { settings.automation.autoMergeEnabled = false }
            if gate == "scope" { settings.automation.scope.setManualChoice(.paused, for: target) }
            if gate == "discussion" { monitor.authorFeedbackAllowsMerge = { _, _, _ in false } }
            if gate == "pipeline" {
                let file = "request.json"
                try gitlab.text(file)
                    .replacingOccurrences(of: #""has_conflicts":false"#,
                        with: #""has_conflicts":false,"head_pipeline":{"id":8,"status":"running"}"#)
                    .store(in: gitlab, as: file)
            }
            settings.save()
            await monitor.resumeAutomaticMerge(for: target)
            #expect(gitlab.has("merged") == (gate == "ready"))
            #expect(!gitlab.has("queued"))
        }
    }

    @Test(arguments: ["poll", "resume", "discussion", "paused"])
    func savedMergeOptInRunsWithGlobalMergeDisabled(_ path: String) async throws {
        let target = MRAutomationScope.Target(host: "gitlab.example.org", username: "me", projectID: 1, iid: 2)
        try await withFixture(configure: {
            $0.automation.autoMergeEnabled = false
            $0.automation.autoMergeProjects = "another/project"
            if path == "paused" { $0.automation.scope.setManualChoice(.paused, for: target) }
        }, seedDefaults: {
            $0.set(try JSONEncoder().encode(Set([target])), forKey: "autoMergeOptIns")
        }) { monitor, gitlab, _ in
            monitor.authorFeedbackAllowsMerge = { _, _, _ in path != "discussion" }

            if path == "poll" { try await refresh(monitor) }
            else { await monitor.resumeAutomaticMerge(for: target) }

            #expect(gitlab.has("merged") == (path == "poll" || path == "resume"))
        }
    }

    @Test func mergeOptOutDuringFinalSemanticReadPreventsTheAutomaticWrite() async throws {
        var state: SettingsManager?
        try await withFixture(configure: { state = $0 }) { monitor, gitlab, _ in
            monitor.authorFeedbackAllowsMerge = { _, _, _ in
                state?.autoMergeOptOuts.insert(.init(host: "gitlab.example.org", username: "me", projectID: 1, iid: 2))
                return true
            }
            try await refresh(monitor)
            #expect(!gitlab.has("merged"))
        }
    }

    @Test(arguments: [2, 3])
    func mergeRechecksTheAgentContextOfOnlyTheAssessedRequest(_ editedIID: Int) async throws {
        var state: SettingsManager?
        try await withFixture(configure: { state = $0 }) { monitor, gitlab, _ in
            let settings = try #require(state)
            let host = "gitlab.example.org"
            try #require(settings.bindAuthenticatedAccount(.init(host: host, username: "me", userID: 3)))
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: "me", projectID: 1, iid: editedIID)
            monitor.authorFeedbackAllowsMerge = { _, _, _ in
                gitlab.beforeCommand = { _ in
                    gitlab.beforeCommand = nil
                    try #require(settings.saveAgentContext("An important test is still needed", for: target))
                }
                return true
            }
            try await refresh(monitor)
            #expect(settings.agentContextRevision(for: target) != nil)
            #expect(gitlab.has("merged") == (editedIID != 2))
        }
    }

    @Test(arguments: [false, true], [false, true])
    func explicitManualMergeWorksWithAutomaticMergeOffOrPaused(_ globallyEnabled: Bool, _ hasRequiredRules: Bool) async throws {
        try await withFixture(configure: { settings in
            settings.automation.autoMergeEnabled = globallyEnabled
            settings.autoMergeOptOuts.insert(.init(host: "gitlab.example.org", username: "me", projectID: 1, iid: 2))
        }) { monitor, gitlab, _ in
            if !hasRequiredRules { gitlab.write("approval-state.json", #"{"rules":[]}"#) }
            monitor.authorFeedbackAllowsMerge = { _, _, _ in true }
            monitor.setVisible(true)
            try await refresh(monitor)
            let request = try #require(monitor.requests.first?.request)
            #expect(!gitlab.has("merged"))
            #expect(monitor.requests.first?.mayMergeManually == true)
            let result = await monitor.mergeManually(request, action: .mergeNow)
            #expect(result == .merged)
            #expect(gitlab.has("merged"))
        }
    }

    @Test func manualMergeDoesNotPrepareAnAssistantCheckWithoutProviderConsent() async throws {
        try await withFixture(configure: { $0.automation.autoMergeEnabled = false }) { monitor, gitlab, _ in
            monitor.setVisible(true)
            try await refresh(monitor)
            let status = try #require(monitor.requests.first)
            #expect(status.mayMergeManually)
            #expect(await monitor.mergeManually(status.request, action: .mergeNow) == .changed)
            #expect(!gitlab.requests.contains { $0.endpoint.hasSuffix("/raw_diffs") })
            #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
        }
    }

    @Test(arguments: ["restart", "saveOnly", "cancel", "differentRequest", "changedDiscussion", "newBlocker"])
    func manualMergeRestartsOnlyItsVerificationAndRechecksLiveEvidence(_ action: String) async throws {
        var state: SettingsManager?
        try await withFixture(configure: { state = $0; $0.automation.autoMergeEnabled = false }) { _, gitlab, glab in
            let settings = try #require(state)
            let host = "gitlab.example.org"
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: "me", projectID: 1, iid: 2)
            let other = MRAutomationScope.Target.mergeRequest(host: host, username: "me", projectID: 1, iid: 3)
            try #require(settings.bindAuthenticatedAccount(.init(host: host, username: "me", userID: 3)))
            try #require(settings.saveAgentContext("Original focus", for: target))
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("request.json"))
            let attention = MergeRequestAttentionMonitor(glab: glab, settings: settings)
            let discussion = #"[{"id":"general","notes":[{"id":10,"author":{"id":7},"body":"Thank you for the tests","system":false,"resolvable":false}]}]"#
            gitlab.write("discussions.json", discussion)
            var inputs: [ReReviewVerifier.Input] = []
            let monitor = AuthoredMergeRequestMonitor(settings: settings, glab: glab, canAutomate: { _ in true },
                verifyManualFeedback: { input, _, _ in
                    inputs.append(input)
                    if inputs.count == 1 { try? await gitlab.waitFor("release-manual") }
                    let blocked = action == "newBlocker" && input.agentContext == "Updated focus"
                    return .init(notes: [.init(noteID: 10, state: blocked ? .blocking : .informational,
                        reason: blocked ? "Follow-up required" : "No action needed")])
                })
            let task = Task { await monitor.mergeManually(request, action: .mergeNow, verificationAssistant: .codex) }
            defer { task.cancel() }
            let deadline = ContinuousClock.now + .seconds(5)
            while inputs.isEmpty {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(5))
            }
            let ids = attention.agentContextVerificationIDs(for: target)
            try #require(ids == inputs.compactMap(\.usageCorrelationID) && ids.count == 1)
            let edited = action == "differentRequest" ? other : target
            try #require(settings.saveAgentContext("Updated focus", for: edited))
            if action != "saveOnly" {
                #expect(await attention.restartAgentContextVerification(for: edited, ids: ids))
            }
            if action == "cancel" { task.cancel() }
            if action == "changedDiscussion" {
                gitlab.write("discussions.json", discussion.replacingOccurrences(of: "Thank you for the tests", with: "Please add one more test"))
            }
            gitlab.write("release-manual")
            let result = await task.value
            let shouldMerge = action == "restart" || action == "differentRequest"
            let restarted = ["restart", "changedDiscussion", "newBlocker"].contains(action)
            #expect(result == (shouldMerge ? .merged : .changed))
            #expect(inputs.map(\.agentContext) == (restarted ? ["Original focus", "Updated focus"] : ["Original focus"]))
            #expect(Set(inputs.compactMap(\.usageCorrelationID)).count == inputs.count)
            #expect(attention.agentContextVerificationIDs(for: target).isEmpty)
            #expect(gitlab.requests.filter { $0.method == "PUT" && $0.endpoint.hasSuffix("/merge") }.count == (shouldMerge ? 1 : 0))
        }
    }

    @Test func ambiguousManualMergeSurvivesRestartWithoutAutomaticReplay() async throws {
        var settings: SettingsManager?
        try await withFixture(configure: { settings = $0; $0.automation.autoMergeEnabled = false }) { monitor, gitlab, glab in
            gitlab.write("uncertain-merge")
            monitor.authorFeedbackAllowsMerge = { _, _, _ in true }
            monitor.setVisible(true)
            try await refresh(monitor)
            let request = try #require(monitor.requests.first?.request)
            #expect(await monitor.mergeManually(request, action: .mergeNow) == .uncertain)
            #expect(await monitor.mergeManually(request, action: .mergeNow) == .uncertain)
            let saved = try #require(settings)
            saved.automation.autoMergeEnabled = true
            let restarted = AuthoredMergeRequestMonitor(settings: saved, glab: glab, canAutomate: { _ in true })
            restarted.authorFeedbackAllowsMerge = { _, _, _ in true }
            try await refresh(restarted)
            #expect(gitlab.requests.filter { $0.method == "PUT" && $0.endpoint.hasSuffix("/merge") }.count == 1)
        }
    }

    private func refresh(_ monitor: AuthoredMergeRequestMonitor) async throws {
        monitor.refreshIfNeeded()
        let deadline = ContinuousClock.now + .seconds(5)
        while monitor.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!monitor.isLoading)
    }

    private func withFixture(configure: (SettingsManager) -> Void = { _ in },
                             seedDefaults: (UserDefaults) throws -> Void = { _ in },
                             _ body: (AuthoredMergeRequestMonitor, InMemoryGitLab, GlabService) async throws -> Void) async throws {
        let gitlab = InMemoryGitLab()
        let suite = "AuthorFeedbackMergeTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { gitlab.close(); defaults.removePersistentDomain(forName: suite) }
        let request = #"{"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},"labels":[],"title":"Feature","web_url":"https://gitlab.example.org/g/p/-/merge_requests/2","state":"opened","draft":false,"sha":"0123456789012345678901234567890123456789","source_project_id":1,"target_project_id":1,"source_branch":"feature","target_branch":"main","detailed_merge_status":"mergeable","has_conflicts":false,"blocking_discussions_resolved":true,"user":{"can_merge":true}}"#
        gitlab.write("request.json", request)
        gitlab.write("discussions.json", #"[{"id":"general","notes":[{"id":10,"author":{"id":7,"username":"reviewer"},"body":"Approved in advance, but please add the missing regression test.","system":false,"resolvable":false}]}]"#)
        gitlab.write("drafts.json", "[]")
        gitlab.write("approval-state.json", #"{"rules":[{"approvals_required":1,"approved":true}]}"#)
        gitlab.handler = { call in
            switch call.endpoint {
            case "/version": return InMemoryGitLab.output(#"{"version":"19.5.3-ee"}"#)
            case "/user":
                if gitlab.has("edit-description-during-auth") {
                    gitlab.remove("edit-description-during-auth")
                    var object = try #require(JSONSerialization.jsonObject(with: gitlab.data("request.json")) as? [String: Any])
                    object["description"] = "Changed acceptance criteria during authentication"
                    try JSONSerialization.data(withJSONObject: object).store(in: gitlab, as: "request.json")
                    gitlab.write("description-edited-during-auth")
                }
                return InMemoryGitLab.output(#"{"id":3,"username":"me"}"#)
            case let path where path.hasPrefix("/merge_requests?"):
                return InMemoryGitLab.output("[" + gitlab.text("request.json") + "]")
            case "/projects/1/merge_requests/2": return try gitlab.response("request.json")
            case let path where path.hasSuffix("/raw_diffs"): return InMemoryGitLab.output("diff --git a/A b/A")
            case let path where path.hasSuffix("/approval_state"): return try gitlab.response("approval-state.json")
            case let path where path.contains("/reviewers?"): return InMemoryGitLab.output(code: 100)
            case let path where path.contains("/discussions?"): return try gitlab.response("discussions.json")
            case let path where path.contains("/draft_notes?"): return try gitlab.response("drafts.json")
            case let path where path.hasPrefix("/projects/1/merge_requests?state=opened"):
                return InMemoryGitLab.output("[" + gitlab.text("request.json") + "]")
            case let path where path.contains("/blocks?"): return InMemoryGitLab.output("[]")
            case "/projects/1": return InMemoryGitLab.output(#"{"default_branch":"main","merge_trains_enabled":false,"only_allow_merge_if_all_discussions_are_resolved":true}"#)
            case let path where path.hasSuffix("/merge"):
                if call.command.contains("auto_merge=true") {
                    gitlab.write("queued")
                    var object = try #require(JSONSerialization.jsonObject(with: gitlab.data("request.json")) as? [String: Any])
                    object["merge_when_pipeline_succeeds"] = true
                    try JSONSerialization.data(withJSONObject: object).store(in: gitlab, as: "request.json")
                    return InMemoryGitLab.output("{}")
                }
                if gitlab.has("uncertain-merge") { throw GlabError.timedOut }
                gitlab.write("merge-started")
                try await gitlab.pause(ifPresent: "hold-merge", entered: "merge-started", until: "release-merge")
                gitlab.write("merged")
                return InMemoryGitLab.output(#"{"project_id":1,"iid":2,"state":"merged"}"#)
            default: return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: "gitlab.example.org", username: "me")
        try seedDefaults(defaults)
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        settings.onboardingCompleted = true; settings.notificationsEnabled = false
        settings.automation.autoMergeEnabled = true; settings.automation.autoMergeProjects = "g/p"
        configure(settings)
        let monitor = AuthoredMergeRequestMonitor(settings: settings, glab: glab, canAutomate: { _ in true })
        let listed = try await glab.fetchAuthoredMergeRequests(host: "gitlab.example.org")
        try #require(listed.count == 1)
        _ = try await glab.fetchMergeRequest(projectID: 1, iid: 2, host: "gitlab.example.org")
        try await body(monitor, gitlab, glab)
    }
}
