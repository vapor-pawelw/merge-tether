import Foundation
import Testing
@testable import MergeTether

@MainActor
@Suite struct AssistantJobCoordinatorTests {
    @Test(arguments: [AutomationPackageDecision.undecided, .disabled, .enabled], [false, true])
    func executableAdmissionRequiresConsentUnlessManuallyRequested(_ decision: AutomationPackageDecision, _ manual: Bool) async throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        settings.automation.packageDecision = decision
        var value = job()
        value.manual = manual
        settings.assistantHandoffs = [value]
        var executions = 0
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            executions += 1
            return .init(result: .init(status: .succeeded, summary: "Review complete"), output: "")
        })

        // when
        let admitted = coordinator.schedule(value, settings: settings)
        await coordinator.waitForTermination()

        // then
        #expect(admitted == (manual || decision == .enabled))
        #expect(executions == (admitted ? 1 : 0))
        #expect(settings.automaticActionsAllowed)
    }

    @Test(arguments: [false, true])
    func corruptedRequiredJournalDeniesExecutableWorkIncludingManualJobs(_ manual: Bool) async throws {
        // given
        let (_, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(Data("unsupported job history".utf8), forKey: "assistantHandoffs")
        let settings = SettingsManager(defaults: defaults)
        var value = job()
        value.manual = manual
        settings.assistantHandoffs = [value]
        var executions = 0
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            executions += 1
            return .init(result: .init(status: .succeeded, summary: "Fixture"), output: "")
        })

        // when
        let scheduled = coordinator.schedule(value, settings: settings)
        await coordinator.waitForTermination()

        // then
        #expect(!scheduled && executions == 0)
        #expect(defaults.data(forKey: "assistantHandoffs") == Data("unsupported job history".utf8))
    }

    @Test func queuedWorkReleasesTheMergeRequestWhenPersistenceDegrades() async throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = job(iid: 1), second = job(iid: 2)
        settings.assistantHandoffs = [first, second]
        var gate: CheckedContinuation<Void, Never>?
        var started: [UUID] = []
        let coordinator = AssistantJobCoordinator(maximumConcurrentJobs: 1, execute: { value, _ in
            started.append(value.id)
            if value.id == first.id { await withCheckedContinuation { gate = $0 } }
            return .init(result: .init(status: .succeeded, summary: "Fixture"), output: "")
        })
        #expect(coordinator.schedule(first, settings: settings))
        #expect(coordinator.schedule(second, settings: settings))
        for _ in 0..<100 where gate == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(gate != nil)

        // when
        settings.recordPersistenceFailure("workflowActivity")
        gate?.resume()
        await coordinator.waitForTermination()

        // then
        #expect(started == [first.id])
        #expect(settings.assistantHandoffs[1].execution?.state == .cancelled)
        #expect(settings.assistantHandoffs[1].execution?.cancellationOrigin == .policy)
        #expect(!coordinator.isWorking(on: second.key.work))
    }

    @Test func failureSavingTheRunningStateCannotLaunchTheExecutor() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let value = AssistantAutomationRunner.Handoff(id: UUID(), key: job().key, title: "Fixture", prompt: "",
            createdAt: Date(timeIntervalSinceReferenceDate: .nan), allowsPush: false, execution: .init(state: .queued))
        settings.assistantHandoffs = [value]
        var executions = 0
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            executions += 1
            return .init(result: .init(status: .succeeded, summary: "Fixture"), output: "")
        })
        #expect(coordinator.schedule(value, settings: settings))
        await coordinator.waitForTermination()
        #expect(executions == 0)
        #expect(settings.persistenceDegraded.contains("assistantHandoffs"))
    }

    @Test func cancellationDuringAProviderHoldDoesNotRequeueCancelledWork() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let health = AssistantCLIHealthStore(defaults: defaults)
        let original = job()
        settings.assistantHandoffs = [original]
        var entered = false
        let coordinator = AssistantJobCoordinator(healthStore: health, execute: { _, _ in
            entered = true
            health.record(.init(kind: .rateLimited), assistant: .codex,
                executable: URL(fileURLWithPath: "/example/codex"), startedAt: Date())
            try? await Task.sleep(for: .seconds(20))
            throw AssistantUsageRunner.AccessError.temporarilyUnavailable(.rateLimited)
        })
        #expect(coordinator.schedule(original, settings: settings))
        for _ in 0..<100 where !entered { try await Task.sleep(for: .milliseconds(5)) }
        coordinator.cancel(original.id)
        for _ in 0..<100 where coordinator.isRunning(original.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(settings.assistantHandoffs[0].execution?.state == .cancelled)
        #expect(!coordinator.isWorking(on: original.key.work))
    }

    @Test(arguments: [AssistantJobExecution.State.failed, .interrupted, .succeeded])
    func stopPersistsAfterTheLiveTaskHasAlreadyExited(_ state: AssistantJobExecution.State) throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = job(state: state)
        settings.assistantHandoffs = [original]
        AssistantAutomationRunner.cancel(original.id, settings: settings)
        let restored = SettingsManager(defaults: defaults).assistantHandoffs.first?.execution
        #expect(restored?.cancellationOrigin == .user)
        #expect(restored?.state == state)
    }

    @Test func anAutomaticReconciliationCannotBypassItsParentsExplicitStop() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        var original = job(state: .blocked)
        original.execution?.cancellationOrigin = .user
        settings.assistantHandoffs = [original]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .blocked, summary: "Fixture only"), output: "")
        })
        do {
            _ = try await AssistantAutomationRunner.launch(.codex, title: "Reconcile",
                mergeRequestURL: URL(string: "https://gitlab.example.org/group/project/-/merge_requests/2")!,
                prompt: "Reconcile the assigned task", workspace: "", access: .gitLabRead,
                work: original.key.work, username: original.key.username, settings: settings,
                mrWorkflow: .followUp, manual: false, expectedHeadSHA: "head", jobCoordinator: coordinator,
                retryOf: original.id)
            await coordinator.waitForTermination()
            Issue.record("The stopped parent must veto all automatic reconciliation")
        } catch { #expect(error as? AssistantJobExecutor.ExecutionError == .disabledPermission) }
        #expect(settings.assistantHandoffs.count == 1)
    }

    @Test func lateStopAlsoVetoesAutomaticDescendantsButPreservesAnExplicitManualRetry() throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = job(state: .failed)
        var automatic = job(state: .failed)
        automatic.retryOf = original.id; automatic.manual = false
        var manual = job(state: .failed)
        manual.retryOf = original.id; manual.manual = true
        settings.assistantHandoffs = [original, automatic, manual]
        AssistantAutomationRunner.cancel(original.id, settings: settings)
        let saved = SettingsManager(defaults: defaults).assistantHandoffs
        #expect(saved.first { $0.id == original.id }?.execution?.cancellationOrigin == .user)
        #expect(saved.first { $0.id == automatic.id }?.execution?.cancellationOrigin == .user)
        #expect(saved.first { $0.id == manual.id }?.execution?.cancellationOrigin == nil)
    }

    @Test(arguments: [AssistantJobExecution.CancellationOrigin.user, .policy])
    func cancellingQueuedWorkPersistsItsOriginBeforeFinishing(_ origin: AssistantJobExecution.CancellationOrigin) throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let health = AssistantCLIHealthStore(defaults: defaults)
        health.record(.init(kind: .rateLimited), assistant: .codex,
            executable: URL(fileURLWithPath: "/example/codex"), startedAt: Date())
        let original = job()
        settings.assistantHandoffs = [original]
        let coordinator = AssistantJobCoordinator(healthStore: health, execute: { _, _ in
            Issue.record("Cancelled queued work must not execute")
            throw CancellationError()
        })
        var observedOrigin: AssistantJobExecution.CancellationOrigin?
        coordinator.onFinished = { _ in
            observedOrigin = SettingsManager(defaults: defaults).assistantHandoffs.first?.execution?.cancellationOrigin
        }
        #expect(coordinator.schedule(original, settings: settings))

        // when
        coordinator.cancel(original.id, origin: origin)

        // then
        let persisted = SettingsManager(defaults: defaults).assistantHandoffs.first?.execution
        #expect(persisted?.state == .cancelled)
        #expect(persisted?.cancellationOrigin == origin && observedOrigin == origin)
        #expect(!coordinator.isRunning(original.id))
    }

    @Test(arguments: [AssistantJobExecution.CancellationOrigin.user, .policy])
    func runningCancellationOriginSurvivesTerminationAndCheckpointRecovery(_ origin: AssistantJobExecution.CancellationOrigin) async throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = job()
        settings.assistantHandoffs = [original]
        var continuation: CheckedContinuation<Void, Never>?
        let coordinator = AssistantJobCoordinator(execute: { handoff, _ in
            await withCheckedContinuation { continuation = $0 }
            try await AssistantJobJournal.save(.init(result: .init(status: .succeeded, summary: "Saved work"),
                output: "Verified completion"), for: handoff)
            throw CancellationError()
        })
        #expect(coordinator.schedule(original, settings: settings))
        for _ in 0..<100 where continuation == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(continuation != nil)

        // when
        coordinator.cancel(original.id, origin: origin)
        let beforeCleanup = SettingsManager(defaults: defaults).assistantHandoffs.first?.execution?.cancellationOrigin
        coordinator.prepareForTermination(settings: settings)
        continuation?.resume()
        await coordinator.waitForTermination()
        let restarted = SettingsManager(defaults: defaults)
        let recovery = AssistantJobCoordinator(execute: { _, _ in
            Issue.record("A recovered completion must not execute again")
            throw CancellationError()
        })
        recovery.synchronizeInterruptedRuns(settings: restarted)

        // then
        let persisted = restarted.assistantHandoffs.first?.execution
        #expect(beforeCleanup == origin)
        #expect(persisted?.state == .succeeded)
        #expect(persisted?.cancellationOrigin == origin)
        #expect(SettingsManager(defaults: defaults).assistantHandoffs.first?.execution?.cancellationOrigin == origin)
    }

    @Test func explicitStopIsTheDefaultAndCannotBeOverwrittenByLaterPolicyCancellation() async throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = job()
        settings.assistantHandoffs = [original]
        var continuation: CheckedContinuation<Void, Never>?
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            await withCheckedContinuation { continuation = $0 }
            throw CancellationError()
        })
        #expect(coordinator.schedule(original, settings: settings))
        for _ in 0..<100 where continuation == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(continuation != nil)

        // when
        coordinator.cancel(original.id)
        coordinator.cancel(original.id, origin: .policy)
        continuation?.resume()
        await coordinator.waitForTermination()

        // then
        let persisted = SettingsManager(defaults: defaults).assistantHandoffs.first?.execution
        #expect(persisted?.state == .cancelled)
        #expect(persisted?.cancellationOrigin == .user)
    }

    @Test func unavailableCheckpointKeyCannotBlockTheMainActorOrTheCaller() async throws {
        let releaseKey = DispatchSemaphore(value: 0)
        defer { releaseKey.signal() }
        let loader = AssistantCheckpointKeyLoader {
            releaseKey.wait()
            return Data(repeating: 1, count: 32)
        }
        var mainActorRan = false
        Task { @MainActor in mainActorRan = true }
        let first = await loader.key(timeout: .milliseconds(30))
        #expect(first == nil && mainActorRan)
        releaseKey.signal()
        let recovered = await loader.key(timeout: .seconds(1))
        #expect(recovered == Data(repeating: 1, count: 32))
    }

    @Test func terminationHasABoundEvenWhenCleanupIgnoresCancellation() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = job()
        settings.assistantHandoffs = [original]
        var continuation: CheckedContinuation<Void, Never>?
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            await withCheckedContinuation { continuation = $0 }
            throw CancellationError()
        })
        #expect(coordinator.schedule(original, settings: settings))
        for _ in 0..<100 where continuation == nil { try await Task.sleep(for: .milliseconds(5)) }
        coordinator.prepareForTermination(settings: settings)
        let clock = ContinuousClock(), start = ContinuousClock.now
        await coordinator.waitForTermination(timeout: .milliseconds(40))
        #expect(start.duration(to: clock.now) < .seconds(1))
        #expect(settings.assistantHandoffs[0].execution?.state == .interrupted)
        continuation?.resume()
        await coordinator.waitForTermination()
    }

    @Test(arguments: [AssistantJobExecution.State.queued, .running, .interrupted])
    func startupRecoversOnlyTheExactDeadNeverStartedPipelineClaim(_ state: AssistantJobExecution.State) throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let owner = ExistingPipelineWorkDetector(directory: folder, installationID: "com.test.local", processID: 700)
        var original = job(state: state)
        let optionalClaim = try owner.registerRun(for: .init(host: original.key.work.host, projectID: 1,
            mergeRequestIID: original.key.work.iid, pipelineID: 12))
        let claim = try #require(optionalClaim)
        try owner.bindRun(original.id, to: claim)
        original.pipelineReservation = claim
        settings.assistantHandoffs = [original]
        settings.save()
        let detector = ExistingPipelineWorkDetector(directory: folder, installationID: "com.test.local", processState: { _ in .dead })
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            Issue.record("Startup must not replay the interrupted executor")
            throw CancellationError()
        })

        coordinator.synchronizeInterruptedRuns(settings: settings, pipelineWorkDetector: detector)

        #expect(settings.assistantHandoffs.first?.execution?.state == .interrupted)
        #expect(detector.hasActiveReservation(for: claim) == (state != .queued))
        #expect(detector.status(for: claim) == .registered)
        #expect(SettingsManager(defaults: defaults).assistantHandoffs.first?.execution?.state == .interrupted)
    }

    @Test func aCompletedCheckpointIsRecoveredWithoutReplayingTheCLI() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var original = job(state: .running)
        original.execution?.workingDirectory = folder.path
        settings.assistantHandoffs = [original]
        try await AssistantJobJournal.save(.init(result: .init(status: .succeeded, summary: "Saved verified work"),
            output: "Transcript"), for: original)
        let coordinator = AssistantJobCoordinator(execute: { _, _ in Issue.record("Must not replay"); throw CancellationError() })
        coordinator.synchronizeInterruptedRuns(settings: settings)
        #expect(settings.assistantHandoffs[0].execution?.state == .succeeded)
        #expect(settings.assistantHandoffs[0].execution?.summary == "Saved verified work")
        #expect(settings.assistantHandoffs[0].execution?.output == "Transcript")
        #expect(settings.assistantHandoffs[0].deliveredFeedbackTodos.isEmpty)
        var another = job(state: .running)
        another.execution?.workingDirectory = folder.path
        settings.assistantHandoffs = [another]
        coordinator.synchronizeInterruptedRuns(settings: settings)
        #expect(settings.assistantHandoffs[0].execution?.state == .interrupted)
        var bytes = try Data(contentsOf: AssistantJobJournal.checkpointURL(for: original.id))
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: AssistantJobJournal.checkpointURL(for: original.id))
        settings.assistantHandoffs = [original]
        coordinator.synchronizeInterruptedRuns(settings: settings)
        #expect(settings.assistantHandoffs[0].execution?.state == .interrupted)
    }

    @Test func aVerdictCannotAuthorizeApprovalAfterTheReviewInstructionsChange() async throws {
        let (settings, suite, defaults) = try fixture()
        var original = job(state: .succeeded)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: AssistantJobJournal.checkpointURL(for: original.id))
        }
        let target = original.key.automationTarget
        let user = GitLabAuthenticatedUser(id: 3, username: "me")
        try #require(settings.bindAuthenticatedAccount(user.account(on: target.host)))
        original.accountUserID = user.id
        original.workflow = .review
        original.expectedHeadSHA = String(repeating: "a", count: 40)
        settings.assistantHandoffs = [original]
        var verdict = ReviewVerdict(version: 1, host: target.host, projectID: 1, iid: 2,
            headSHA: original.expectedHeadSHA!, verdict: .noObjections, discussionFingerprint: ReviewVerdict.fingerprint([]))
        verdict.username = user.username
        verdict.userID = user.id
        verdict.runID = original.id
        try ReviewVerdictStore.saveAuthenticatedVerdict(verdict, in: directory)
        func current() -> ReviewVerdict? {
            ReviewVerdictStore.authenticatedVerdict(host: target.host, projectID: 1, iid: 2, user: user,
                settings: settings, in: directory)
        }
        let outcome = AssistantJobCoordinator.Outcome(result: .init(status: .succeeded, summary: "Reviewed"), output: "")
        try await AssistantJobJournal.save(outcome, for: original, reviewVerdict: verdict)
        #expect(current() == verdict)
        try #require(settings.saveAgentContext("Review migration", for: target))
        #expect(current() == nil)
        try await AssistantJobJournal.save(outcome, for: original, reviewVerdict: verdict,
            agentContextRevision: settings.agentContextRevision(for: target))
        #expect(current() == verdict)
        try #require(settings.saveAgentContext("Review compatibility", for: target))
        #expect(current() == nil)
        #expect(AssistantJobJournal.reviewVerdict(for: original) == verdict)
    }

    @Test func authenticatedReviewEvidenceBindsTheExactRunAccountHeadAndVerdict() async throws {
        var original = job(state: .running)
        original.workflow = .review
        original.expectedHeadSHA = String(repeating: "a", count: 40)
        var verdict = ReviewVerdict(version: 1, host: original.key.work.host, projectID: 1, iid: 2,
            headSHA: original.expectedHeadSHA!, verdict: .noObjections,
            discussionFingerprint: ReviewVerdict.fingerprint([]))
        verdict.username = "me"; verdict.userID = 3; verdict.runID = original.id
        let draft = GitLabDraftNote(id: 11, authorID: 3, note: "Reviewed draft", discussionID: "thread",
            resolveDiscussion: true, position: .init(newPath: "Sources/Changed.swift", newLine: 12,
                oldPath: "Sources/Previous.swift", oldLine: 9))
        let outcome = AssistantJobCoordinator.Outcome(result: .init(status: .succeeded, summary: "Reviewed"), output: "")
        try await AssistantJobJournal.save(outcome, for: original, reviewVerdict: verdict, reviewDrafts: [draft])
        #expect(AssistantJobJournal.reviewVerdict(for: original) == verdict)
        #expect(AssistantJobJournal.reviewDrafts(for: original) == [draft])

        var rebound = original
        rebound.accountUserID = 3
        #expect(AssistantJobJournal.reviewVerdict(for: rebound) == verdict)
        rebound.accountUserID = 9
        #expect(AssistantJobJournal.reviewVerdict(for: rebound) == nil)
        #expect(AssistantJobJournal.reviewDrafts(for: rebound) == nil)

        var changed = original
        changed.expectedHeadSHA = String(repeating: "b", count: 40)
        #expect(AssistantJobJournal.reviewVerdict(for: changed) == nil)
        #expect(AssistantJobJournal.reviewVerdict(for: job(state: .succeeded)) == nil)
        let rewritten = ReviewVerdict(version: 1, host: verdict.host, projectID: 1, iid: 2,
            headSHA: verdict.headSHA, verdict: .objections, discussionFingerprint: verdict.discussionFingerprint,
            username: verdict.username, userID: verdict.userID, runID: verdict.runID)
        #expect(AssistantJobJournal.reviewVerdict(for: original) != rewritten)

        let path = AssistantJobJournal.checkpointURL(for: original.id)
        let envelopeObject = try JSONSerialization.jsonObject(with: Data(contentsOf: path))
        var envelope = try #require(envelopeObject as? [String: Any])
        let payloadObject = try JSONSerialization.jsonObject(with: Data(base64Encoded: envelope["payload"] as! String)!)
        var payload = try #require(payloadObject as? [String: Any])
        payload["reviewVerdict"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rewritten))
        envelope["payload"] = try JSONSerialization.data(withJSONObject: payload).base64EncodedString()
        try JSONSerialization.data(withJSONObject: envelope).write(to: path)
        #expect(AssistantJobJournal.reviewVerdict(for: original) == nil)
        #expect(AssistantJobJournal.reviewDrafts(for: original) == nil)
    }

    @Test func terminationWaitsForExecutorCleanupAndPersistsInterruption() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = job()
        settings.assistantHandoffs = [original]
        var started = false, cleanedUp = false
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            started = true
            defer { cleanedUp = true }
            try await Task.sleep(for: .seconds(20))
            throw CancellationError()
        })
        #expect(coordinator.schedule(original, settings: settings))
        for _ in 0..<100 where !started { try await Task.sleep(for: .milliseconds(5)) }
        coordinator.prepareForTermination(settings: settings)
        await coordinator.waitForTermination()
        #expect(cleanedUp && !coordinator.isWorking(on: original.key.work))
        #expect(SettingsManager(defaults: defaults).assistantHandoffs[0].execution?.state == .interrupted)
    }

    @Test func aPartialResultStaysInterruptedAndRetainsItsOutputForDeliberateRetry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let outputFolder = folder.appendingPathComponent("cli-output")
        try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        try Data("A commit was created before interruption".utf8).write(to: outputFolder.appendingPathComponent("stdout"))
        // A worker's raw final JSON is insufficient without the app's validated completion checkpoint.
        try Data(#"{"status":"succeeded","summary":"Unverified"}"#.utf8).write(to: folder.appendingPathComponent("result.json"))
        var original = job(state: .running)
        original.execution?.workingDirectory = folder.path
        let forged: [String: Any] = ["runID": original.id.uuidString,
            "key": try JSONSerialization.jsonObject(with: JSONEncoder().encode(original.key)),
            "result": ["status": "succeeded", "summary": "Forged worker completion"],
            "output": "forged", "finishedAt": Date().timeIntervalSinceReferenceDate]
        try JSONSerialization.data(withJSONObject: forged).write(to: folder.appendingPathComponent("completion.json"))
        let recovered = try #require(AssistantJobJournal.recover(original))
        #expect(recovered.state == .interrupted)
        #expect(recovered.output?.contains("commit was created") == true)
        let retryPrompt = AssistantAutomationRunner.retryTaskPrompt("Fix the assigned comment", previous: original)
        #expect(retryPrompt.contains(folder.path) && retryPrompt.contains("Re-fetch the current MR head"))
        #expect(retryPrompt.contains("Never repeat a delivered commit"))
        let repeated = AssistantAutomationRunner.retryTaskPrompt(retryPrompt, previous: original)
        #expect(repeated.components(separatedBy: "MergeTether retry context:").count == 2)
    }

    @Test(arguments: [false, true])
    func aConflictRetryUpdatesTheStoredOwnershipCheck(_ legacy: Bool) {
        var original = job(state: .blocked)
        original.workflow = nil
        original.taskIntent = legacy ? nil : .conflictResolution
        let check = "Re-fetch the MR and both branch heads first. Confirm the MR is still open and authored by @\(original.key.username)."
        let header = "Resolve the merge conflict in this GitLab merge request.\n\n\(check)"
        let task = header + "\n\n<gitlab-evidence>\n\(check)\n</gitlab-evidence>"
        original.taskPrompt = task

        let prompt = AssistantAutomationRunner.retryTaskPrompt(task, previous: original)

        #expect(prompt.components(separatedBy: check).count == 2)
        #expect(prompt.contains("authenticated account is @\(original.key.username)"))
        #expect(prompt.contains("<gitlab-evidence>\n\(check)\n</gitlab-evidence>"))
    }

    @Test(arguments: [
        "The pre-commit hook rejected three existing Checkstyle violations.",
        "Checkstyle rejected ten test methods inherited from main. The permitted one-time exception does not apply."
    ])
    func aSavedCheckstyleBlockOffersRecoveryOnlyForAStagedConflictResolution(_ blocker: String) throws {
        var original = job(state: .blocked)
        original.taskIntent = .conflictResolution
        original.expectedHeadSHA = String(repeating: "a", count: 40)
        original.taskPrompt = "Resolve the merge conflict in this GitLab merge request."
        original.mergeRequestURL = URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")
        original.execution?.workingDirectory = "/private/worker-run"
        original.execution?.summary = "The Checkstyle hook rejected the commit. The resolution remains staged."
        original.execution?.blocker = blocker

        let recovery = try #require(original.recoverySuggestion)
        #expect(recovery.action == .skipCheckstyleOnce)
        #expect(recovery.workerInstructions().contains("git commit --no-verify --no-edit"))
        #expect(recovery.workerInstructions().contains("either parent"))
        #expect(recovery.workerInstructions().contains("introduced or worsened"))

        var noStagedMerge = original
        noStagedMerge.execution?.summary = "The Checkstyle hook rejected the commit."
        #expect(noStagedMerge.recoverySuggestion == nil)

        var unrelated = original
        unrelated.taskIntent = .pipelineDiagnosis
        #expect(unrelated.recoverySuggestion == nil)
        var newViolations = original
        newViolations.execution?.blocker = "The pre-commit hook rejected new Checkstyle violations."
        #expect(newViolations.recoverySuggestion == nil)
        original.retryRecovery = recovery
        #expect(original.recoverySuggestion == nil)
    }

    @Test(arguments: [false, true])
    func conflictWorkersUseTheRequestsAgentContext(_ legacy: Bool) {
        var conflict = job()
        conflict.taskIntent = legacy ? nil : .conflictResolution
        conflict.taskPrompt = "Resolve the merge conflict in this GitLab merge request."

        #expect(conflict.usesAgentContext)

        conflict.taskIntent = .pipelineDiagnosis
        #expect(!conflict.usesAgentContext)
    }

    @Test func aMixedJobWaitingForAnOwnerCannotBeRerunThroughGenericRetryAfterRestart() async throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        var original = job(state: .running)
        original.workflow = .followUp
        original.taskPrompt = "Check comments"
        original.mergeRequestURL = URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")
        original.feedbackNoteIDs = [10, 20]
        let question = try #require(try BusinessDecisionFixture.note().manualDecision)
        let result = AssistantJobResult(status: .blocked, summary: "Checked the independent label.",
            businessDecisions: [.init(noteID: 10, decision: question)])
        try await AssistantJobJournal.save(.init(result: result, output: ""), for: original)
        original.execution = try #require(AssistantJobJournal.recover(original))
        settings.assistantHandoffs = [original]
        try #require(settings.save())
        let restored = SettingsManager(defaults: defaults)
        let queue = AssistantJobCoordinator(execute: { _, _ in
            Issue.record("A product choice must resume through its own checked note.")
            throw CancellationError()
        })
        // when + then
        await #expect(throws: AssistantJobExecutor.ExecutionError.disabledPermission) {
            try await AssistantAutomationRunner.retry(original.id, settings: restored, jobCoordinator: queue)
        }
        await queue.waitForTermination()
        #expect(restored.assistantHandoffs.count == 1)
    }

    @Test func authenticatedBlockedCompletionRestoresTheRecoverySuggestion() async throws {
        let original = job(state: .running)
        let suggestion = AssistantJobRecovery(kind: "manualSteps", title: "Restore Docker",
            plan: "Start the configured Docker runtime.", risk: "Restarting may interrupt active containers.")
        let result = AssistantJobResult(status: .blocked, summary: "Docker is stopped.", recovery: suggestion)

        try await AssistantJobJournal.save(.init(result: result, output: ""), for: original)

        #expect(AssistantJobJournal.recover(original)?.recovery == suggestion)
    }

    @Test(arguments: ["retryWithPlan", "manualSteps"], [false, true])
    func theSuggestedPlanIsGrantedOnlyToAnExplicitRecoveryRetry(_ kind: String, _ accepted: Bool) async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        var original = job(state: .blocked)
        original.taskPrompt = "Check the change"
        original.mergeRequestURL = URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")
        let blocker = "A release note is missing from the MR description."
        original.execution?.blocker = blocker
        original.execution?.recovery = .init(kind: kind, title: "Approve description update",
            plan: "Authorise the update, apply the prepared description and verify it.", risk: nil)
        settings.assistantHandoffs = [original]
        let suggestion = try #require(original.recoverySuggestion)
        var executions = 0
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            executions += 1
            return .init(result: .init(status: .blocked, summary: "The prerequisite is still missing.",
                blocker: blocker, recovery: suggestion), output: "")
        })
        defer { coordinator.prepareForTermination(settings: settings) }

        await #expect(throws: AssistantJobExecutor.ExecutionError.disabledPermission) {
            try await AssistantAutomationRunner.retry(original.id, settings: settings, jobCoordinator: coordinator,
                manual: false, recovery: suggestion)
        }
        let retry = try await AssistantAutomationRunner.retry(original.id, settings: settings, jobCoordinator: coordinator,
            recovery: accepted ? suggestion : nil)
        await coordinator.waitForTermination()

        #expect(retry.retryRecovery == (accepted ? suggestion : nil))
        #expect(retry.allowsPush == original.allowsPush && retry.key.access == original.key.access)
        #expect(executions == 1)
        #expect(AssistantAutomationRunner.selectableRecovery(for: original, in: settings.assistantHandoffs) == nil)
        let stopped = try #require(settings.assistantHandoffs.first { $0.id == retry.id })
        #expect(stopped.execution?.state == .blocked)
        #expect(AssistantAutomationRunner.selectableRecovery(for: stopped, in: settings.assistantHandoffs) == suggestion)
        if kind == "manualSteps", accepted {
            let instructions = try #require(retry.retryRecovery).workerInstructions(previousBlocker: blocker)
            #expect(instructions.contains("Read the live merge request description"))
            #expect(instructions.contains("Leave editing and saving the description to the user"))
        }
    }

    @Test func aFollowUpRetryReusesCommittedAndUncommittedChangesFromThePriorRun() {
        var original = job(state: .blocked)
        original.workflow = .followUp
        original.execution?.workingDirectory = "/private/worker-run"

        let prompt = AssistantAutomationRunner.retryTaskPrompt("Fix the assigned feedback", previous: original)

        #expect(prompt.contains("/private/worker-run"))
        #expect(prompt.contains("committed, staged, unstaged and untracked changes"))
        #expect(prompt.contains("reuse applicable changes in a fresh isolated worktree"))
        #expect(prompt.contains("Leave the previous worktree untouched"))
        #expect(prompt.contains("Re-fetch the current MR head"))
    }

    @Test func aHoldDiscoveredDuringPreflightReturnsTheJobToTheQueue() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let health = AssistantCLIHealthStore(defaults: defaults)
        let original = job()
        settings.assistantHandoffs = [original]
        var attempts = 0
        let coordinator = AssistantJobCoordinator(healthStore: health, execute: { _, _ in
            attempts += 1
            if attempts == 1 {
                health.record(.init(kind: .rateLimited), assistant: .codex,
                    executable: URL(fileURLWithPath: "/example/codex"), startedAt: Date())
                throw AssistantUsageRunner.AccessError.temporarilyUnavailable(.rateLimited)
            }
            return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
        })
        #expect(coordinator.schedule(original, settings: settings))
        for _ in 0..<100 where settings.assistantHandoffs[0].execution?.state != .queued || attempts == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(settings.assistantHandoffs[0].execution?.state == .queued)
        #expect(coordinator.isWorking(on: original.key.work))
        let hold = try #require(health.hold(for: .codex))
        health.clear(.codex, expectedID: hold.id)
        coordinator.resumePendingJobs()
        for _ in 0..<100 where coordinator.isRunning(original.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(attempts == 2 && settings.assistantHandoffs[0].execution?.state == .succeeded)
    }

    @Test func fourDifferentMRsStartInParallelWhileTheFifthWaits() async throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let jobs = (1...5).map { job(iid: $0) }
        settings.assistantHandoffs = jobs
        var started: Set<UUID> = []
        let coordinator = AssistantJobCoordinator(execute: { handoff, _ in
            started.insert(handoff.id)
            try await Task.sleep(for: .seconds(60))
            return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
        })
        defer { coordinator.prepareForTermination(settings: settings) }
        // when
        for value in jobs { #expect(coordinator.schedule(value, settings: settings)) }
        for _ in 0..<100 where started.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        // then
        #expect(started.count == 4)
        #expect(settings.assistantHandoffs.last?.execution?.state == .queued)
    }

    @Test(arguments: [AssistantJobExecution.State.blocked, .failed])
    func cleansUpAfterAnUnsuccessfulWorkerBeforeReleasingItsReservation(_ state: AssistantJobExecution.State) async throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let original = job()
        settings.assistantHandoffs = [original]
        var cleaned: [UUID] = []
        let coordinator = AssistantJobCoordinator(cleanupAfterCompletion: { finished, _ in
            #expect(finished.execution?.state == state)
            #expect(finished.execution?.finishedAt != nil)
            cleaned.append(finished.id)
        }, execute: { _, _ in
            if state == .failed { throw CocoaError(.fileReadUnknown) }
            return .init(result: .init(status: .blocked, summary: "Stopped"), output: "")
        })
        // when
        #expect(coordinator.schedule(original, settings: settings))
        await coordinator.waitForTermination()
        // then
        #expect(cleaned == [original.id])
        #expect(!coordinator.isWorking(on: original.key.work))
    }

    @Test func diskReservationsKeepAnotherJobQueuedUntilCapacityReturns() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        var first = job(iid: 1)
        first.estimatedRepositoryBytes = 800_000_000
        let firstID = first.id
        let second = job(iid: 2)
        settings.assistantHandoffs = [first, second]
        let health = AssistantCLIHealthStore(defaults: defaults)
        let (executionGate, finishExecution) = AsyncStream<Void>.makeStream()
        let (cleanupGate, finishCleanup) = AsyncStream<Void>.makeStream()
        var available: Int64 = 2_100_000_000
        var cleaning = false
        var started: [UUID] = []
        let coordinator = AssistantJobCoordinator(healthStore: health, availableDiskBytes: { available },
            cleanupAfterCompletion: { handoff, _ in
                if handoff.id == firstID {
                    cleaning = true
                    for await _ in cleanupGate { break }
                }
            }, execute: { handoff, _ in
                started.append(handoff.id)
                if handoff.id == firstID { for await _ in executionGate { break } }
                return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
            })
        defer {
            finishExecution.finish()
            finishCleanup.finish()
            coordinator.prepareForTermination(settings: settings)
        }

        #expect(coordinator.schedule(first, settings: settings))
        #expect(coordinator.schedule(second, settings: settings))
        for _ in 0..<100 where started.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(started == [firstID])
        #expect(settings.assistantHandoffs[1].execution?.state == .queued)
        #expect(settings.assistantHandoffs[1].execution?.diskAdmissionIssue?.cause == .insufficientCapacity)

        finishExecution.finish()
        for _ in 0..<100 where !cleaning { try await Task.sleep(for: .milliseconds(5)) }
        #expect(cleaning && coordinator.isWorking(on: first.key.work))
        available = 2_600_000_000
        coordinator.resumePendingJobs()
        try await Task.sleep(for: .milliseconds(15))
        #expect(started == [firstID])
        #expect(settings.assistantHandoffs[1].execution?.state == .queued)
        available = 1_000_000_000
        finishCleanup.finish()
        await coordinator.waitForTermination(timeout: .seconds(1))
        #expect(started == [firstID, second.id])
        #expect(settings.assistantHandoffs[1].execution?.state == .succeeded)
        #expect(settings.assistantHandoffs[1].execution?.diskAdmissionIssue == nil)
    }

    @Test(arguments: [nil as Int64?, 999_999_999])
    func diskAdmissionFailureReleasesPipelineAndRetryReservationsBeforeLaunching(_ initialBytes: Int64?) throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let detector = ExistingPipelineWorkDetector(directory: directory)
        var next = job()
        let prior = UUID()
        let attempt = AssistantAutomaticRetryAttempt(id: UUID(), rootID: prior, parentJobID: prior,
            target: .init(host: next.key.work.host, username: next.key.username,
                projectID: next.key.work.projectID, iid: next.key.work.iid),
            family: "pipeline", attempt: 1, reservedAt: .now)
        next.retryOf = prior
        next.automaticRetryIdentity = attempt.identity
        let reservation = try detector.registerRun(for: .init(host: next.key.work.host,
            projectID: next.key.work.projectID, mergeRequestIID: next.key.work.iid, pipelineID: 3))
        let claim = try #require(reservation)
        try detector.bindRun(next.id, to: claim)
        next.pipelineReservation = claim
        settings.assistantHandoffs = [next]
        settings.assistantAutomaticRetryAttempts = [attempt]
        var available = initialBytes
        let coordinator = AssistantJobCoordinator(healthStore: AssistantCLIHealthStore(defaults: defaults),
            availableDiskBytes: { available }, pipelineWorkDetector: detector, execute: { _, _ in
                Issue.record("Disk admission must stop the run before execution.")
                throw CancellationError()
            })

        #expect(coordinator.schedule(next, settings: settings))
        #expect(!coordinator.isWorking(on: next.key.work))
        #expect(!detector.hasActiveReservation(for: claim))
        let restored = SettingsManager(defaults: defaults)
        let execution = try #require(restored.assistantHandoffs.first?.execution)
        let issue = try #require(execution.prelaunchDiskFailure)
        #expect(issue.cause == (initialBytes == nil ? .capacityUnavailable : .insufficientCapacity))
        #expect(issue.requiredBytes == 1_000_000_000)
        #expect(execution.attentionExplanation == String(localized: issue.errorTitle))
        #expect(restored.assistantAutomaticRetryAttempts.first?.diskDeferred == true)
        #expect(restored.assistantAutomaticRetryAttempts.first?.replacementJobID == next.id)
        #expect(!coordinator.canRetryAfterDiskFailure(execution))
        available = issue.requiredBytes
        #expect(coordinator.canRetryAfterDiskFailure(execution))
    }

    @Test func repositoryStatisticsAreCachedPerSourceProjectAndAccount() async throws {
        let (_, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let coordinator = AssistantJobCoordinator(healthStore: AssistantCLIHealthStore(defaults: defaults))
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let account = GitLabAccountIdentity(host: "gitlab.example.test", username: "me")
        let glab = gitlab.service(host: account.host, username: account.username)
        gitlab.handler = { request in
            switch request.endpoint {
            case "/projects/5?statistics=true":
                return InMemoryGitLab.output(#"{"id":5,"statistics":{"repository_size":850000000,"storage_size":9000000000}}"#)
            case "/projects/6?statistics=true":
                return InMemoryGitLab.output(#"{"id":6,"name":"Statistics unavailable"}"#)
            default: return try gitlab.unexpected(request)
            }
        }

        #expect(await coordinator.repositorySize(projectID: 5, account: account, glab: glab) == 850_000_000)
        #expect(await coordinator.repositorySize(projectID: 5, account: account, glab: glab) == 850_000_000)
        #expect(await coordinator.repositorySize(projectID: 6, account: account, glab: glab) == nil)
        #expect(await coordinator.repositorySize(projectID: 6, account: account, glab: glab) == nil)
        #expect(gitlab.requests.map(\.endpoint) == ["/projects/5?statistics=true", "/projects/6?statistics=true"])
        let other = GitLabAccountIdentity(host: account.host, username: "other")
        let otherGlab = gitlab.service(host: other.host, username: other.username)
        #expect(await coordinator.repositorySize(projectID: 5, account: other, glab: otherGlab) == 850_000_000)
        #expect(gitlab.requests.count == 3)
    }

    private func fixture() throws -> (SettingsManager, String, UserDefaults) {
        let name = "AssistantJobCoordinatorTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        return (settings, name, defaults)
    }

    private func job(state: AssistantJobExecution.State? = .queued, iid: Int = 2,
                     assistant: AutomationAssistant = .codex) -> AssistantAutomationRunner.Handoff {
        .init(id: UUID(), key: .init(assistant: assistant,
                                    work: .init(host: "gitlab.example.org", projectID: 1, iid: iid),
                                    username: "me", workspace: "", access: .gitLabRead),
              title: "Review !2", prompt: "Review", createdAt: Date(), allowsPush: false,
              execution: state.map { .init(state: $0) })
    }

    @Test func aReadOnlyCheckCannotFreeDiskForAnotherWorkersCheckout() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let worker = job(iid: 4)
        settings.assistantHandoffs = [worker]
        let coordinator = AssistantJobCoordinator(availableDiskBytes: { 0 })
        try await coordinator.withVerificationSlot(on: job(iid: 5).key.work, settings: settings) {
            try #require(coordinator.schedule(worker, settings: settings))
            #expect(settings.assistantHandoffs.first?.execution?.prelaunchDiskFailure?.cause == .insufficientCapacity)
            #expect(!coordinator.isWorking(on: worker.key.work))
        }
    }

    @Test func verificationSharesTheWorkerQueueAndDoesNotNeedAWorktree() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = job(iid: 1), sameMR = job(iid: 2), last = job(iid: 3)
        settings.assistantHandoffs = [first, sameMR, last]
        let barrier = InMemoryGitLab()
        defer { barrier.close() }
        var order: [Int] = []
        let coordinator = AssistantJobCoordinator(maximumConcurrentJobs: 1,
            availableDiskBytes: { 1_000_000_000 }, execute: { job, _ in
                order.append(job.key.work.iid)
                if job.id == first.id { try await barrier.waitFor("first-done") }
                return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
            })
        try #require(coordinator.schedule(first, settings: settings))
        let check = Task {
            try await coordinator.withVerificationSlot(on: sameMR.key.work, settings: settings) {
                order.append(2)
                try await barrier.waitFor("check-done")
                return "verified"
            }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while (!coordinator.isWorking(on: sameMR.key.work) || order.isEmpty), ContinuousClock.now < deadline { await Task.yield() }
        try #require(coordinator.isWorking(on: sameMR.key.work))
        #expect(!coordinator.schedule(sameMR, settings: settings))
        try #require(coordinator.schedule(last, settings: settings))
        #expect(order == [1])
        barrier.write("first-done")
        while order.count < 2, ContinuousClock.now < deadline { await Task.yield() }
        #expect(order == [1, 2])
        #expect(coordinator.isWorking(on: sameMR.key.work))
        #expect(!coordinator.schedule(sameMR, settings: settings))
        barrier.write("check-done")
        #expect(try await check.value == "verified")
        await coordinator.waitForTermination()
        #expect(order == [1, 2, 3])
        #expect(!coordinator.isWorking(on: sameMR.key.work))
        #expect(settings.assistantHandoffs.count == 3)
        #expect(settings.assistantHandoffs.last?.execution?.state == .succeeded)
    }

    @Test(arguments: ["cancel", "withdraw", "terminate", "policy", "resume"])
    func aHeldVerificationReleasesItsReservationWhenCancelledOrResumed(_ scenario: String) async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let health = AssistantCLIHealthStore(defaults: defaults)
        health.record(.init(kind: .rateLimited), assistant: .codex,
            executable: URL(fileURLWithPath: "/example/codex"), startedAt: Date())
        let hold = try #require(health.hold(for: .codex))
        let work = job().key.work
        let coordinator = AssistantJobCoordinator(healthStore: health, availableDiskBytes: { 0 })
        var executions = 0
        let check = Task {
            try await coordinator.withVerificationSlot(on: work, settings: settings) {
                executions += 1
            }
        }
        let deadline = ContinuousClock.now + .seconds(3)
        while !coordinator.isWorking(on: work), ContinuousClock.now < deadline { await Task.yield() }
        try #require(coordinator.isWorking(on: work))
        #expect(executions == 0)
        switch scenario {
        case "cancel": check.cancel()
        case "withdraw": coordinator.cancelQueuedVerification(on: work)
        case "terminate": coordinator.prepareForTermination(settings: settings)
        case "policy":
            settings.automation.selectedAssistant = .claude
            coordinator.resumePendingJobs()
        default:
            try #require(health.clear(.codex, expectedID: hold.id))
            coordinator.resumePendingJobs()
        }
        if scenario == "resume" {
            try await check.value
            #expect(executions == 1)
        } else {
            await #expect(throws: CancellationError.self) { try await check.value }
            #expect(executions == 0)
        }
        #expect(!coordinator.isWorking(on: work))
        #expect(settings.assistantHandoffs.isEmpty)
    }

    @Test func aProviderHoldPausesItsQueueWithoutBlockingTheOtherProvider() async throws {
        // given
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let health = AssistantCLIHealthStore(defaults: defaults)
        health.record(.init(kind: .rateLimited), assistant: .codex,
            executable: URL(fileURLWithPath: "/example/codex"), startedAt: Date())
        let hold = try #require(health.hold(for: .codex))
        let codex = job(iid: 1), claude = job(iid: 2, assistant: .claude)
        settings.assistantHandoffs = [codex, claude]
        var executed: [UUID] = []
        let coordinator = AssistantJobCoordinator(maximumConcurrentJobs: 1, healthStore: health, execute: { handoff, _ in
            executed.append(handoff.id)
            return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
        })
        // when
        #expect(coordinator.schedule(codex, settings: settings))
        #expect(coordinator.schedule(claude, settings: settings))
        for _ in 0..<100 where coordinator.isRunning(claude.id) { try await Task.sleep(for: .milliseconds(5)) }
        // then
        #expect(executed == [claude.id])
        #expect(settings.assistantHandoffs[0].execution?.state == .queued)
        let released = health.clear(.codex, expectedID: hold.id)
        #expect(released)
        coordinator.resumePendingJobs()
        for _ in 0..<100 where coordinator.isRunning(codex.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(Set(executed) == [codex.id, claude.id])
    }

    @Test func confirmedRecoveryFromAPersistedTextResetStartsOnlyEligibleQueuedWork() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let saved = AssistantCLIHealthStore(defaults: defaults)
        let cli = URL(fileURLWithPath: "/example/codex")
        saved.record(.init(kind: .rateLimited, resetHint: "Jan 1st, 2020 12:00 PM"), assistant: .codex,
            executable: cli, startedAt: Date(timeIntervalSince1970: 1_577_000_000))
        let health = AssistantCLIHealthStore(defaults: defaults)
        let queued = job(iid: 1)
        var stopped = job(state: .cancelled, iid: 2)
        stopped.execution?.cancellationOrigin = .user
        settings.assistantHandoffs = [queued, stopped]
        var started: [UUID] = []
        let coordinator = AssistantJobCoordinator(healthStore: health, execute: { handoff, _ in
            started.append(handoff.id)
            return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
        })
        let recovery = AssistantCLILimitRecovery(health: health, check: { assistant, executable in
            #expect(assistant == .codex && executable == cli)
            #expect(started.isEmpty)
            return .available
        }, onRecovered: { _ in })
        defer { recovery.stop() }
        #expect(coordinator.schedule(queued, settings: settings))
        #expect(started.isEmpty)
        recovery.start()
        for _ in 0..<100 where coordinator.isRunning(queued.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(started == [queued.id])
        #expect(health.hold(for: .codex) == nil)
        #expect(settings.assistantHandoffs[1].execution?.cancellationOrigin == .user)
    }

    @Test func retiredReminderCannotBeRetriedIntoAnotherExecutableJob() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        var reminder = job(state: .cancelled)
        reminder.workflow = .draftReply
        reminder.taskPrompt = "Prepare a reminder."
        reminder.mergeRequestURL = URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2")!
        settings.assistantHandoffs = [reminder]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            Issue.record("A retired reminder must never execute")
            return .init(result: .init(status: .succeeded, summary: "Unexpected execution"), output: "")
        })
        defer { coordinator.prepareForTermination(settings: settings) }
        do {
            _ = try await AssistantAutomationRunner.retry(reminder.id, settings: settings, jobCoordinator: coordinator)
            Issue.record("A retired reminder must not produce a retry")
        } catch {
            #expect(error as? AssistantJobExecutor.ExecutionError == .disabledPermission)
        }
        #expect(settings.assistantHandoffs.count == 1)
    }

    @Test func retryReportsItsOwnOutcomeRegardlessOfTheSharedActionError() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        settings.glabPath = URL(fileURLWithPath: "/usr/bin/false")
        let unretryable = job(state: nil)
        settings.assistantHandoffs = [unretryable]
        let glab = GlabService()
        let monitor = TodoMonitorService(settings: settings, glab: glab)
        defer { monitor.stopTimer() }
        glab.resolvedHost = "gitlab.example.org"
        glab.currentUsername = "me"
        try #require(monitor.assistantHandoffs.map(\.id) == [unretryable.id])

        // Another action's failure must not decide this request's result, and vice versa.
        monitor.assistantJobActionError = "Synthetic concurrent failure"
        #expect(await monitor.retryAssistantJob(UUID()) == .unavailable)
        #expect(monitor.assistantJobActionError == "Synthetic concurrent failure")

        #expect(await monitor.retryAssistantJob(unretryable.id) == .failed)
        monitor.assistantJobActionError = nil
        #expect(settings.assistantHandoffs.map(\.id) == [unretryable.id])
    }

    @Test func retryOfExistingCLIRunUsesAnUnprefixedTitle() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let context = job(state: .failed).key
        let url = try #require(URL(string: "https://gitlab.example.org/g/p/-/merge_requests/2"))
        let previous = AssistantAutomationRunner.Handoff(id: UUID(), key: context,
            title: "[MT] Review !2", prompt: "Review", createdAt: Date(), allowsPush: false,
            execution: .init(state: .failed), taskPrompt: "Review", mergeRequestURL: url)
        settings.assistantHandoffs = [previous]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .succeeded, summary: "Done"), output: "")
        })
        defer { coordinator.prepareForTermination(settings: settings) }

        let retry = try await AssistantAutomationRunner.retry(previous.id, settings: settings, jobCoordinator: coordinator)

        #expect(retry.title == "Review !2")
        #expect(retry.prompt.hasPrefix("\(url.absoluteString)\n\nReview !2\n\n"))
        #expect(retry.retryOf == previous.id)
        #expect(settings.assistantHandoffs.first?.title == previous.title)
    }

    @Test func interruptedRecoveryPreservesCLIRunHistory() throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        settings.assistantHandoffs = [job(state: .running), job(state: nil), job(state: .succeeded)]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in Issue.record("Must not replay"); throw CancellationError() })
        coordinator.synchronizeInterruptedRuns(settings: settings)
        #expect(settings.assistantHandoffs[0].execution?.state == .interrupted)
        #expect(settings.assistantHandoffs[1].execution == nil)
        #expect(settings.assistantHandoffs[2].execution?.state == .succeeded)
        let restored = SettingsManager(defaults: defaults)
        #expect(restored.assistantHandoffs.compactMap { $0.execution?.state } == [.interrupted, .succeeded])
        #expect(restored.assistantHandoffs.count == 2)
    }

    @Test func excludesDuplicateMergeRequestAndPreservesRunningJobDuringRecovery() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = job(), duplicate = job()
        settings.assistantHandoffs = [first, duplicate]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            try await Task.sleep(for: .seconds(60))
            return .init(result: .init(status: .succeeded, summary: "Done"), output: "Done")
        })
        #expect(coordinator.schedule(first, settings: settings))
        #expect(!coordinator.schedule(duplicate, settings: settings))
        coordinator.synchronizeInterruptedRuns(settings: settings)
        #expect(settings.assistantHandoffs[0].execution?.state == .queued)
        #expect(settings.assistantHandoffs[1].execution?.state == .interrupted)
        coordinator.cancel(first.id)
        for _ in 0..<100 where coordinator.isRunning(first.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(settings.assistantHandoffs[0].execution?.state == .cancelled)
        #expect(!coordinator.isWorking(on: first.key.work))
    }

    @Test func persistsBlockedResultWithoutAcknowledgingFeedback() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let pending = job()
        settings.assistantHandoffs = [pending]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .blocked, summary: "Missing evidence", blocker: "The test runner cannot start."), output: "Diagnostic")
        })
        var callbackState: AssistantJobExecution.State?
        coordinator.onFinished = { callbackState = $0.execution?.state }
        #expect(coordinator.schedule(pending, settings: settings))
        for _ in 0..<100 where coordinator.isRunning(pending.id) { try await Task.sleep(for: .milliseconds(5)) }
        let result = try #require(settings.assistantHandoffs.first)
        #expect(result.execution?.state == .blocked)
        #expect(result.execution?.summary == "Missing evidence")
        #expect(result.execution?.blocker == "The test runner cannot start.")
        #expect(result.execution?.output == "Diagnostic")
        #expect(result.deliveredFeedbackTodos.isEmpty)
        #expect(callbackState == .blocked)
        #expect(SettingsManager(defaults: defaults).assistantHandoffs.first?.execution?.state == .blocked)
    }

    @Test func failedCLIResultKeepsRedactedPartialOutputForInspection() async throws {
        struct Failure: Error {}
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let pending = job()
        settings.assistantHandoffs = [pending]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            throw AssistantJobFailure(error: Failure(), output: .init(
                stdout: Data("Draft 12 saved, then verification failed".utf8), stderr: "Missing proof", exitCode: 1))
        })
        #expect(coordinator.schedule(pending, settings: settings))
        for _ in 0..<100 where coordinator.isRunning(pending.id) { try await Task.sleep(for: .milliseconds(5)) }
        let execution = try #require(settings.assistantHandoffs.first?.execution)
        #expect(execution.state == .failed)
        #expect(execution.output?.contains("Draft 12 saved") == true)
        #expect(execution.output?.contains("Missing proof") == true)
        #expect(settings.assistantHandoffs.first?.deliveredFeedbackTodos.isEmpty == true)
    }

    @Test func permissionFailurePersistsAReadableMessageAcrossRestart() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let pending = job()
        settings.assistantHandoffs = [pending]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            throw AssistantJobExecutor.ExecutionError.disabledPermission
        })
        #expect(coordinator.schedule(pending, settings: settings))
        await coordinator.waitForTermination()
        let execution = try #require(SettingsManager(defaults: defaults).assistantHandoffs.first?.execution)
        #expect(execution.state == .failed)
        #expect(execution.error == "This task is blocked by the current automation settings. Check Settings → Automation and this MR’s automation rules before trying again.")
    }

    @Test func thrownExecutorFailureIsPersistedAsFailure() async throws {
        struct Failure: Error {}
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let pending = job()
        settings.assistantHandoffs = [pending]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in throw Failure() })
        #expect(coordinator.schedule(pending, settings: settings))
        for _ in 0..<100 where coordinator.isRunning(pending.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(settings.assistantHandoffs.first?.execution?.state == .failed)
        #expect(settings.assistantHandoffs.first?.execution?.error != nil)
    }
    @Test func concurrencyLimitKeepsExcessJobsQueuedAndAllowsCancellingThem() async throws {
        let (settings, name, defaults) = try fixture()
        defer { defaults.removePersistentDomain(forName: name) }
        let first = job(iid: 1), second = job(iid: 2)
        settings.assistantHandoffs = [first, second]
        var executed: [UUID] = []
        let coordinator = AssistantJobCoordinator(maximumConcurrentJobs: 1, execute: { handoff, _ in
            executed.append(handoff.id)
            try await Task.sleep(for: .seconds(60))
            return .init(result: .init(status: .succeeded, summary: "Done"), output: "")
        })
        #expect(coordinator.schedule(first, settings: settings))
        #expect(coordinator.schedule(second, settings: settings))
        for _ in 0..<100 where executed.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(executed == [first.id])
        #expect(settings.assistantHandoffs[1].execution?.state == .queued)
        coordinator.synchronizeInterruptedRuns(settings: settings)
        #expect(settings.assistantHandoffs[1].execution?.state == .queued)
        coordinator.cancel(second.id)
        #expect(settings.assistantHandoffs[1].execution?.state == .cancelled)
        #expect(!coordinator.isWorking(on: second.key.work))
        coordinator.cancel(first.id)
        for _ in 0..<100 where coordinator.isRunning(first.id) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(executed == [first.id])
    }

}
