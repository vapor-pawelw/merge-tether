import Foundation
import Testing
@testable import MergeTether

@MainActor
struct MRFeedbackLaunchCoordinatorTests {
    @Test(arguments: ["delete", "edit"])
    func changingAQueuedDecisionReleasesOnlyItsReservation(_ action: String) async throws {
        let f = try Fixture(automationEnabled: false, capacity: 1); defer { f.cleanup() }
        let question = try f.productQuestion()
        f.gitlab.write("monitor-resume")
        let other = AssistantAutomationRunner.MergeRequestWork(host: Fixture.host, projectID: 1, iid: 42)
        let occupied = Task {
            try await f.coordinator.withVerificationSlot(on: other, settings: f.settings) {
                f.gitlab.write("occupied")
                try await f.gitlab.waitFor("free")
            }
        }
        defer { f.gitlab.write("free") }
        try await f.waitFor("occupied")
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        try f.monitor.submitBusinessDecision(question, selection: choice)
        let saved = try #require(f.settings.businessDecisions(for: Fixture.target).first)
        let deadline = ContinuousClock.now + .seconds(5)
        while !f.settings.hasDecisionCheck(for: Fixture.target), ContinuousClock.now < deadline { await Task.yield() }
        try #require(f.settings.hasDecisionCheck(for: Fixture.target))
        #expect(!f.monitor.isCheckingDecision(saved))
        let own = AssistantAutomationRunner.MergeRequestWork(host: Fixture.host, projectID: 1, iid: 2)
        #expect(f.coordinator.isWorking(on: own))
        if action == "delete" {
            try f.monitor.removeBusinessDecision(saved)
        } else {
            choice.choice = .custom
            choice.text = "Print receipts for guests."
            try f.monitor.submitBusinessDecision(saved, selection: choice)
        }
        while f.settings.agentContextVerifications.decisions[question.key] == saved.id,
              ContinuousClock.now < deadline { await Task.yield() }
        #expect(f.settings.agentContextVerifications.decisions[question.key] != saved.id)
        #expect(f.coordinator.isWorking(on: other))
        #expect(f.mrReads == 0)
        if action == "delete" { #expect(!f.coordinator.isWorking(on: own)) }
        f.gitlab.write("free")
        try await occupied.value
        if action == "edit" { try await f.waitFor("receipt-running") }
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.count == (action == "delete" ? 0 : 1))
        #expect(f.gitlab.has("rule-checked") == (action == "edit"))
    }

    @Test func aRefreshDoesNotStartAnotherAssessmentDuringDecisionVerification() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let question = try f.productQuestion()
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        let automatic = AuthorFeedbackCoordinator(settings: f.settings, glab: f.glab,
            canAutomate: { _ in true }, verify: rejectUnexpectedCheck)
        defer { automatic.cancel() }
        func refresh() {
            automatic.refresh(request: request, discussions: discussions, drafts: 0,
                host: Fixture.host, user: .init(id: 3, username: "me"))
        }
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        try f.owner.saveDecision(question, selection: choice)
        f.gitlab.write("hold-read")
        defer { f.gitlab.write("release-read") }
        let validation = Task {
            await f.owner.resumeDeferredDecisions { input, _, _ in
                .init(notes: [.init(noteID: 20, state: .informational, reason: "Already supported.",
                                    appliedBusinessDecisionID: input.businessDecisions.first?.id)])
            }
        }
        try await f.waitFor("read-entered")
        refresh()
        #expect(automatic.status(projectID: 1, iid: 2) == nil)
        automatic.cancel()
        f.gitlab.write("release-read")
        await validation.value
        #expect(f.settings.pendingBusinessNotes(for: Fixture.target).isEmpty)
        refresh()
        #expect(automatic.status(projectID: 1, iid: 2)?.phase == .checking)
    }

    @Test func savingAnIdleDecisionReturnsBeforeTheFirstRemoteReadAndUsesTheMRQueue() async throws {
        let f = try Fixture(automationEnabled: false); defer { f.cleanup() }
        let question = try f.productQuestion()
        f.gitlab.write("monitor-resume")
        f.gitlab.write("hold-read")
        defer { f.gitlab.write("release-read") }
        var choice = BusinessDecision.Selection()
        choice.choice = .custom
        choice.text = "Print receipts for guests."
        let save = Task {
            try f.monitor.submitBusinessDecision(question, selection: choice)
            f.gitlab.write("save-returned")
        }
        try await f.waitFor("read-entered")
        #expect(f.gitlab.has("save-returned"))
        let reader = MRAgentContextStore(persistence: .init(defaults: f.defaults))
        let saved = try #require(reader.decisions(for: question.key).first)
        #expect(saved.answer?.detail == choice.text)
        #expect(saved.deferredCheck?.requiresRetry == false)
        #expect(f.monitor.isCheckingDecision(saved))
        #expect(f.coordinator.isWorking(on: .init(host: Fixture.host, projectID: 1, iid: 2)))
        #expect(f.settings.assistantHandoffs.isEmpty)
        f.gitlab.write("release-read")
        try await save.value
        try await f.waitFor("receipt-running")
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.map(\.feedbackNoteIDs) == [[20]])
        #expect(f.settings.pendingBusinessNotes(for: Fixture.target).isEmpty)
    }

    @Test func aDecisionIsSavedWhileAnIndependentFixStillOwnsTheMR() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let question = try f.productQuestion()
        let active = try await f.startIndependentFix()
        defer { f.gitlab.write("finish-label") }
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        let reads = f.mrReads

        try f.owner.saveDecision(question, selection: choice)
        await f.owner.resumeDeferredDecisions(verify: rejectUnexpectedCheck)

        // Inspect the persisted bytes while the real owner is still writing its job history.
        let reader = MRAgentContextStore(persistence: .init(defaults: f.defaults))
        let saved = try #require(reader.decisions(for: question.key).first)
        #expect(saved.savedSelection == choice)
        #expect(f.settings.pendingBusinessNotes(for: Fixture.target) == [20])
        #expect(f.settings.businessReplyRevision(for: Fixture.target, discussionID: "receipt") == nil)
        #expect(f.settings.businessDecisionIDs(for: Fixture.target, noteIDs: [20]).isEmpty)
        #expect(f.mrReads == reads)
        #expect(f.settings.assistantHandoffs.map(\.id) == [active.id])
        #expect(f.coordinator.isRunning(active.id))
        #expect(f.settings.assistantHandoffs.first?.execution?.cancellationOrigin == nil)
        f.gitlab.write("finish-label")
        await f.coordinator.waitForTermination()

        let restarted = SettingsManager(defaults: f.defaults)
        try #require(restarted.bindAuthenticatedAccount(Fixture.account))
        let persisted = try #require(restarted.storedBusinessDecisions(for: Fixture.target).first)
        #expect(persisted == saved)
        try #require(restarted.automaticActionsAllowed)
        #expect(restarted.assistantHandoffs.first?.execution?.state == .succeeded)
        let launches = MRFeedbackLaunchCoordinator(settings: restarted, glab: f.glab, automation: f.service,
            inbox: f.inbox, providers: f.providers, health: AssistantCLIHealthStore(defaults: f.defaults, persists: false))
        var verified = false
        await launches.resumeDeferredDecisions { input, _, _ in
            verified = true
            let rule = try #require(input.businessDecisions.first)
            #expect(rule.id == saved.id)
            return .init(notes: [.init(noteID: 20, state: .blocking, reason: "Apply", appliedBusinessDecisionID: rule.id)])
        }
        await f.coordinator.waitForTermination()
        #expect(verified)
        #expect(restarted.assistantHandoffs.filter { $0.businessDecisionIDs == [20: saved.id] }.count == 1)
        #expect(restarted.pendingBusinessNotes(for: Fixture.target).isEmpty)
    }

    @Test(arguments: [false, true], [ReReviewAssessment.Note.State.addressed, .blocking])
    func aSavedDecisionOnlyQueuesReplyWorkWhenAgentCommentsAreEnabled(_ commentsEnabled: Bool,
                                                                      _ state: ReReviewAssessment.Note.State) async throws {
        let f = try Fixture(automationEnabled: false); defer { f.cleanup() }
        f.settings.onAutomationChanged = nil
        f.settings.automation.publicationMode = commentsEnabled ? .manual : .disabled
        let question = try f.productQuestion()
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        try f.owner.saveDecision(question, selection: choice)
        let saved = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        let submission = try BusinessDecisionSubmission(saved, settings: f.settings, glab: f.glab)

        let verified = try await submission.check { input, _, _ in
            let decision = try #require(input.businessDecisions.first)
            return .init(notes: [.init(noteID: 20, state: state, reason: "Guest renewal.",
                                       appliedBusinessDecisionID: decision.id)])
        }

        #expect(verified.needsWork == (commentsEnabled || state == .blocking))
    }

    @Test(arguments: ["current", "newHead", "done", "closed", "changedNote", "failure", "inconclusive", "conflict", "permissions", "otherAccount"])
    func aDeferredAnswerOnlyResumesItsOwnOutstandingWork(_ scenario: String) async throws {
        let f = try Fixture(automationEnabled: false); defer { f.cleanup() }
        let question = try f.productQuestion()
        _ = try await f.startIndependentFix()
        defer { f.gitlab.write("finish-label") }
        // Change just the queue's inputs without starting an unrelated board reload.
        f.settings.onAutomationChanged = nil
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        try f.owner.saveDecision(question, selection: choice)
        let saved = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        let changedHead = String(repeating: "d", count: 40)
        switch scenario {
        case "newHead":
            f.gitlab.write("request", f.gitlab.text("request").replacingOccurrences(of: Fixture.head, with: changedHead))
        case "closed":
            f.gitlab.write("discussions", f.gitlab.text("discussions").replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#))
        case "changedNote":
            f.gitlab.write("discussions", f.gitlab.text("discussions").replacingOccurrences(of: "receipts", with: "shipping"))
        case "permissions":
            f.settings.automation.allowFollowUpPush.toggle()
        case "otherAccount":
            f.gitlab.write("other-account")
            try #require(f.settings.bindAuthenticatedAccount(.init(host: Fixture.host, username: "me", userID: 76)))
        default: break
        }
        await f.owner.resumeDeferredDecisions(verify: rejectUnexpectedCheck)
        f.gitlab.write("finish-label")
        await f.coordinator.waitForTermination()
        var checks = 0

        await f.owner.resumeDeferredDecisions { input, _, _ in
            checks += 1
            let candidate = try #require(input.businessDecisions.first)
            #expect(candidate.id == saved.id)
            #expect(candidate.originalHead == Fixture.head)
            #expect(candidate.rechecking == (scenario == "newHead"))
            #expect(input.userBusinessDecisions.isEmpty)
            if scenario == "failure" { throw GlabError.unknown("No connection") }
            if scenario == "conflict" {
                return .init(notes: [try BusinessDecisionFixture.note(20), .init(noteID: 21, state: .blocking, reason: "Label")])
            }
            return .init(notes: [
                .init(noteID: 20, state: scenario == "done" ? .informational : .blocking, reason: "Guest renewal.",
                      appliedBusinessDecisionID: scenario == "inconclusive" ? nil : candidate.id),
                .init(noteID: 21, state: .blocking, reason: "Label")
            ])
        }
        await f.coordinator.waitForTermination()
        await f.owner.resumeDeferredDecisions(verify: rejectUnexpectedCheck)
        let resume = scenario == "current" || scenario == "newHead"
        #expect(checks == (["closed", "changedNote", "permissions", "otherAccount"].contains(scenario) ? 0 : 1))
        #expect(f.settings.assistantHandoffs.count == (resume ? 2 : 1))
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
        if scenario == "otherAccount" {
            #expect(f.settings.storedBusinessDecisions(for: Fixture.target).isEmpty)
            return
        }
        let latest = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        if resume {
            let job = try #require(f.settings.assistantHandoffs.first { $0.feedbackNoteIDs == [20] })
            #expect(job.businessDecisionIDs == [20: saved.id])
            #expect(job.manual == true)
            #expect(job.expectedHeadSHA == (scenario == "newHead" ? changedHead : Fixture.head))
            #expect(!job.prompt.contains("Keep guest renewals"))
            #expect(latest.evidence.request.head == job.expectedHeadSHA)
        }
        if scenario == "changedNote" || scenario == "conflict" {
            #expect(latest.isPending && latest.change?.previousChoice == "Keep guest renewals")
        } else {
            #expect(latest.savedSelection == choice)
        }
        #expect(latest.isContextOnly == (scenario == "closed"))
        let stillHeld = !resume && scenario != "done" && scenario != "closed"
        #expect(f.settings.pendingBusinessNotes(for: Fixture.target).contains(20) == stillHeld)
        if ["failure", "inconclusive", "permissions"].contains(scenario) {
            #expect(latest.deferredCheck?.requiresRetry == true)
            try f.owner.retryDeferredDecision(latest)
            #expect(throws: BusinessDecisionSubmission.Error.stale) { try f.owner.retryDeferredDecision(latest) }
            await f.owner.resumeDeferredDecisions { input, _, _ in
                let retry = try #require(input.businessDecisions.first)
                #expect(retry.id == saved.id)
                return .init(notes: [.init(noteID: 20, state: .informational, reason: "Done", appliedBusinessDecisionID: retry.id)])
            }
            #expect(f.settings.pendingBusinessNotes(for: Fixture.target).isEmpty)
            #expect(f.settings.assistantHandoffs.count == 1)
        }
    }

    private func rejectUnexpectedCheck(_: ReReviewVerifier.Input, _: AutomationAssistant, _: String) async throws -> ReReviewAssessment {
        Issue.record("Unexpected verification of a busy, retired or already processed decision.")
        throw CancellationError()
    }

    @Test(arguments: ["edit", "delete"])
    func aLateAssessmentCannotOverwriteTheOwnersLatestAnswer(_ action: String) async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let question = try f.productQuestion()
        _ = try await f.startIndependentFix()
        defer { f.gitlab.write("finish-label") }
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        try f.owner.saveDecision(question, selection: choice)
        let saved = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        let assessment = try f.settings.reconcileBusinessDecisions(.init(notes: [
            .init(noteID: 20, state: .addressed, reason: "Older analysis")]),
            for: Fixture.target, request: request, discussions: threads, fromAssessment: true)
        #expect(assessment.notes.first?.state == .uncertain)
        #expect(f.settings.storedBusinessDecisions(for: Fixture.target) == [saved])
        #expect(f.settings.userBusinessDecisions(for: Fixture.target, request: request).first?.chosenOption == "Keep guest renewals")
        f.gitlab.write("finish-label")
        await f.coordinator.waitForTermination()

        await f.owner.resumeDeferredDecisions { input, _, _ in
            let rule = try #require(input.businessDecisions.first)
            #expect(rule.id == saved.id)
            if action == "delete" {
                try f.owner.removeDecision(saved)
            } else {
                var edited = BusinessDecision.Selection()
                edited.choice = .custom
                edited.text = "Offer printed receipts."
                try f.owner.saveDecision(saved, selection: edited)
            }
            return .init(notes: [.init(noteID: 20, state: .blocking, reason: "Obsolete", appliedBusinessDecisionID: rule.id)])
        }

        let latest = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        #expect(latest.id != saved.id)
        #expect(f.settings.assistantHandoffs.count == 1)
        #expect(f.settings.businessReplyRevision(for: Fixture.target, discussionID: "receipt") == nil)
        if action == "delete" {
            #expect(latest.isPending)
            #expect(f.settings.userBusinessDecisions(for: Fixture.target, request: request).isEmpty)
            await f.owner.resumeDeferredDecisions(verify: rejectUnexpectedCheck)
        } else {
            #expect(latest.answer?.detail == "Offer printed receipts.")
            await f.owner.resumeDeferredDecisions { input, _, _ in
                let rule = try #require(input.businessDecisions.first)
                #expect(rule.id == latest.id)
                #expect(rule.answer.detail == "Offer printed receipts.")
                return .init(notes: [.init(noteID: 20, state: .blocking, reason: "Apply", appliedBusinessDecisionID: rule.id)])
            }
            await f.coordinator.waitForTermination()
            #expect(f.settings.assistantHandoffs.filter { $0.businessDecisionIDs == [20: latest.id] }.count == 1)
        }
    }

    @Test(arguments: ["restart", "remoteEffect", "userStop"])
    func aSecondDecisionCanReplaceOnlyTheConfirmedWorkerAfterItStops(_ scenario: String) async throws {
        let f = try Fixture(automationEnabled: false); defer { f.cleanup() }
        let question = try f.productQuestion()
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        _ = try f.settings.reconcileBusinessDecisions(.init(notes: [try BusinessDecisionFixture.note(21)]),
            for: Fixture.target, request: request, discussions: threads)
        let previous = try #require(f.settings.businessDecisions(for: Fixture.target).first { $0.noteID == 21 })
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        let answered = try #require(previous.answering(choice))
        try #require(f.settings.agentContexts.saveDecisions([answered, question], for: question.key))
        let original = try await f.startIndependentFix()
        defer { f.gitlab.write("finish-label") }
        f.gitlab.write("monitor-resume")
        choice.choice = .custom
        choice.text = "Print receipts for guests."
        let warning = try f.requireWarning(question, choice)
        #expect(f.settings.agentContexts.decisions(for: question.key).contains(question))
        #expect(throws: warning) {
            try f.monitor.submitBusinessDecision(question, selection: choice,
                confirmation: .init(activity: .init(id: "earlier-worker"), restart: true))
        }
        #expect(f.settings.assistantHandoffs.first?.execution?.cancellationOrigin == nil)
        #expect(f.settings.agentContexts.decisions(for: question.key).contains(question))

        try f.monitor.submitBusinessDecision(question, selection: choice, confirmation: .init(activity: warning, restart: true))
        let saved = try #require(f.settings.businessDecisions(for: Fixture.target).first { $0.noteID == 20 })
        #expect(saved.answer?.detail == choice.text)
        #expect(f.settings.assistantHandoffs.first?.execution?.cancellationOrigin == .agentContext)
        #expect(f.coordinator.isRunning(original.id))
        #expect(f.settings.assistantHandoffs.count == 1)
        #expect(!f.gitlab.has("rule-checked"))
        if scenario == "remoteEffect" { f.settings.assistantHandoffs[0].execution?.remoteEffects = [.sourceHead] }
        if scenario == "userStop" { f.coordinator.cancel(original.id) }
        f.gitlab.write("finish-label")

        if scenario == "restart" {
            try await f.waitFor("restarted-label")
            let replacement = try #require(f.settings.assistantHandoffs.first { $0.retryOf == original.id })
            #expect(replacement.feedbackNoteIDs == [21])
            #expect(replacement.manual == original.manual)
            #expect(replacement.allowsPush == original.allowsPush)
            #expect(f.gitlab.text("restarted-label") == "20,21")
            #expect(f.settings.assistantHandoffs.filter { $0.retryOf == original.id }.count == 1)
            await f.coordinator.waitForTermination()
            f.monitor.jobFinished(try #require(f.settings.assistantHandoffs.first { $0.id == replacement.id }))
        }
        try await f.waitFor("receipt-running")
        await f.coordinator.waitForTermination()
        #expect(!f.coordinator.isRunning(original.id))
        #expect(f.settings.assistantHandoffs.first { $0.id == original.id }?.execution?.state == .cancelled)
        #expect(f.settings.assistantHandoffs.filter { $0.businessDecisionIDs == [20: saved.id] }.count == 1)
        #expect(f.settings.assistantHandoffs.allSatisfy { $0.execution?.state.isActive != true })
        if scenario != "restart" {
            #expect(!f.gitlab.has("restarted-label"))
            #expect(f.settings.assistantHandoffs.allSatisfy { $0.retryOf != original.id })
            #expect(f.monitor.assistantJobActionError != nil)
        }
    }

    @Test func aFinishedWorkerIsNotReplayedIfItEndsWhileTheWarningIsOpen() async throws {
        let f = try Fixture(automationEnabled: false); defer { f.cleanup() }
        let question = try f.productQuestion()
        let job = try await f.startIndependentFix()
        defer { f.gitlab.write("finish-label") }
        f.gitlab.write("monitor-resume")
        var choice = BusinessDecision.Selection()
        choice.choice = .custom
        choice.text = "Print receipts for guests."
        let warning = try f.requireWarning(question, choice)
        f.gitlab.write("finish-label")
        await f.coordinator.waitForTermination()
        try f.monitor.submitBusinessDecision(question, selection: choice, confirmation: .init(activity: warning, restart: true))
        try await f.waitFor("receipt-running")
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.first { $0.id == job.id }?.execution?.state == .succeeded)
        #expect(f.settings.assistantHandoffs.allSatisfy { $0.retryOf != job.id })
    }

    @Test func theMonitorRechecksTheLatestAnswerOnceAfterTheWorkerReleasesTheMR() async throws {
        let f = try Fixture(automationEnabled: false); defer { f.cleanup() }
        let question = try f.productQuestion()
        let active = try await f.startIndependentFix()
        defer { f.gitlab.write("finish-label") }
        f.gitlab.write("monitor-resume")
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        let warning = try f.requireWarning(question, choice)
        #expect(f.settings.storedBusinessDecisions(for: Fixture.target) == [question])
        #expect(f.coordinator.isRunning(active.id))
        try f.monitor.submitBusinessDecision(question, selection: choice, confirmation: .init(activity: warning, restart: false))
        let original = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        choice.choice = .custom
        choice.text = "Print receipts for guests."
        let editWarning = try f.requireWarning(original, choice)
        try f.monitor.submitBusinessDecision(original, selection: choice, confirmation: .init(activity: editWarning, restart: false))
        #expect(f.settings.assistantHandoffs.first?.execution?.cancellationOrigin == nil)
        let saved = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        #expect(saved.id != original.id)
        #expect(!f.gitlab.has("rule-checked"))
        f.gitlab.write("finish-label")
        await f.coordinator.waitForTermination()
        let finished = try #require(f.settings.assistantHandoffs.first { $0.id == active.id })
        f.monitor.jobFinished(finished)
        f.monitor.jobFinished(finished)
        try await f.waitFor("rule-checked")
        let deadline = ContinuousClock.now + .seconds(5)
        while f.monitor.isLoading || f.settings.assistantHandoffs.count == 1 {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(10))
        }
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.count == 2)
        #expect(f.settings.assistantHandoffs.contains { $0.feedbackNoteIDs == [20] && $0.businessDecisionIDs == [20: saved.id] })
        #expect(f.settings.pendingBusinessNotes(for: Fixture.target).isEmpty)
        let current = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        #expect(current.deferredCheck == nil)
    }

    @Test func answeringDuringAnAnalysisRepeatsOnlyTheReadWithTheNewRule() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let question = try f.productQuestion()
        defer { f.gitlab.write("finish-check") }
        f.gitlab.write("monitor-resume")
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        var readings: [[UserBusinessDecision]] = []
        let analysis = Task {
            try await f.settings.agentContextVerifications.run(for: Fixture.target) { _ in
                let context = f.settings.userBusinessDecisions(for: Fixture.target, request: request)
                readings.append(context)
                if readings.count == 1 {
                    f.gitlab.write("check-started")
                    try? await f.gitlab.waitFor("finish-check")
                }
                return context
            }
        }
        try await f.waitFor("check-started")
        var choice = BusinessDecision.Selection()
        choice.choice = .custom
        choice.text = "Print receipts for guests."
        let warning = try f.requireWarning(question, choice)
        try f.monitor.submitBusinessDecision(question, selection: choice, confirmation: .init(activity: warning, restart: true))
        f.gitlab.write("finish-check")
        let rules = try await analysis.value

        #expect(readings.count == 2)
        #expect(readings.first?.isEmpty == true)
        #expect(rules.first?.userAnswer == choice.text)
        try await f.waitFor("receipt-running")
        await f.coordinator.waitForTermination()
    }

    @Test func theFollowUpWaitsUntilTheRestartedReadHasFinished() async throws {
        let f = try Fixture(automationEnabled: false); defer { f.cleanup() }
        let record = try f.productQuestion()
        f.gitlab.write("monitor-resume")
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        let user = try await f.glab.fetchAuthenticatedUser(host: Fixture.host, expectedUsername: "me")
        let active = Task {
            try await ManualFeedbackVerification.assess(request: request, discussions: threads, user: user,
                host: Fixture.host, settings: f.settings, glab: f.glab) { input, _, _ in
                    if input.userBusinessDecisions.isEmpty {
                        f.gitlab.write("reading")
                        try await f.gitlab.waitFor("stop-reading")
                        throw CancellationError()
                    }
                    #expect(input.userBusinessDecisions.first?.userAnswer == "Print receipts for guests.")
                    f.gitlab.write("restarted")
                    try await f.gitlab.waitFor("finish-analysis")
                    return .init(notes: [.init(noteID: 20, state: .blocking, reason: "Apply",
                                               appliedBusinessDecisionID: input.businessDecisions.first?.id)])
                }
        }
        defer { active.cancel(); f.gitlab.write("stop-reading"); f.gitlab.write("finish-analysis") }
        try await f.waitFor("reading")
        var choice = BusinessDecision.Selection()
        choice.choice = .custom
        choice.text = "Print receipts for guests."
        let warning = try f.requireWarning(record, choice)
        try f.monitor.submitBusinessDecision(record, selection: choice, confirmation: .init(activity: warning, restart: true))
        f.gitlab.write("stop-reading")
        try await f.waitFor("restarted")
        await f.monitor.refreshNow()
        #expect(!f.gitlab.has("rule-checked"))
        #expect(f.settings.assistantHandoffs.isEmpty)
        f.gitlab.write("finish-analysis")
        let result = try await active.value
        #expect(result.assessment.notes.first?.state == .uncertain)
        try await f.waitFor("rule-checked")
        try await f.waitFor("receipt-running")
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.map(\.feedbackNoteIDs) == [[20]])
    }

    @Test func aJobThatStartsDuringFinalAdmissionCannotMakeTheAppForgetTheAnswer() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let record = try f.productQuestion()
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        defer { f.gitlab.write("finish-label") }
        func takeSlot() async throws {
            f.gitlab.write("hold-label")
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
            // A launch already past the feedback coordinator's guard can still win the last read.
            _ = try await f.service.prepareFeedback(work: .init(host: Fixture.host, projectID: 1, iid: 2), noteIDs: [21],
                username: "me", settings: f.settings, glab: f.glab, manual: true,
                verifiedFingerprint: record.evidence.fingerprint, expectedHeadSHA: request.sha, shouldProceed: { true })
            try await f.waitFor("label-running")
        }
        f.gitlab.beforeCommand = { command in
            guard command.endpoint == "/projects/1/merge_requests/2", f.mrReads == 2 else { return }
            f.gitlab.beforeCommand = nil
            try await takeSlot()
        }
        try f.owner.saveDecision(record, selection: choice)
        await f.owner.resumeDeferredDecisions { input, _, _ in
            return .init(notes: [.init(noteID: 20, state: .blocking, reason: "Apply",
                                       appliedBusinessDecisionID: input.businessDecisions.first?.id)])
        }
        let saved = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        #expect(saved.savedSelection == choice)
        #expect(saved.holdsWork)
        #expect(f.settings.assistantHandoffs.count == 1)
        #expect(f.owner.failures.isEmpty)
        f.gitlab.write("finish-label")
        await f.coordinator.waitForTermination()
    }

    @Test func aChangedMRDoesNotAskTheOwnerToConfirmAnOutdatedAssumption() async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let original = try f.productQuestion()
        let changed = f.gitlab.text("request").replacingOccurrences(of: Fixture.head, with: String(repeating: "d", count: 40))
        f.gitlab.write("request", changed)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(changed.utf8))
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        let latest = "Guests can now renew without an account. Kiosk receipts are still outside the change."
        // when
        _ = try f.settings.reconcileBusinessDecisions(.init(notes: [
            .init(noteID: 20, state: .addressed, reason: latest)
        ]), for: Fixture.target, request: request, discussions: discussions)
        let current = try #require(f.settings.businessDecisions(for: Fixture.target).first)
        // then
        #expect(current.needsComparison)
        #expect(current.hasPreviousQuestionOnly)
        #expect(current.cardMessage == latest)
        #expect(current.change?.previousQuestion == original.question.question)
        #expect(current.answer == nil)
        var written = BusinessDecision.Selection()
        written.text = "Keep kiosk renewals as they were and exempt the kiosk from automatic receipts."
        let candidate = try #require(current.answering(written))
        let proposal = try #require(candidate.proposal(for: current.evidence))
        #expect(proposal.question == current.currentQuestion.question)
        #expect(proposal.question != original.question.question)
        #expect(proposal.requirement != original.question.business?.requirement)
        #expect(candidate.answer?.detail == written.text)
        let refreshed = try await f.owner.requestOptions(for: current) { _, _, _ in
            .init(notes: [try BusinessDecisionFixture.comparedNote(20)])
        }
        #expect(refreshed.question.business?.availableOptions.count == 2)
        #expect(!refreshed.hasPreviousQuestionOnly)
        #expect(refreshed.cardMessage == refreshed.question.business?.consequence)
        #expect(refreshed.answer == nil)
        #expect(f.settings.assistantHandoffs.isEmpty)
    }

    @Test(arguments: [false, true])
    func deletingASavedDecisionRetiresOnlyThatAnswer(_ resolved: Bool) async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let target = Fixture.target
        let question = try f.productQuestion()
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        var selection = BusinessDecision.Selection()
        selection.choice = .option(1)
        selection.text = "Keep the west door open."
        let choice = try #require(question.answering(selection))
        try #require(f.settings.agentContexts.saveDecisions([choice], for: question.key))
        if resolved {
            let closed = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(
                f.gitlab.text("discussions").replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#).utf8))
            f.settings.retireClosedDecisions(for: target, discussions: closed)
        }
        let row = MergeRequestBoardSnapshot.Row(item: try f.item(), latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: try f.item(), humanActionRequired: false, verifiesFeedback: false))
        let presentation = BusinessDecisionPresentation(row: row, monitor: f.monitor)
        let saved = try #require(presentation.saved.first)
        #expect(presentation.pending.isEmpty)
        #expect((presentation.primary == nil) == resolved)
        #expect(saved.isContextOnly == resolved)
        #expect(saved.savedSelection == selection)
        #expect(saved.newAnswer(for: saved.savedSelection) == nil)
        #expect(f.settings.userBusinessDecisions(for: target, request: request).first?.userAnswer == selection.text)
        try #require(f.settings.saveAgentContext("Keep member discounts.", for: target))
        // when
        var latest = saved
        if resolved {
            var edit = saved.savedSelection
            edit.text = "Keep the east door open."
            try f.owner.saveDecision(saved, selection: edit)
            await f.owner.resumeDeferredDecisions { _, _, _ in
                Issue.record("Editing a resolved thread asked for new work.")
                throw CancellationError()
            }
            #expect(throws: BusinessDecisionSubmission.Error.stale) { try f.owner.removeDecision(saved) }
            latest = try #require(BusinessDecisionPresentation(row: row, monitor: f.monitor).saved.first)
            #expect(latest.id != saved.id)
            #expect(latest.isContextOnly)
            #expect(f.settings.businessDecisions(for: target).isEmpty)
            #expect(f.settings.userBusinessDecisions(for: target, request: request).first?.userAnswer == edit.text)
        }
        try f.monitor.removeBusinessDecision(latest)
        // then
        #expect(throws: BusinessDecisionSubmission.Error.stale) { try f.owner.removeDecision(latest) }
        let restored = SettingsManager(defaults: f.defaults)
        try #require(restored.bindAuthenticatedAccount(Fixture.account))
        #expect(restored.userBusinessDecisions(for: target, request: request).isEmpty)
        #expect(restored.agentContextText(for: target) == "Keep member discounts.")
        #expect(restored.assistantHandoffs.isEmpty)
        #expect(f.gitlab.requests.isEmpty)
        let updated = BusinessDecisionPresentation(row: row, monitor: f.monitor)
        #expect(updated.saved.isEmpty)
        if resolved {
            #expect(restored.storedBusinessDecisions(for: target).isEmpty)
            #expect(updated.pending.isEmpty)
        } else {
            let reopened = try #require(updated.pending.first)
            #expect(reopened.id != saved.id)
            #expect(reopened.answer == nil)
            #expect(reopened.savedSelection == BusinessDecision.Selection())
            #expect(reopened.question == question.question)
            #expect(restored.businessDecisions(for: target) == [reopened])
            #expect(restored.businessReplyRevision(for: target, discussionID: "receipt") == nil)
            #expect(throws: BusinessDecisionSubmission.Error.incomplete) { try f.owner.removeDecision(reopened) }
        }
    }

    @Test(arguments: [false, true])
    func closingAThreadKeepsTheUsersAnswerWithoutKeepingWorkOpen(_ duringAssessment: Bool) throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let question = try f.productQuestion()
        let settings = f.settings
        let target = Fixture.target
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        _ = try settings.reconcileBusinessDecisions(.init(notes: [try BusinessDecisionFixture.note(21)]), for: target,
            request: request, discussions: threads)
        let other = try #require(settings.businessDecisions(for: target).first { $0.noteID == 21 })
        var selection = BusinessDecision.Selection()
        selection.choice = .option(1)
        selection.text = "Offer guest service at the desk."
        let saved = try #require(question.answering(selection))
        try #require(settings.agentContexts.saveDecisions([saved, other], for: question.key))
        let closed = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(
            f.gitlab.text("discussions").replacingOccurrences(of: #""resolvable":false"#, with: #""resolvable":true,"resolved":true"#)
                .replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#).utf8))
        // when
        if duringAssessment {
            _ = try settings.reconcileBusinessDecisions(.init(notes: []), for: target, request: request, discussions: closed)
        } else {
            settings.retireClosedDecisions(for: target, discussions: closed)
        }
        let restored = SettingsManager(defaults: f.defaults)
        try #require(restored.bindAuthenticatedAccount(Fixture.account))
        // then
        #expect(restored.businessDecisions(for: target).isEmpty)
        #expect(restored.pendingBusinessNotes(for: target).isEmpty)
        #expect(restored.decisionProposals(for: target, request: request, discussions: threads).isEmpty)
        let retained = restored.agentContexts.decisions(for: question.key)
        #expect(retained.count == 1)
        #expect(retained.first?.answer == saved.answer)
        let context = restored.userBusinessDecisions(for: target, request: request)
        #expect(context.count == 1)
        #expect(context.first?.userAnswer == selection.text)
        #expect(context.first?.chosenOption == "Require an account")
        #expect(context.first?.followUpQuestion == saved.answer?.option?.followUpQuestion)
        let block = try MRAgentContextPrompt.block(nil, decisions: context)
        #expect(block.contains("business decisions made by the user"))
        #expect(!block.contains("Keep guest renewals"))
        #expect(!block.contains(saved.id.uuidString))
        #expect(!block.contains("nextStep"))
        #expect(!block.contains("recommendation"))
        let retargeted = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(
            f.gitlab.text("request").replacingOccurrences(of: #""target_branch":"main""#, with: #""target_branch":"release""#).utf8))
        #expect(restored.userBusinessDecisions(for: target, request: retargeted).isEmpty)
        #expect(restored.agentContextText(for: target) == "Never change staff renewals.")
        #expect(restored.assistantHandoffs.isEmpty)
        try #require(restored.bindAuthenticatedAccount(.init(host: Fixture.host, username: "me", userID: 99)))
        #expect(restored.userBusinessDecisions(for: target, request: request).isEmpty)
    }

    @Test func requestingAlternativesOnlyUpdatesTheUnansweredQuestion() async throws {
        // given
        let f = try Fixture(automationEnabled: false); defer { f.cleanup() }
        let record = try f.productQuestion(written: true)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        _ = try f.settings.reconcileBusinessDecisions(.init(notes: [try BusinessDecisionFixture.note(21)]),
            for: Fixture.target, request: request, discussions: threads)
        let other = try #require(f.settings.businessDecisions(for: Fixture.target).first { $0.noteID == 21 })
        // when
        let updated = try await f.owner.requestOptions(for: record) { input, _, _ in
            #expect(input.businessDecisions.isEmpty)
            #expect(input.comparisonNoteIDs == [20])
            #expect(input.comparisonOnly)
            await #expect(throws: BusinessDecisionSubmission.Error.busy) {
                try await f.owner.requestOptions(for: record) { _, _, _ in
                    Issue.record("A double click launched a second check")
                    return .init(notes: [])
                }
            }
            return .init(notes: [try BusinessDecisionFixture.note(20),
                .init(noteID: 21, state: .blocking, reason: "A separate change")])
        }
        // then
        let options = try #require(updated.question.business?.availableOptions)
        #expect(options.count == 2)
        #expect(options.compactMap(\.recommendation) == ["It preserves guest access."])
        #expect(updated.answer == nil && updated.change == nil && updated.isPending)
        #expect(updated.id != record.id)
        #expect(updated.evidence == record.evidence)
        let restored = SettingsManager(defaults: f.defaults)
        try #require(restored.bindAuthenticatedAccount(Fixture.account))
        #expect(restored.businessDecisions(for: Fixture.target) == [updated, other])
        #expect(f.settings.assistantHandoffs.isEmpty)
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
        await #expect(throws: BusinessDecisionSubmission.Error.stale) {
            try await f.owner.requestOptions(for: record) { _, _, _ in
                Issue.record("A stale sheet launched another check")
                return .init(notes: [])
            }
        }
    }

    @Test(arguments: ["missing", "incomplete", "changed"])
    func aFailedComparisonCannotReplaceTheOriginalQuestionOrStartWork(_ outcome: String) async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let record = try f.productQuestion(written: true)
        // when
        await #expect(throws: BusinessDecisionSubmission.Error.self) {
            try await f.owner.requestOptions(for: record) { _, _, _ in
                if outcome == "missing" { return .init(notes: [try BusinessDecisionFixture.note(21)]) }
                if outcome == "incomplete" { return .init(notes: [try BusinessDecisionFixture.writtenNote(20)]) }
                f.gitlab.write("request", f.gitlab.text("request").replacingOccurrences(of: Fixture.base, with: String(repeating: "d", count: 40)))
                return .init(notes: [try BusinessDecisionFixture.note(20)])
            }
        }
        // then
        #expect(f.settings.businessDecisions(for: Fixture.target) == [record])
        #expect(f.settings.assistantHandoffs.isEmpty)
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func aConfirmedChoiceWithNoOutstandingWorkNeedsNoWorkerOrRemoteAction() async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let question = try f.productQuestion()
        var choice = BusinessDecision.Selection()
        choice.choice = .option(0)
        // when
        try f.owner.saveDecision(question, selection: choice)
        await f.owner.resumeDeferredDecisions { input, _, _ in
            .init(notes: [
                .init(noteID: 20, state: .informational, reason: "The current implementation already preserves guest renewals.",
                      appliedBusinessDecisionID: input.businessDecisions.first?.id),
                .init(noteID: 21, state: .blocking, reason: "Independent label")
            ])
        }
        // then
        #expect(f.settings.pendingBusinessNotes(for: Fixture.target).isEmpty)
        #expect(f.settings.businessDecisions(for: Fixture.target).first?.answer?.option?.title == "Keep guest renewals")
        #expect(f.settings.comparisonNoteIDs(for: Fixture.target).isEmpty)
        #expect(f.settings.assistantHandoffs.isEmpty)
        #expect(f.settings.feedbackSuggestionDecisions.entries(for: Fixture.target).isEmpty)
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func editingOneDecisionLeavesTheOtherQuestionOpenAndCannotReplayAnEarlierAnswer() async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let first = try f.productQuestion()
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("request"))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        let second = try BusinessDecisionFixture.note(21)
        _ = try f.settings.reconcileBusinessDecisions(.init(notes: [second]), for: Fixture.target,
            request: request, discussions: threads)
        let other = try #require(f.settings.businessDecisions(for: Fixture.target).first { $0.noteID == 21 })
        let verify: ReReviewCoordinator.Verify = { input, _, _ in
            #expect(input.userBusinessDecisions.isEmpty)
            #expect(input.businessDecisions.map(\.noteID) == [20])
            #expect(!input.comparisonOnly)
            let rule = try #require(input.businessDecisions.first)
            return .init(notes: [
                .init(noteID: 20, state: .blocking, reason: "Test this rule.", appliedBusinessDecisionID: rule.id),
                second
            ])
        }
        let row = MergeRequestBoardSnapshot.Row(item: try f.item(), latestJob: nil, intents: [],
            attentionPresentation: .init(evidence: try f.item(), humanActionRequired: true, verifiesFeedback: false))
        #expect(BusinessDecisionPresentation(row: row, monitor: f.monitor).pending.count == 2)
        var selection = BusinessDecision.Selection()
        selection.choice = .option(0)
        // when
        try f.owner.saveDecision(first, selection: selection)
        await f.owner.resumeDeferredDecisions(verify: verify)
        await f.coordinator.waitForTermination()
        let saved = try #require(f.settings.businessDecisions(for: Fixture.target).first { $0.noteID == 20 })
        #expect(BusinessDecisionPresentation(row: row, monitor: f.monitor).primary == other)
        selection.choice = .option(1)
        selection.text = "Make staffed renewals available for guests."
        try f.owner.saveDecision(saved, selection: selection)
        await f.owner.resumeDeferredDecisions(verify: verify)
        await f.coordinator.waitForTermination()
        #expect(throws: BusinessDecisionSubmission.Error.stale) {
            try f.owner.saveDecision(saved, selection: selection)
        }
        // then
        let restored = SettingsManager(defaults: f.defaults)
        try #require(restored.bindAuthenticatedAccount(Fixture.account))
        let decisions = restored.businessDecisions(for: Fixture.target)
        let edited = try #require(decisions.first { $0.noteID == 20 })
        #expect(edited.id != saved.id)
        #expect(edited.answer?.detail == selection.text)
        #expect(decisions.filter(\.isPending) == [other])
        #expect(restored.assistantHandoffs.count == 2)
        #expect(restored.assistantHandoffs.allSatisfy { $0.feedbackNoteIDs == [20] })
        #expect(Set(restored.assistantHandoffs.compactMap { $0.businessDecisionIDs?[20] }) == [edited.id, saved.id])
        #expect(restored.agentContextText(for: Fixture.target) == "Never change staff renewals.")
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: [3, 4])
    func aBaseChangeBetweenValidationAndAdmissionPausesTheSavedDecision(_ read: Int) async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let record = try f.productQuestion()
        let handler = try #require(f.gitlab.handler)
        f.gitlab.handler = { command in
            if command.endpoint == "/projects/1/merge_requests/2", f.mrReads == read {
                f.gitlab.write("request", f.gitlab.text("request").replacingOccurrences(
                    of: Fixture.base, with: String(repeating: "e", count: 40)))
            }
            return try await handler(command)
        }
        var selection = BusinessDecision.Selection()
        selection.choice = .option(0)
        // when
        try f.owner.saveDecision(record, selection: selection)
        await f.owner.resumeDeferredDecisions { input, _, _ in
            .init(notes: [
                .init(noteID: 20, state: .blocking, reason: "Test the exception.",
                      appliedBusinessDecisionID: input.businessDecisions.first?.id),
                .init(noteID: 21, state: .blocking, reason: "Label")
            ])
        }
        await f.coordinator.waitForTermination()
        // then
        #expect(f.mrReads >= read)
        #expect(f.settings.assistantHandoffs.isEmpty)
        let saved = try #require(f.settings.storedBusinessDecisions(for: Fixture.target).first)
        #expect(saved.savedSelection == selection)
        #expect(saved.deferredCheck?.requiresRetry == true)
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: ["same", "irrelevantCommit", "policyChanged", "differentNote", "differentTarget", "noConfirmation", "closed"])
    func anAnswerSurvivesOnlyAnApplicableReassessment(_ change: String) async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let record = try f.productQuestion()
        var selection = BusinessDecision.Selection()
        selection.choice = .option(0)
        let answer = try #require(record.answering(selection))
        try #require(f.settings.agentContexts.saveDecisions([answer], for: answer.key))
        var requestJSON = f.gitlab.text("request")
        var threadsJSON = f.gitlab.text("discussions")
        switch change {
        case "irrelevantCommit", "policyChanged", "noConfirmation":
            requestJSON = requestJSON.replacingOccurrences(of: Fixture.head, with: String(repeating: "c", count: 40))
        case "differentNote": threadsJSON = threadsJSON.replacingOccurrences(of: "receipts", with: "loans")
        case "differentTarget": requestJSON = requestJSON.replacingOccurrences(of: "main", with: "release")
        case "closed": threadsJSON = threadsJSON.replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#)
        default: break
        }
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(requestJSON.utf8))
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(threadsJSON.utf8))
        let note = ReReviewAssessment.Note(noteID: 20, state: .blocking, reason: "Changed conditions need checking.",
            appliedBusinessDecisionID: change == "noConfirmation" ? nil : answer.id)
        let assessed: [ReReviewAssessment.Note] = switch change {
        case "policyChanged": [try BusinessDecisionFixture.note(20)]
        case "closed": []
        default: [note]
        }
        // when
        let proposals = f.settings.decisionProposals(for: Fixture.target, request: request, discussions: threads)
        let result = try f.settings.reconcileBusinessDecisions(.init(notes: assessed), for: Fixture.target,
            request: request, discussions: threads)
        // then
        let stored = f.settings.businessDecisions(for: Fixture.target)
        #expect(proposals.isEmpty == ["differentNote", "differentTarget", "closed"].contains(change))
        if change == "closed" {
            #expect(stored.isEmpty)
        } else if change == "same" || change == "irrelevantCommit" {
            #expect(result.automaticWorkNoteIDs == [20])
            #expect(stored.first?.answer == answer.answer)
            #expect(stored.first?.evidence.request.head == request.sha)
            #expect(stored.first?.original.request.head == Fixture.head)
            #expect(stored.first?.id == answer.id)
        } else {
            #expect(result.automaticWorkNoteIDs.isEmpty)
            #expect(result.notes.first?.manualDecision != nil)
            #expect(stored.first?.change?.previousChoice == "Keep guest renewals")
            #expect(stored.first?.isPending == true)
            if change != "policyChanged" {
                #expect(stored.first?.question.business?.availableOptions.isEmpty == true)
                #expect(stored.first?.answering(selection) == nil)
            }
        }
    }

    @Test(arguments: ["narrow", "conditional", "custom", "written"])
    func anExplicitApplicableAnswerResumesOnlyItsNoteAndRemainsPrivate(_ choice: String) async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let record = try f.productQuestion(written: choice == "written")
        var selection = BusinessDecision.Selection()
        if choice != "written" {
            selection.choice = choice == "narrow" ? .option(0) : choice == "conditional" ? .option(1) : .custom
        }
        if choice != "narrow" { selection.text = "Offer guest receipts on paper at the desk." }
        let answer = selection
        let verify: ReReviewCoordinator.Verify = { input, _, _ in
            let candidate = try #require(input.businessDecisions.first)
            #expect(input.agentContext == "Never change staff renewals.")
            #expect(candidate.noteID == 20)
            #expect(candidate.answer == record.question.business.flatMap { answer.answer(for: $0) })
            return .init(notes: [
                .init(noteID: 20, state: .blocking, reason: "Test the selected rule.", appliedBusinessDecisionID: candidate.id),
                .init(noteID: 21, state: .blocking, reason: "Correct a separate label.")
            ])
        }
        // when
        try f.owner.saveDecision(record, selection: selection)
        await f.owner.resumeDeferredDecisions(verify: verify)
        await f.coordinator.waitForTermination()
        #expect(throws: BusinessDecisionSubmission.Error.stale) {
            try f.owner.saveDecision(record, selection: answer)
        }
        let restored = SettingsManager(defaults: f.defaults)
        try #require(restored.bindAuthenticatedAccount(Fixture.account))
        let saved = try #require(restored.businessDecisions(for: Fixture.target).first)
        // then
        let job = try #require(f.settings.assistantHandoffs.first)
        #expect(f.settings.assistantHandoffs.count == 1)
        #expect(job.feedbackNoteIDs == [20])
        #expect(job.businessDecisionIDs == [20: saved.id])
        #expect(!job.prompt.contains("Offer guest receipts") && !job.prompt.contains("Keep guest renewals"))
        #expect(saved.answer == record.question.business.flatMap { answer.answer(for: $0) })
        #expect(restored.agentContextText(for: Fixture.target) == "Never change staff renewals.")
        #expect(restored.feedbackSuggestionDecisions.entries(for: Fixture.target).isEmpty)
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
        try #require(restored.bindAuthenticatedAccount(.init(host: Fixture.host, username: "me", userID: 99)))
        #expect(restored.businessDecisions(for: Fixture.target).isEmpty)
    }

    @Test(arguments: ["noChoice", "conditional", "custom", "unrelated", "newHead", "newBase", "changedNote",
                      "resolved", "retargeted", "switched", "newInstruction", "permission", "noProof", "readFailure"])
    func staleOrIncompleteAnswersNeverLaunchAWorker(_ scenario: String) async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let record = try f.productQuestion()
        var selection = BusinessDecision.Selection()
        switch scenario {
        case "noChoice": break
        case "conditional": selection.choice = .option(1)
        case "custom": selection.choice = .custom; selection.text = "  "
        case "unrelated": selection.choice = .custom; selection.text = "The weather is fine."
        case "readFailure": f.gitlab.write("pause-first"); f.gitlab.write("release-first")
        default: break
        }
        if !["noChoice", "conditional", "custom", "unrelated"].contains(scenario) { selection.choice = .option(0) }
        let before = f.gitlab.requests.count
        let submitted = selection
        // when
        if ["noChoice", "conditional", "custom"].contains(scenario) {
            #expect(throws: BusinessDecisionSubmission.Error.incomplete) {
                try f.owner.saveDecision(record, selection: submitted)
            }
            #expect(f.gitlab.requests.count == before)
            #expect(f.settings.storedBusinessDecisions(for: Fixture.target) == [record])
            return
        }
        try f.owner.saveDecision(record, selection: submitted)
        await f.owner.resumeDeferredDecisions { input, _, _ in
            let candidate = try #require(input.businessDecisions.first)
            switch scenario {
            case "newHead":
                f.gitlab.write("request", f.gitlab.text("request").replacingOccurrences(of: Fixture.head, with: String(repeating: "d", count: 40)))
            case "newBase":
                f.gitlab.write("request", f.gitlab.text("request").replacingOccurrences(of: Fixture.base, with: String(repeating: "e", count: 40)))
            case "retargeted":
                f.gitlab.write("request", f.gitlab.text("request").replacingOccurrences(of: "main", with: "release"))
            case "changedNote":
                f.gitlab.write("discussions", f.gitlab.text("discussions").replacingOccurrences(of: "receipts", with: "late fees"))
            case "resolved":
                f.gitlab.write("discussions", f.gitlab.text("discussions").replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#))
            case "switched": f.glab.currentUsername = "other"
            case "newInstruction": _ = f.settings.saveAgentContext("Staff only.", for: Fixture.target)
            case "permission": f.settings.automation.allowFollowUpPush.toggle()
            case "unrelated":
                return .init(notes: [try BusinessDecisionFixture.note(20), .init(noteID: 21, state: .blocking, reason: "Label")])
            default: break
            }
            return .init(notes: [
                .init(noteID: 20, state: .blocking, reason: "Outstanding.", appliedBusinessDecisionID: scenario == "noProof" ? nil : candidate.id),
                .init(noteID: 21, state: .blocking, reason: "Label")
            ])
        }
        // then
        #expect(f.settings.assistantHandoffs.isEmpty)
        if scenario == "switched" {
            #expect(f.settings.storedBusinessDecisions(for: Fixture.target).isEmpty)
        }
        let saved = try #require(f.settings.agentContexts.decisions(for: record.key).first)
        #expect(saved.holdsWork)
        if scenario != "unrelated" { #expect(saved.savedSelection == submitted) }
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func aSecondSaveDuringVerificationCannotStartAnotherRun() async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        let record = try f.productQuestion()
        var selection = BusinessDecision.Selection()
        selection.choice = .option(0)
        f.gitlab.write("hold-read")
        let verify: ReReviewCoordinator.Verify = { input, _, _ in
            .init(notes: [.init(noteID: 20, state: .blocking, reason: "Test the exception.",
                                appliedBusinessDecisionID: input.businessDecisions.first?.id),
                          .init(noteID: 21, state: .blocking, reason: "Label")])
        }
        // when
        try f.owner.saveDecision(record, selection: selection)
        let first = Task { await f.owner.resumeDeferredDecisions(verify: verify) }
        try await f.waitFor("read-entered")
        #expect(throws: BusinessDecisionSubmission.Error.stale) {
            try f.owner.saveDecision(record, selection: selection)
        }
        await f.owner.resumeDeferredDecisions(verify: rejectUnexpectedCheck)
        f.gitlab.write("release-read")
        await first.value
        await f.coordinator.waitForTermination()
        // then
        #expect(f.settings.assistantHandoffs.count == 1)
    }

    @Test(arguments: ["current", "head", "discussion", "context"])
    func rawFeedbackLaunchRespectsOnlyACurrentSourceBoundManualDecision(_ change: String) async throws {
        // given
        let f = try Fixture(); defer { f.cleanup() }
        try await f.readyForRaw()
        var item = try f.item()
        let decision = try #require(try FeedbackManualDecisionFixture.note().manualDecision)
        item.authorFeedbackStatus = .init(head: change == "head" ? "old-head" : f.request.sha ?? "",
            fingerprint: change == "discussion" ? "old-discussion" : f.fingerprint,
            semanticContextFingerprint: change == "context" ? "old-context" : f.request.semanticContextFingerprint,
            phase: .complete, findings: [.init(id: 20, discussionID: "general-condition", reviewerID: 7,
                reviewerUsername: "alice", state: .needsVerification, reason: "External evidence required",
                waitingForReviewers: [], sourceNoteID: 20, manualDecision: decision)])
        // when
        let action = f.owner.action(for: item)
        // then
        #expect(action == (change == "current" ? nil : .ready(.assistant)))
        if change == "current" {
            await f.owner.runAttentionFeedback(for: item, manual: false)
            await f.coordinator.waitForTermination()
            #expect(f.settings.assistantHandoffs.isEmpty)
        }
    }

    @Test func aLateFailureFromAnEarlierAccountRevisionCannotBlockCurrentVerifiedFeedback() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        await fixture.monitor.bootstrap()
        try #require(fixture.glab.resolvedHost == Fixture.host && fixture.glab.glabPath != nil)
        fixture.gitlab.write("pause-first")
        let old = Task { await fixture.runVerified() }
        try await fixture.waitFor("first-entered")
        fixture.glab.currentUsername = "other"
        fixture.glab.currentUsername = "me"
        fixture.gitlab.write("release-first")
        await old.value
        await fixture.runVerified()
        await fixture.coordinator.waitForTermination()
        #expect(fixture.settings.assistantHandoffs.count == 1)
        #expect(fixture.settings.assistantHandoffs.first?.key.username == "me")
        #expect(fixture.settings.assistantHandoffs.first?.feedbackNoteIDs == [20])
    }

    @Test(arguments: [false, true])
    func rawAndVerifiedPreflightsShareOneLaunchSlot(_ verifiedFirst: Bool) async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await f.readyForRaw()
        let item = try f.item()
        f.gitlab.write("hold-read")
        let first = Task {
            if verifiedFirst { await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint) }
            else { await f.owner.runAttentionFeedback(for: item) }
        }
        try await f.waitFor("read-entered")
        #expect(f.owner.action(for: item) == .running)
        if verifiedFirst { await f.owner.runAttentionFeedback(for: item) }
        else { await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint) }
        #expect(f.mrReads == 1 && f.settings.assistantHandoffs.isEmpty)
        f.gitlab.write("release-read")
        await first.value
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.count == 1)
        #expect(f.owner.failures.isEmpty && f.owner.action(for: item) == nil)
    }

    @Test func oldCompletionCannotChangeTheNewAccountsStillPreparingSlot() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await f.readyForRaw()
        let item = try f.item()
        f.gitlab.write("pause-first")
        let old = Task { await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint) }
        try await f.waitFor("first-entered")
        f.glab.currentUsername = "other"; f.glab.currentUsername = "me"
        f.gitlab.write("hold-read")
        let current = Task { await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint) }
        try await f.waitFor("read-entered")
        f.gitlab.write("release-first")
        await old.value
        #expect(f.owner.action(for: item) == .running && f.owner.failures.isEmpty)
        f.gitlab.write("release-read")
        await current.value
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.count == 1 && f.owner.failures.isEmpty)
    }

    @Test(arguments: [false, true])
    func editingTheSameNoteCannotInheritAnEarlierFailure(_ updateFingerprint: Bool) async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await f.readyForRaw()
        let original = try f.item()
        f.gitlab.write("pause-first"); f.gitlab.write("release-first")
        await f.owner.runAttentionFeedback(for: original)
        #expect(f.owner.action(for: original) == .failed)
        let failure = try #require(f.owner.failures.first)
        var changed = original
        changed.feedback[0].body = "Edited request with the same note ID"
        if updateFingerprint { changed.observedDiscussionFingerprint = "new-observed-conversation" }
        let count = f.gitlab.requests.count
        #expect(f.owner.action(for: changed) == .ready(.assistant))
        #expect(!failure.matches(changed, host: Fixture.host, username: "me", revision: f.glab.accountRevision,
            configuration: f.settings.automation))
        #expect(f.gitlab.requests.count == count && f.settings.assistantHandoffs.isEmpty)
    }

    @Test func aCurrentFailureHoldsAutomaticReplayButAnExplicitManualRetryCanAdmit() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.gitlab.write("pause-first"); f.gitlab.write("release-first")
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: false)
        #expect(f.owner.failures.count == 1)
        let count = f.mrReads
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: false)
        #expect(f.mrReads == count && f.settings.assistantHandoffs.isEmpty)
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: true)
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.count == 1 && f.owner.failures.isEmpty)
    }

    @Test func aTypedAdmissionReturnsTheActualPersistedJobAndCoveredWorkDoesNotRefundItsAttempt() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        let outcome = try await f.prepare()
        guard case .admitted(let id) = outcome else { Issue.record("Expected an actual admitted Handoff"); return }
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.first?.id == id)
        // A discussion fingerprint suffices for the existing attempt budget, never for skipping a
        // product check when nobody supplied an assessment of this requirement and target.
        #expect(f.settings.assistantHandoffs.first?.verifiedFeedbackDigests == nil)
        #expect(f.settings.assistantHandoffs.first?.execution?.state == .succeeded)
        let attempts = f.settings.authorFeedbackAttempts
        try #require(!attempts.isEmpty)
        let repeated = try await f.prepare()
        #expect(repeated == .notAdmitted(.noActionableFeedback))
        #expect(f.settings.authorFeedbackAttempts == attempts && f.settings.assistantHandoffs.count == 1)
        let restored = SettingsManager(defaults: f.defaults)
        #expect(restored.assistantHandoffs.first?.id == id && restored.authorFeedbackAttempts == attempts)
    }

    @Test func noActionableFeedbackDoesNotBecomeAFailedLaunchOrADisplayedJob() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await f.readyForRaw()
        let old = try f.item()
        f.gitlab.write("discussions", Fixture.discussionJSON.replacingOccurrences(of: "\"resolvable\":false",
            with: "\"resolvable\":true,\"resolved\":true"))
        await f.owner.runAttentionFeedback(for: old)
        #expect(f.owner.failures.isEmpty && f.settings.assistantHandoffs.isEmpty)
        #expect(f.owner.action(for: old) == .ready(.assistant))
        var current = old; current.feedback = []; current.discussionObservation = .resolved
        #expect(f.owner.action(for: current) == nil)
    }

    @Test func changingConfigurationDuringPreflightDoesNotBecomeFailureOrAdmission() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.gitlab.write("hold-read")
        let pending = Task { await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint) }
        try await f.waitFor("read-entered")
        f.settings.automation.allowFollowUpPush.toggle()
        f.gitlab.write("release-read")
        await pending.value
        #expect(f.owner.failures.isEmpty && f.settings.assistantHandoffs.isEmpty)
        #expect(f.settings.authorFeedbackAttempts.isEmpty)
    }

    @Test func rawPreflightCanReadANewerHeadWithoutAUIHeadFence() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await f.readyForRaw()
        let old = try f.item()
        f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "head-a", with: "head-b"))
        await f.owner.runAttentionFeedback(for: old)
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.count == 1 && f.owner.failures.isEmpty)
    }

    @Test func notAdmittedDoesNotBlockALegalLaterExternalCommand() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.gitlab.write("request", Fixture.requestJSON.replacingOccurrences(of: "\"state\":\"opened\"", with: "\"state\":\"closed\""))
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: false)
        #expect(f.settings.assistantHandoffs.isEmpty && f.owner.failures.isEmpty)
        f.gitlab.write("request", Fixture.requestJSON)
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: false)
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.count == 1)
    }

    @Test func aRawFailureCannotBeReplayedAutomaticallyBySwitchingToVerifiedInput() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        try await f.readyForRaw()
        let item = try f.item()
        f.gitlab.write("pause-first"); f.gitlab.write("release-first")
        await f.owner.runAttentionFeedback(for: item, manual: false)
        #expect(f.owner.action(for: item) == .failed)
        let count = f.mrReads
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: false)
        await f.coordinator.waitForTermination()
        #expect(f.mrReads == count && f.settings.assistantHandoffs.isEmpty)
    }

    @Test func aChangedCanonicalDecisionRevisionDoesNotInheritTheOldFailure() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.gitlab.write("pause-first"); f.gitlab.write("release-first")
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: false)
        #expect(f.owner.failures.count == 1)
        let target = MRAutomationScope.Target(host: Fixture.host, username: "me", projectID: 1, iid: 2)
        let note = try #require(f.item().feedback.first)
        let decision = f.settings.feedbackSuggestionDecisions.ignore(note,
            concernSummary: "Specific concern", concernReason: "Explicit decision", for: target)
        let ignored = try #require(decision)
        let removed = f.settings.feedbackSuggestionDecisions.remove(ignored.id, for: target)
        #expect(removed)
        #expect(!f.settings.feedbackSuggestionDecisions.revision(for: target).isEmpty)
        #expect(f.owner.failures.isEmpty)
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: false)
        await f.coordinator.waitForTermination()
        #expect(f.settings.assistantHandoffs.count == 1)
    }

    @Test func aVerifiedFailureCannotDescribeFeedbackWhoseSelectedNoteWasRemoved() async throws {
        let f = try Fixture(); defer { f.cleanup() }
        f.gitlab.write("pause-first"); f.gitlab.write("release-first")
        await f.owner.runVerifiedAuthorFeedback(request: f.request, noteIDs: [20], fingerprint: f.fingerprint, manual: false)
        let failure = try #require(f.owner.failures.first)
        var current = try f.item()
        current.feedback = []
        #expect(!failure.matches(current, host: Fixture.host, username: "me", revision: f.glab.accountRevision,
            configuration: f.settings.automation))
    }

    @MainActor private final class Fixture {
        static let head = String(repeating: "a", count: 40)
        static let base = String(repeating: "b", count: 40)
        static let target = MRAutomationScope.Target.mergeRequest(host: host, username: "me", projectID: 1, iid: 2)
        static let account = GitLabAccountIdentity(host: host, username: "me", userID: 3)

        func productQuestion(written: Bool = false) throws -> BusinessDecisionRecord {
            try #require(settings.bindAuthenticatedAccount(Self.account))
            try #require(settings.save())
            try #require(settings.saveAgentContext("Never change staff renewals.", for: Self.target))
            let json = Self.requestJSON.replacingOccurrences(of: #""sha":"head-a""#,
                with: #""sha":"\#(Self.head)","target_project_id":1,"diff_refs":{"base_sha":"\#(Self.base)","head_sha":"\#(Self.head)"}"#)
            gitlab.write("request", json)
            gitlab.write("discussions", #"[{"id":"receipt","notes":[{"id":20,"author":{"id":7,"username":"alice"},"system":false,"body":"Consider accounts for receipts.","resolvable":true,"resolved":false}]},{"id":"label","notes":[{"id":21,"author":{"id":8,"username":"bob"},"system":false,"body":"Fix a label.","resolvable":false}]}]"#)
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("request"))
            let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("discussions"))
            _ = try settings.reconcileBusinessDecisions(
                .init(notes: [try written ? BusinessDecisionFixture.writtenNote(20) : BusinessDecisionFixture.note(20),
                              .init(noteID: 21, state: .blocking, reason: "Label")]),
                for: Self.target, request: request, discussions: threads)
            return try #require(settings.businessDecisions(for: Self.target).first)
        }

        static let host = "gitlab.example.test"
        static let requestJSON = #"{"project_id":1,"iid":2,"author":{"id":3,"username":"me","name":"Me"},"title":"Example MR","web_url":"https://gitlab.example.test/group/repo/-/merge_requests/2","state":"opened","draft":false,"sha":"head-a","source_branch":"feature","target_branch":"main","source_project_id":1,"labels":[]}"#
        static let discussionJSON = #"[{"id":"general-condition","notes":[{"id":20,"author":{"id":7,"username":"alice"},"system":false,"body":"Please rename X","resolvable":false}]}]"#
        let name = "MRFeedbackLaunchCoordinatorTests.\(UUID())"
        let defaults: UserDefaults
        let directory: URL
        let settings: SettingsManager
        let gitlab = InMemoryGitLab()
        let glab: GlabService
        let coordinator: AssistantJobCoordinator
        let monitor: TodoMonitorService
        let service: TodoAutomationService
        let providers: AssistantDependencyMonitor
        let inbox: InboxTodoStore
        let owner: MRFeedbackLaunchCoordinator
        let request: GitLabMergeRequest
        var fingerprint: String
        init(automationEnabled: Bool = true, capacity: Int = 4) throws {
            defaults = try #require(UserDefaults(suiteName: name))
            directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            settings = SettingsManager(defaults: defaults)
            settings.onboardingCompleted = false
            settings.automation.applyPreset(.full, for: .codex)
            if !automationEnabled { settings.automation.packageDecision = .disabled }
            settings.automation.scope.setEnabled(true, for: .init(host: Self.host, username: "me", projectID: 1, iid: 2))
            settings.save()
            glab = gitlab.service(host: Self.host, username: "me")
            settings.glabPath = glab.glabPath
            settings.resolvedHost = Self.host
            settings.save()
            request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(Self.requestJSON.utf8))
            let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(Self.discussionJSON.utf8))
            fingerprint = try #require(ReviewVerdict.fingerprint(discussions))
            coordinator = AssistantJobCoordinator(maximumConcurrentJobs: capacity, execute: { [gitlab] job, settings in
                if job.feedbackNoteIDs == [20] { gitlab.write("receipt-running") }
                if job.feedbackNoteIDs == [21], job.retryOf != nil {
                    let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("request"))
                    let notes = settings.userBusinessDecisions(for: Self.target, request: request).map(\.sourceNoteID)
                    gitlab.write("restarted-label", notes.sorted().map(String.init).joined(separator: ","))
                } else if gitlab.has("hold-label"), job.feedbackNoteIDs == [21] {
                    gitlab.write("label-running")
                    try await gitlab.waitFor("finish-label")
                }
                return .init(result: .init(status: .succeeded, summary: "Synthetic execution"), output: "")
            })
            service = TodoAutomationService(canAutomate: { _ in true }, jobCoordinator: coordinator, followUpDirectory: directory)
            monitor = TodoMonitorService(settings: settings, glab: glab,
                notifications: NotificationService(authorization: { .denied }, post: { _ in }), automation: service,
                reviewJobCoordinator: coordinator, businessDecisionVerifier: { [gitlab] input, _, _ in
                    try #require(gitlab.has("monitor-resume"))
                    #expect(!gitlab.has("rule-checked"))
                    let rule = try #require(input.businessDecisions.first)
                    #expect(rule.answer.detail == "Print receipts for guests.")
                    gitlab.write("rule-checked")
                    return .init(notes: [.init(noteID: 20, state: .blocking, reason: "Apply", appliedBusinessDecisionID: rule.id),
                                         .init(noteID: 21, state: .addressed, reason: "Label fixed")])
                })
            providers = AssistantDependencyMonitor(probe: { _ in .ready(URL(fileURLWithPath: "/in-memory/assistant")) })
            inbox = InboxTodoStore(settings: settings, glab: glab)
            owner = MRFeedbackLaunchCoordinator(settings: settings, glab: glab, automation: service, inbox: inbox,
                providers: providers, health: AssistantCLIHealthStore(defaults: defaults, persists: false))
            gitlab.write("request", Self.requestJSON)
            gitlab.write("discussions", Self.discussionJSON)
            gitlab.handler = { [gitlab] command in
                if command.arguments.first == "config" { return InMemoryGitLab.output(Self.host) }
                if command.arguments.first == "auth" { return InMemoryGitLab.output(error: "Logged in to \(Self.host) as me") }
                switch command.endpoint {
                case "/user":
                    let id = gitlab.has("other-account") ? 76 : 3
                    return InMemoryGitLab.output(#"{"id":\#(id),"username":"me","name":"Me"}"#)
                case _ where gitlab.has("monitor-resume") && command.arguments.contains(where: {
                    $0.hasPrefix("/todos?") || $0.hasPrefix("/merge_requests?")
                }):
                    return InMemoryGitLab.output("[]")
                case let path where path.hasSuffix("/raw_diffs"): return InMemoryGitLab.output("diff --git a/Receipt b/Receipt")
                case let path where path.contains("/draft_notes"): return InMemoryGitLab.output("[]")
                case "/projects/1/merge_requests/2":
                    if gitlab.has("pause-first") {
                        gitlab.remove("pause-first")
                        gitlab.write("first-entered")
                        try await gitlab.waitFor("release-first")
                        throw GlabError.unknown("Earlier account read failed")
                    }
                    if gitlab.has("hold-read") {
                        gitlab.remove("hold-read"); gitlab.write("read-entered")
                        try await gitlab.waitFor("release-read")
                    }
                    return try gitlab.response("request")
                case let path where path.contains("/discussions?"): return try gitlab.response("discussions")
                case let path where path.hasPrefix("/projects/1/merge_requests?"): return InMemoryGitLab.output("[]")
                case "/projects/1": return InMemoryGitLab.output(#"{"default_branch":"main"}"#)
                default: return try gitlab.unexpected(command)
                }
            }
        }
        var mrReads: Int { gitlab.requests.filter { $0.endpoint == "/projects/1/merge_requests/2" }.count }
        func requireWarning(_ record: BusinessDecisionRecord, _ selection: BusinessDecision.Selection) throws -> BusinessDecisionSubmission.Activity {
            do {
                try monitor.submitBusinessDecision(record, selection: selection)
                Issue.record("A running agent needs explicit confirmation before saving.")
                throw CancellationError()
            } catch let warning as BusinessDecisionSubmission.Activity { return warning }
        }

        func startIndependentFix() async throws -> AssistantAutomationRunner.Handoff {
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: gitlab.data("request"))
            let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("discussions"))
            gitlab.write("hold-label")
            await owner.runVerifiedAuthorFeedback(request: request, noteIDs: [21],
                fingerprint: try #require(ReviewVerdict.fingerprint(discussions)))
            let job = try #require(settings.assistantHandoffs.first)
            try await waitFor("label-running")
            return job
        }
        func item() throws -> MergeRequestAttentionMonitor.Item {
            let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("discussions"))
            return .init(id: .init(projectID: 1, iid: 2), title: request.title, url: request.webURL,
                observedDiscussionFingerprint: ReviewVerdict.fingerprint(discussions), discussionObservation: .unresolvedIncoming,
                mergeRequest: request, isAuthored: true, feedback: discussions.flatMap(\.notes))
        }
        func readyForRaw() async throws {
            await monitor.bootstrap()
            inbox.bindAccount(host: Self.host, username: "me", revision: glab.accountRevision)
            inbox.accept([])
            gitlab.write("discussions", Self.discussionJSON.replacingOccurrences(of: "\"resolvable\":false",
                with: "\"resolvable\":true,\"resolved\":false"))
            let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: gitlab.data("discussions"))
            fingerprint = try #require(ReviewVerdict.fingerprint(discussions))
            providers.refresh(force: true)
            let deadline = ContinuousClock.now + .seconds(3)
            while providers.isChecking, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(providers.available.contains(.codex))
        }
        func prepare() async throws -> TodoAutomationService.FeedbackPreparationOutcome {
            try await service.prepareFeedback(work: .init(host: Self.host, projectID: 1, iid: 2), noteIDs: [20], username: "me",
                settings: settings, glab: glab, manual: false, verifiedFingerprint: fingerprint,
                expectedHeadSHA: request.sha, shouldProceed: { true })
        }
        func runVerified(manual: Bool = false) async {
            await monitor.runVerifiedAuthorFeedback(request: request, noteIDs: [20], fingerprint: fingerprint, manual: manual)
        }
        func waitFor(_ flag: String) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !gitlab.has(flag), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(gitlab.has(flag))
        }
        func cleanup() {
            monitor.stopTimer()
            gitlab.close()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
