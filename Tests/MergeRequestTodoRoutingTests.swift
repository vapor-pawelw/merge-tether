import Foundation
import Testing
@testable import MergeTether

@MainActor
@Suite struct MergeRequestTodoRoutingTests {
    @Test(arguments: ["held", "mixed", "paused"])
    func aRoutedFollowUpKeepsTheQuestionOutOfItsWorkerAndReceipts(_ scenario: String) async throws {
        // given
        let f = try fixture(owned: true); defer { f.cleanup() }
        try #require(f.settings.bindAuthenticatedAccount(.init(host: target.host, username: "me", userID: 1)))
        try completedFollowUp(f, withReply: false)
        let request = try #require(f.settings.mrActionIntents.first?.request)
        let extra = #",{"id":"label","notes":[{"id":44,"author":{"id":2,"username":"other"},"system":false,"resolvable":true,"resolved":false,"body":"Fix a label."}]}]"#
        try (String(f.gitlab.text("discussions").dropLast()) + extra).store(in: f.gitlab, as: "discussions")
        let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        _ = try f.settings.reconcileBusinessDecisions(.init(notes: [try BusinessDecisionFixture.note(42)]),
            for: target, request: request, discussions: threads)
        let held = todo(1, action: .mentioned, linked: true)
        let independent = todo(2, action: .mentioned, suffix: "#note_44")
        var intent = try #require(f.settings.mrActionIntents.first)
        intent.state = .pending
        intent.sourceTodo = held
        intent.sourceEvents = [held.feedbackIdentity]
        if scenario != "held" {
            intent.noteIDs.insert(44)
            intent.sourceEvents.append(independent.feedbackIdentity)
        }
        intent.todoIDs = Set(intent.sourceEvents.map(\.id))
        if scenario == "paused" {
            f.settings.assistantHandoffs[0].execution = .init(state: .blocked, businessDecisionNoteIDs: [42])
            f.settings.assistantHandoffs[0].feedbackNoteIDs = [42, 44]
            intent.state = .failed
        } else {
            intent.jobID = nil
            f.settings.assistantHandoffs = []
        }
        f.settings.mrActionIntents = [intent]
        var launches: [MRTodoIntent] = []
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { scoped, _ in
            launches.append(scoped)
            return UUID()
        })
        // when
        await router.run(intent.id, manual: true)
        // then
        if scenario == "mixed" {
            let scoped = try #require(launches.first)
            #expect(scoped.noteIDs == [44])
            #expect(scoped.sourceEvents == [independent.feedbackIdentity])
            #expect(scoped.todoIDs == [2])
            #expect(scoped.sourceTodo == nil)
        } else {
            #expect(launches.isEmpty)
        }
        #expect(f.settings.mrActionIntents.first?.state != .completed)
        #expect(f.settings.pendingBusinessNotes(for: target) == [42])
        #expect(f.gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test func reviewStartConfirmationHoldsAutomaticDeliveryUntilManualStart() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.applyPreset(.trusted, for: .codex)
        #expect(!f.settings.automation.requireReviewStartConfirmation)
        f.settings.automation.requireReviewStartConfirmation = true
        #expect(f.settings.save())
        #expect(SettingsManager(defaults: f.defaults).automation.requireReviewStartConfirmation)

        var launches: [Bool] = []
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, manual in
            launches.append(manual)
            return UUID()
        })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [])
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.state == .pending && launches.isEmpty)

        await router.run(intent.id, manual: true) { $0.sha == intent.headSHA }

        #expect(launches == [true])
        #expect(f.settings.mrActionIntents.first?.state == .running)
    }

    @Test func manualReviewIntentWaitsForConfirmationOfTheLiveRequest() async throws {
        let f = try fixture(); defer { f.cleanup() }
        var launched: UUID?
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            launched = intent.id
            return UUID()
        })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target], automatically: false)
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.kind == .review)

        var checked: GitLabMergeRequest?
        await router.run(intent.id, manual: true) { request in
            checked = request
            return false
        }
        #expect(checked?.sha == intent.request.sha)
        #expect(launched == nil && f.settings.mrActionIntents.first?.state == .pending)

        await router.run(intent.id, manual: true) { $0.semanticContextFingerprint == checked?.semanticContextFingerprint }
        #expect(launched == intent.id)
        #expect(f.settings.mrActionIntents.first?.state == .running)
    }

    @Test(arguments: [AutomationPackageDecision.undecided, .disabled])
    func missingConsentKeepsAutomaticRoutingUnreadWhileManualAcceptanceRemainsAvailable(_ decision: AutomationPackageDecision) async throws {
        // given
        let f = try fixture(consent: decision); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1
            return UUID()
        })
        let event = todo()

        // when
        let automatic = await router.process([event], host: target.host, username: target.username, managed: [target])

        // then
        #expect(automatic.isEmpty && f.settings.mrActionIntents.isEmpty)
        #expect(f.settings.routedMRTodoReceipts.isEmpty && !f.gitlab.has("acks") && launches == 0)
        let manual = await router.process([event], host: target.host, username: target.username, managed: [target], automatically: false)
        #expect(manual == [event.id])
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.state == .pending && launches == 0)
        await router.run(intent.id, manual: true)
        #expect(launches == 1 && f.settings.automation.packageDecision == decision)
    }

    @Test(arguments: ["ignoredOnly", "sameNoteRemaining", "restored"])
    func unboundFollowUpCanUseOnlyACurrentExactConcernDecision(_ scenario: String) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f, withReply: false)
        f.settings.mrActionIntents[0].jobID = nil
        f.settings.mrActionIntents[0].state = .pending
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self,
            from: f.gitlab.data("discussions"))
        let note = try #require(discussions.first?.notes.first)
        let decision = IgnoredFeedbackSuggestion(id: UUID(), target: target, sourceNoteID: note.id!, sourceAuthorID: note.author!.id,
            sourceBody: note.body!, sourceRevision: UserAttentionSnapshot.digest("\(note.author!.id)\n" + note.body!),
            concernSummary: "Decline this specific assumption.", concernReason: "All other comment obligations remain.", createdAt: Date())
        if scenario != "restored" {
            f.settings.feedbackSuggestionDecisions = try JSONDecoder().decode(FeedbackSuggestionDecisions.self,
                from: JSONEncoder().encode(["decisions": [decision]]))
        }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42,
            state: scenario == "sameNoteRemaining" ? .blocking : .ignoredByUser,
            reason: scenario == "sameNoteRemaining" ? "Another obligation in the same note remains." : "Only the declined precise concern remained.",
            ignoredDecisionIDs: [decision.id])]) }

        await router.refreshCompletionEvidence(host: target.host, username: target.username)

        #expect((f.settings.mrActionIntents[0].state == .completed) == (scenario == "ignoredOnly"))
        #expect(f.settings.assistantHandoffs[0].execution?.state == .succeeded)
        #expect(!f.gitlab.has("acks"))
    }

    @Test(arguments: ["exact", "missingCallback", "missingProof", "wrongRun", "changedBlocker", "changedBlockerDuringRead", "changedContext", "changedHead", "changedDiscussion", "unverifiedTool"])
    func blockedIntentCompletionRequiresTheExactFreshRunProof(_ scenario: String) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.assistantHandoffs[0].execution = .init(state: .blocked, finishedAt: Date(),
            summary: "The assigned correction and published explanation are complete.",
            blocker: scenario == "unverifiedTool" ? "A required current verification tool is unavailable." : "Confirm a dependency before a later deployment.")
        f.settings.mrActionIntents[0].state = .failed
        let job = try #require(f.settings.assistantHandoffs.first)
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("mr"))
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: f.gitlab.data("discussions"))
        var proof = AuthorFeedbackStatus(head: request.sha!, fingerprint: ReviewVerdict.fingerprint(discussions)!,
            semanticContextFingerprint: request.semanticContextFingerprint, phase: .complete, addressedNoteIDs: [42])
        if !["missingProof", "unverifiedTool"].contains(scenario) {
            proof.reconciledFollowUpJobIDs = [scenario == "wrongRun" ? UUID() : job.id]
            let context = try #require(AuthorFeedbackStatus.blockedContext(for: job))
            proof.reconciledBlockedContexts[job.id] = context
        }
        if scenario == "changedBlocker" { f.settings.assistantHandoffs[0].execution?.blocker = "A newly failed required verification step." }
        if scenario == "changedContext" || scenario == "changedHead" {
            let file = f.root.appending(path: "mr")
            let value = f.gitlab.text(file.lastPathComponent)
            try value.replacingOccurrences(of: scenario == "changedHead" ? request.sha! : "Example MR",
                with: scenario == "changedHead" ? String(repeating: "b", count: 40) : "Changed requirement")
                .store(in: f.gitlab, as: file.lastPathComponent)
        }
        if scenario == "changedDiscussion" {
            let file = f.root.appending(path: "discussions")
            try f.gitlab.text(file.lastPathComponent).replacingOccurrences(of: "Please fix this.", with: "Please also correct another case.")
                .store(in: f.gitlab, as: file.lastPathComponent)
        }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        router.followUpAssessment = { _, _ in
            if scenario == "changedBlockerDuringRead" {
                f.settings.assistantHandoffs[0].execution?.blocker = "A newly failed required verification step."
            }
            return .init(notes: [.init(noteID: 42, state: .addressed, reason: "Current correction and published reply verified.")])
        }
        if scenario != "missingCallback" {
            router.blockedFollowUpCompletionProof = { checkedJob, live, liveDiscussions in
                proof.reconciles(checkedJob, request: live, discussionFingerprint: ReviewVerdict.fingerprint(liveDiscussions))
            }
        }

        await router.refreshCompletionEvidence(host: target.host, username: target.username)

        #expect((f.settings.mrActionIntents[0].state == .completed) == (scenario == "exact"))
        #expect(f.settings.assistantHandoffs[0].execution?.state == .blocked)
        #expect(!f.gitlab.has("acks"))
    }

    @Test(arguments: [false, true], [false, true])
    func trackedDraftStartsItsConfiguredWorkOnlyAfterExplicitOptIn(owned: Bool, forceOff: Bool) async throws {
        let f = try fixture(owned: owned); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        f.settings.automation.authorFeedback.isEnabled = true
        let file = f.root.appending(path: "mr")
        let ready = f.gitlab.text(file.lastPathComponent)
        try ready.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#)
            .store(in: f.gitlab, as: file.lastPathComponent)
        if owned {
            try #"[{"id":"feedback","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"resolvable":true,"resolved":false,"body":"Please fix this behavior."}]}]"#
                .store(in: f.gitlab, as: "discussions")
        }
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, manual in
            launches += 1
            #expect(!manual && intent.request.draft == true)
            #expect(intent.kind == (owned ? .followUp : .review))
            return UUID()
        })
        let event = todo(action: owned ? .reviewSubmitted : .reviewRequested)
        #expect(await router.process([event], host: target.host, username: target.username, managed: []) == [event.id])
        #expect(launches == 0 && f.settings.mrActionIntents.first?.state == .pending)

        f.settings.automation.scope.setEnabled(true, for: target, isDraft: true)
        if forceOff { f.settings.automation.scope.setEnabled(false, for: target, isDraft: true) }
        _ = await router.process([], host: target.host, username: target.username, managed: [target])

        #expect(launches == (forceOff ? 0 : 1))
        #expect(f.settings.mrActionIntents.first?.state == (forceOff ? .pending : .running))
        let current = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data(file.lastPathComponent))
        #expect(current.draft == true)
    }

    private final class Readiness { var ready = false }
    private enum LaunchFailure: Error { case rejected }
    @MainActor private final class ProbeGate {
        var entered = false
        private var released = false
        var continuation: CheckedContinuation<Bool, Never>?
        func wait() async -> Bool {
            entered = true
            if released { return false }
            return await withCheckedContinuation { continuation = $0 }
        }
        func release() { released = true; continuation?.resume(returning: false); continuation = nil }
    }

    @MainActor private struct Fixture {
        let settings: SettingsManager
        let defaults: UserDefaults
        let suite: String
        let root: URL
        let glab: GlabService
        let gitlab: InMemoryGitLab
        func cleanup() { gitlab.close(); defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
    }

    private func fixture(owned: Bool = false, acknowledgementFails: Bool = false,
                         consent: AutomationPackageDecision = .enabled) throws -> Fixture {
        let suite = "MRTodoRoutingTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = consent
        let root = FileManager.default.temporaryDirectory.appending(path: "MRTodoRoutingTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let gitlab = InMemoryGitLab()
        gitlab.handler = { request in
            if request.arguments[1] == "--method" {
                gitlab.append("acks", request.arguments[3] + "\n")
                return gitlab.has("fail-ack") ? InMemoryGitLab.output(code: 1) : InMemoryGitLab.output("{}")
            }
            switch request.endpoint {
            case "/user": return InMemoryGitLab.output(#"{"id":1,"username":"me"}"#)
            case let path where path.contains("/discussions"): return try gitlab.response("discussions")
            case let path where path.contains("/draft_notes"): return try gitlab.response("drafts")
            case let path where path.hasPrefix("/projects/7/pipelines/"):
                let object = try #require(JSONSerialization.jsonObject(with: gitlab.data("mr")) as? [String: Any])
                var pipeline = try #require(object["head_pipeline"] as? [String: Any])
                if pipeline["project_id"] == nil { pipeline["project_id"] = 7 }
                if pipeline["ref"] == nil { pipeline["ref"] = "feature" }
                return .init(stdout: try JSONSerialization.data(withJSONObject: pipeline), stderr: "", exitCode: 0)
            case "/projects/7/repository/branches/feature":
                let object = try #require(JSONSerialization.jsonObject(with: gitlab.data("mr")) as? [String: Any])
                return .init(stdout: try JSONSerialization.data(withJSONObject: ["commit": ["id": object["sha"]!]]), stderr: "", exitCode: 0)
            case let path where path.hasSuffix("/merge_requests/11"):
                try await gitlab.pause(ifPresent: "pause-mr", entered: "mr-entered", until: "release-mr")
                return try gitlab.response("mr")
            default: return try gitlab.unexpected(request)
            }
        }
        let author = owned ? "me" : "other"
        let id = owned ? 1 : 2
        let request = """
        {"project_id":7,"iid":11,"author":{"id":\(id),"username":"\(author)","name":"Example"},
         "title":"Example MR","web_url":"https://gitlab.example.test/team/repo/-/merge_requests/11",
         "state":"opened","sha":"\(String(repeating: "a", count: 40))","source_project_id":7,"target_project_id":7,
         "source_branch":"feature","target_branch":"main","draft":false,"labels":[],"has_conflicts":false}
        """
        try request.store(in: gitlab, as: "mr")
        try "[]".store(in: gitlab, as: "discussions")
        try "[]".store(in: gitlab, as: "drafts")
        if acknowledgementFails { try Data().store(in: gitlab, as: "fail-ack") }
        let glab = gitlab.service(host: "gitlab.example.test", username: "me")
        return .init(settings: settings, defaults: defaults, suite: suite, root: root, glab: glab, gitlab: gitlab)
    }

    private var target: MRAutomationScope.Target { .init(host: "gitlab.example.test", username: "me", projectID: 7, iid: 11) }

    private func assignmentFixture(baseline: Bool = false) throws -> Fixture {
        let f = try fixture()
        f.settings.automation.applyPreset(.trusted, for: .codex)
        let service = f.gitlab
        let original = try #require(service.handler)
        service.handler = { call in
            if call.endpoint.contains("/reviewers") { return try service.response("reviewers") }
            if call.endpoint.hasSuffix("/approvals") { return try service.response("approvals") }
            return try await original(call)
        }
        service.write("reviewers", #"[{"user":{"id":1,"username":"me"},"state":"unreviewed"}]"#)
        service.write("approvals", #"{"approved_by":[],"approvals_required":1,"approvals_left":1}"#)
        service.write("mr", service.text("mr").replacingOccurrences(of: #""draft":false"#,
            with: #""draft":false,"reviewers":[{"id":1,"username":"me","name":"Me"}]"#))
        let mr = try JSONDecoder().decode(GitLabMergeRequest.self, from: service.data("mr"))
        if !baseline {
            f.settings.reviewAssignments.observe([], host: target.host, username: target.username, at: .now)
        }
        f.settings.reviewAssignments.observe([mr], host: target.host, username: target.username, at: .now)
        #expect(f.settings.save())
        return f
    }

    @Test(arguments: [false, true])
    func newReviewerAssignmentStartsOnceEvenWithoutATodoAndAfterMarkingSeen(_ seen: Bool) async throws {
        let f = try assignmentFixture(); defer { f.cleanup() }
        if seen {
            let cleared = f.settings.reviewAssignments.markSeen(target)
            #expect(cleared)
            #expect(f.settings.save())
        }
        let settings = SettingsManager(defaults: f.defaults)
        var launched: [UUID] = []
        let router = MergeRequestTodoRouter(settings: settings, glab: f.glab, canAutomate: { true }, launcher: { intent, manual in
            #expect(!manual && intent.kind == .review && intent.target == target)
            #expect(intent.todoIDs.isEmpty && intent.sourceEvents.isEmpty)
            #expect(intent.reviewLaunchReasons == [.reviewRequested])
            #expect(SettingsManager(defaults: f.defaults).mrActionIntents.first?.id == intent.id)
            launched.append(intent.id)
            let jobID = UUID()
            settings.assistantHandoffs.append(.init(id: jobID,
                key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                    username: "me", workspace: "", access: .configuredTools), title: "Review", prompt: "Review",
                createdAt: .now, allowsPush: false, execution: .init(state: .running), workflow: .review,
                expectedHeadSHA: intent.headSHA))
            return jobID
        })
        for _ in 0..<2 {
            let acks = await router.process([], host: target.host, username: target.username, managed: [])
            #expect(acks.isEmpty)
        }
        #expect(launched.count == 1)
        #expect(!f.gitlab.has("acks"))
        #expect(settings.routedMRTodoReceipts.isEmpty)
        #expect((settings.reviewAssignments.entries(host: target.host, username: target.username)?.first?.newSince != nil) == !seen)
        // A delayed delivery of the original request is part of the same review.
        let event = todo()
        let acknowledged = await router.process([event], host: target.host, username: target.username, managed: [target])
        #expect(acknowledged == [event.id])
        #expect(settings.mrActionIntents.count == 1)
        #expect(settings.routedMRTodoReceipts.first?.intentID == launched.first)
        #expect(launched.count == 1)
    }

    @Test(arguments: ["baseline", "require-confirmation", "direct-add-off", "inactive", "ignored", "draft",
                      "unassigned", "wrong-id", "already-reviewed", "approved", "draft-note", "prior-feedback",
                      "unknown", "stopped", "cli", "other-account", "held", "manual-pass", "late-pause", "filter",
                      "wrong-name", "unattributed-comment", "duplicate-identity"])
    func assignmentAloneCannotBypassAnExistingHoldOrReplayAnOldReview(_ scenario: String) async throws {
        let f = try assignmentFixture(baseline: scenario == "baseline"); defer { f.cleanup() }
        switch scenario {
        case "require-confirmation": f.settings.automation.requireReviewStartConfirmation = true
        case "direct-add-off": f.settings.addNewReviewsToReviewed = false
        case "inactive": f.settings.automation.scope[target] = .paused
        case "ignored": f.settings.ignoredMergeRequests.insert(target)
        case "held": f.settings.heldNewReviewTargets.insert(target)
        case "filter":
            let entries = f.settings.reviewAssignments.entries(host: target.host, username: target.username) ?? []
            f.settings.reviewAssignments.incomingReviewFilter.observeAssignments(entries,
                host: target.host, username: target.username, previous: [], enabled: true, excluding: [])
            #expect(f.settings.intakeFilterHolds(target))
        case "draft": f.gitlab.write("mr", f.gitlab.text("mr").replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#))
        case "unassigned": f.gitlab.write("reviewers", "[]")
        case "wrong-id": f.gitlab.write("reviewers", #"[{"user":{"id":9,"username":"me"},"state":"unreviewed"}]"#)
        case "wrong-name": f.gitlab.write("reviewers", #"[{"user":{"id":1,"username":"another"},"state":"unreviewed"}]"#)
        case "duplicate-identity": f.gitlab.write("reviewers", #"[{"user":{"id":1,"username":"me"},"state":"unreviewed"},{"user":{"id":9,"username":"me"},"state":"unreviewed"}]"#)
        case "unattributed-comment": f.gitlab.write("discussions", #"[{"id":"d","notes":[{"id":12,"system":false,"body":"Comment"}]}]"#)
        case "already-reviewed": f.gitlab.write("reviewers", #"[{"user":{"id":1,"username":"me"},"state":"reviewed"}]"#)
        case "approved": f.gitlab.write("approvals", #"{"approved_by":[{"user":{"id":1}}],"approvals_required":1,"approvals_left":0}"#)
        case "draft-note": f.gitlab.write("drafts", #"[{"id":12,"author_id":1,"note":"Pending review"}]"#)
        case "prior-feedback": f.gitlab.write("discussions", #"[{"id":"d","notes":[{"id":12,"author":{"id":1},"system":false,"body":"Comment"}]}]"#)
        case "unknown": f.gitlab.write("reviewers", "[")
        case "stopped":
            f.settings.assistantHandoffs.append(.init(id: UUID(),
                key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                    username: "me", workspace: "", access: .configuredTools), title: "Review", prompt: "Review",
                createdAt: .now, allowsPush: false, execution: .init(state: .cancelled, cancellationOrigin: .user), workflow: .review))
        case "other-account", "late-pause":
            let handler = try #require(f.gitlab.handler)
            f.gitlab.handler = { call in
                if call.endpoint.contains("/reviewers") {
                    if scenario == "late-pause" { f.settings.automation.scope[target] = .paused }
                    else { f.glab.currentUsername = "other" }
                }
                return try await handler(call)
            }
        default: break
        }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { scenario != "cli" },
            launcher: { _, _ in Issue.record("A held assignment must not create a worker"); return UUID() })
        _ = await router.process([], host: target.host, username: target.username, managed: [], automatically: scenario != "manual-pass")
        #expect(f.settings.mrActionIntents.isEmpty)
        #expect(!f.gitlab.has("acks"))
    }

    @Test(arguments: [false, true])
    func aBusyMergeRequestResumesOneUnstartedReviewAfterRestart(withTodo: Bool) async throws {
        let f = try assignmentFixture(); defer { f.cleanup() }
        let original = try #require(f.gitlab.handler)
        f.gitlab.handler = { call in
            if call.arguments == ["config", "get", "host"] { return InMemoryGitLab.output("gitlab.example.test") }
            if call.arguments == ["auth", "status"] {
                return InMemoryGitLab.output(error: "Logged in to gitlab.example.test as me")
            }
            return try await original(call)
        }
        var admissions = 0
        let busy = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true },
            launcher: { _, _ in admissions += 1; throw AssistantAutomationRunner.HandoffError.mergeRequestBusy })
        let events = withTodo ? [todo()] : []
        _ = await busy.process(events, host: target.host, username: target.username, managed: [target])
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(admissions == 1 && intent.state == .pending && intent.jobID == nil)
        #expect(f.settings.assistantHandoffs.isEmpty)
        let restored = SettingsManager(defaults: f.defaults)
        restored.glabPath = f.glab.glabPath
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .succeeded, summary: "Review complete"), output: "")
        })
        let ready = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { true },
            jobCoordinator: coordinator)
        _ = await ready.process([], host: target.host, username: target.username, managed: [target])
        await coordinator.waitForTermination()
        let job = try #require(restored.assistantHandoffs.first)
        #expect(restored.assistantHandoffs.count == 1 && restored.mrActionIntents.count == 1)
        #expect(restored.mrActionIntents.first?.jobID == job.id && restored.mrActionIntents.first?.id == intent.id)
        #expect(job.workflow == .review && job.manual == false && !job.allowsPush)
        #expect(job.reviewAssignment == intent.reviewAssignment)
        if !withTodo {
            #expect(job.accountUserID == 1 && job.expectedHeadSHA == intent.headSHA)
            #expect(job.reviewAssignment?.reviewerID == 1)
        }
        #expect(f.gitlab.requests.filter { $0.method == "POST" }.count == (withTodo ? 1 : 0))
    }

    @Test(arguments: ["open", "resolved", "paused", "uncertain"])
    func aBusyAuthorFollowUpRechecksFeedbackAndPermissionBeforeStarting(_ scenario: String) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        f.settings.automation.applyPreset(.trusted, for: .codex)
        try resolveThread(f, resolved: false)
        let event = todo(action: .mentioned, linked: true)
        var admissions = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true },
            launcher: { intent, manual in
                #expect(!manual && intent.kind == .followUp && intent.noteIDs == [42])
                admissions += 1
                if scenario == "uncertain" { throw AssistantAutomationRunner.HandoffError.executionUnavailable }
                throw AssistantAutomationRunner.HandoffError.mergeRequestBusy
            })
        let acknowledged = await router.process([event], host: target.host, username: target.username, managed: [])
        #expect(acknowledged == [event.id] && admissions == 1)
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.state == (scenario == "uncertain" ? .failed : .pending))
        #expect(intent.jobID == nil)

        let restored = SettingsManager(defaults: f.defaults)
        if scenario == "resolved" { try resolveThread(f, resolved: true) }
        if scenario == "paused" { restored.automation.scope[target] = .paused; #expect(restored.save()) }
        let workerID = UUID()
        var started: [UUID] = []
        let ready = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { true },
            launcher: { current, manual in
                #expect(!manual && current.kind == .followUp && current.noteIDs == [42])
                started.append(current.id)
                return workerID
            })
        _ = await ready.process([], host: target.host, username: target.username, managed: [])
        let current = try #require(restored.mrActionIntents.first)
        #expect(current.id == intent.id && restored.mrActionIntents.count == 1)
        #expect(started == (scenario == "open" ? [intent.id] : []))
        let expected: MRTodoIntent.State = switch scenario {
        case "open": .running
        case "resolved": .completed
        case "paused": .pending
        default: .failed
        }
        #expect(current.state == expected)
        #expect(current.jobID == (scenario == "open" ? workerID : nil))
        #expect(f.gitlab.requests.filter { $0.method == "POST" }.count == 1)
    }

    @Test func aPushDuringAdmissionLeavesOnlyTheNewHeadQueuedForReview() async throws {
        let f = try assignmentFixture(); defer { f.cleanup() }
        let replacement = String(repeating: "d", count: 40)
        var admissions = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true },
            launcher: { intent, _ in
                admissions += 1
                if admissions == 1 {
                    f.gitlab.write("mr", f.gitlab.text("mr").replacingOccurrences(of: intent.headSHA, with: replacement))
                    throw AssistantJobExecutor.ExecutionError.headChanged
                }
                #expect(intent.headSHA == replacement)
                #expect(SettingsManager(defaults: f.defaults).mrActionIntents.first?.headSHA == replacement)
                return UUID()
            })
        _ = await router.process([], host: target.host, username: target.username, managed: [])
        #expect(f.settings.mrActionIntents.first?.state == .pending)
        _ = await router.process([], host: target.host, username: target.username, managed: [])
        #expect(admissions == 2)
        #expect(f.settings.mrActionIntents.count == 1)
        #expect(f.settings.mrActionIntents.first?.state == .running)
    }

    @Test(arguments: [false, true])
    func aRecordedAssignmentWorkerIsReattachedAfterAnInterruptionBeforeLinking(delayedTodo: Bool) async throws {
        let f = try assignmentFixture(); defer { f.cleanup() }
        let mr = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("mr"))
        let signal = try #require(f.settings.reviewAssignments.initialReview(for: target))
        let intent = MRTodoIntent(id: UUID(), target: target, kind: .review, state: .pending,
            todoIDs: [], noteIDs: [], sourceEvents: [], request: mr, headSHA: try #require(mr.sha), updatedAt: .now,
            reviewAssignment: signal)
        f.settings.mrActionIntents = [intent]
        let jobID = UUID()
        f.settings.assistantHandoffs = [.init(id: jobID,
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                username: "me", workspace: "", access: .configuredTools), title: "Review", prompt: "Review",
            createdAt: .now, allowsPush: false, execution: .init(state: .queued), mergeRequestURL: mr.webURL,
            workflow: .review, manual: false, expectedHeadSHA: mr.sha, reviewAssignment: signal)]
        #expect(f.settings.save())
        let restored = SettingsManager(defaults: f.defaults)
        let router = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { false },
            launcher: { _, _ in Issue.record("Reconciliation must not launch another job"); return UUID() })
        _ = await router.process(delayedTodo ? [todo()] : [], host: target.host, username: target.username, managed: [target])
        #expect(restored.mrActionIntents.first?.jobID == jobID)
        #expect(restored.mrActionIntents.first?.state == .running)
        #expect(restored.mrActionIntents.first?.reviewAssignment == signal)
        #expect(restored.mrActionIntents.count == 1)
        if delayedTodo { #expect(restored.routedMRTodoReceipts.first?.intentID == intent.id) }
        #expect(restored.assistantHandoffs.count == 1)
    }

    @Test(arguments: ["withdrawn", "unavailable", "reassigned"])
    func pendingAssignmentWithoutAWorkerRequiresCurrentMembership(_ scenario: String) async throws {
        let f = try assignmentFixture(); defer { f.cleanup() }
        let mr = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("mr"))
        let signal = try #require(f.settings.reviewAssignments.initialReview(for: target))
        f.settings.mrActionIntents = [.init(id: UUID(), target: target, kind: .review, state: .pending,
            todoIDs: [], noteIDs: [], sourceEvents: [], request: mr, headSHA: try #require(mr.sha), updatedAt: .now,
            reviewAssignment: signal)]
        var object = try #require(JSONSerialization.jsonObject(with: f.gitlab.data("mr")) as? [String: Any])
        object["reviewers"] = scenario == "unavailable" ? nil : []
        if scenario == "reassigned" { object["reviewers"] = [["id": 9, "username": "me", "name": "Me"]] }
        try JSONSerialization.data(withJSONObject: object).store(in: f.gitlab, as: "mr")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true },
            launcher: { _, _ in Issue.record("No live assignment authorizes a worker"); return UUID() })
        _ = await router.process([], host: target.host, username: target.username, managed: [])
        #expect(f.settings.mrActionIntents.isEmpty == (scenario != "unavailable"))
        #expect(f.settings.assistantHandoffs.isEmpty)
    }

    @Test func incompleteReviewerStateWaitsForFreshEvidenceAndTheRealRequestWins() async throws {
        let f = try assignmentFixture(); defer { f.cleanup() }
        var launched: [MRTodoIntent] = []
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true },
            launcher: { intent, _ in launched.append(intent); return UUID() })
        f.gitlab.write("reviewers", "[")
        _ = await router.process([], host: target.host, username: target.username, managed: [])
        #expect(launched.isEmpty && f.settings.mrActionIntents.isEmpty)
        f.gitlab.write("reviewers", #"[{"user":{"id":1,"username":"me"},"state":"unreviewed"}]"#)
        let event = todo()
        _ = await router.process([event], host: target.host, username: target.username, managed: [])
        #expect(launched.count == 1 && launched.first?.sourceEvents == [event.feedbackIdentity])
        #expect(launched.first?.reviewAssignment == nil)
    }

    private func completedFollowUp(_ fixture: Fixture, withReply: Bool = true) throws {
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: fixture.gitlab.data("mr"))
        let jobID = UUID()
        fixture.settings.assistantHandoffs.append(.init(id: jobID,
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                       username: "me", workspace: "", access: .configuredTools), title: "Follow up", prompt: "Follow up",
            createdAt: Date(), allowsPush: false, feedbackNoteIDs: [42],
            execution: .init(state: .succeeded, summary: "Already addressed; no duplicate reply needed."),
            workflow: .followUp, expectedHeadSHA: request.sha))
        fixture.settings.mrActionIntents.append(.init(id: UUID(), target: target, kind: .followUp, state: .running,
            todoIDs: [], noteIDs: [42], sourceEvents: [], request: request, headSHA: request.sha!, jobID: jobID, updatedAt: Date()))
        let reply = withReply ? #",{"id":43,"author":{"id":1,"username":"me"},"system":false,"body":"Fixed with source and test evidence."}"# : ""
        try (#"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"resolvable":true,"resolved":false,"body":"Please fix this."}"#
            + reply + "]}]").store(in: fixture.gitlab, as: "discussions")
    }

    @Test func unboundDraftFollowUpReconcilesCurrentEvidenceWithoutRerunningWork() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.mrActionIntents[0].jobID = nil
        f.settings.mrActionIntents[0].state = .pending
        let file = f.root.appending(path: "mr")
        let text = f.gitlab.text(file.lastPathComponent)
        try text.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#)
            .replacingOccurrences(of: String(repeating: "a", count: 40), with: String(repeating: "b", count: 40))
            .store(in: f.gitlab, as: file.lastPathComponent)
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Current code and published response verified.")]) }
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(f.settings.mrActionIntents[0].jobID == nil)
        #expect(f.settings.assistantHandoffs.count == 1)
        #expect(launches == 0)
        #expect(!f.gitlab.has("acks"))
    }

    @Test func unboundFollowUpKeepsPendingWhenAddressedConcernStillNeedsAReply() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f, withReply: false)
        f.settings.mrActionIntents[0].jobID = nil
        f.settings.mrActionIntents[0].state = .pending
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Code is fixed but no response exists.")]) }
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.mrActionIntents[0].state == .pending)
    }

    @Test func unboundEarlierAttemptFailureReconcilesOnlyFromCurrentNoWorkEvidence() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.mrActionIntents[0].jobID = nil
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = "This event was attempted earlier."
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Current remote code and published author reply verified.")]) }
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(f.settings.mrActionIntents[0].jobID == nil)
        #expect(f.settings.automationEvents.contains { $0.state == .failed && $0.message == "This event was attempted earlier." })
        #expect(launches == 0)
    }

    @Test(arguments: [AssistantJobExecution.State.failed, .interrupted, .cancelled],
          [ReReviewAssessment.Note.State.addressed, .informational])
    func stoppedFollowUpReconcilesFreshPostconditionsWithoutReplayingTheWorker(
        state: AssistantJobExecution.State, verdict: ReReviewAssessment.Note.State
    ) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f, withReply: verdict == .addressed)
        f.settings.assistantHandoffs[0].execution = .init(state: state, error: "Original stopped attempt")
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = "Original stopped attempt"
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        router.followUpAssessment = { _, _ in .init(notes: [
            .init(noteID: 42, state: verdict, reason: "Current remote postconditions independently verified.")
        ]) }
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(f.settings.assistantHandoffs[0].execution?.state == state)
        #expect(f.settings.assistantHandoffs[0].execution?.error == "Original stopped attempt")
        #expect(f.settings.automationEvents.contains { $0.state == .failed && $0.message == "Original stopped attempt" })
        #expect(launches == 0 && f.settings.assistantHandoffs.count == 1)
        #expect(!f.gitlab.has("acks"))
    }

    private func resolveThread(_ fixture: Fixture, resolved: Bool) throws {
        try (#"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"resolvable":true,"resolved":\#(resolved),"body":"Please fix this."}]}]"#)
            .store(in: fixture.gitlab, as: "discussions")
    }

    @Test func queuedFollowUpWithAllThreadsResolvedIsDroppedWithoutRunningTheAgent() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        try resolveThread(f, resolved: true)
        f.settings.assistantHandoffs[0].execution = .init(state: .queued)
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.assistantHandoffs[0].execution?.state == .feedbackResolved)
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(launches == 0)
    }

    @Test func resolvingAThreadUnderAReusedLoginCannotRetireAnotherAccountsQueuedJob() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        try resolveThread(f, resolved: true)
        f.settings.assistantHandoffs[0].execution = .init(state: .queued)
        let previous = GitLabAccountIdentity(host: target.host, username: target.username, userID: 1)
        let replacement = GitLabAccountIdentity(host: target.host, username: target.username, userID: 8)
        try #require(f.settings.bindAuthenticatedAccount(previous))
        try #require(f.settings.bindAuthenticatedAccount(replacement))
        try #require(f.settings.assistantHandoffs.first?.accountUserID == previous.userID)
        f.glab.ownershipSettings = f.settings
        f.settings.treatAssignedMergeRequestsAsOwn = true
        let original = try #require(f.gitlab.handler)
        let oldRequest = f.gitlab.text("mr")
        f.gitlab.write("mr", oldRequest.replacingOccurrences(of: #""draft":false"#,
            with: #""draft":false,"assignees":[{"id":8,"username":"me","name":"New owner"}]"#))
        f.gitlab.handler = { call in
            if call.endpoint == "/user" { return InMemoryGitLab.output(#"{"id":8,"username":"me"}"#) }
            return try await original(call)
        }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.gitlab.requests.isEmpty)
        #expect(f.settings.assistantHandoffs.first?.execution?.state == .queued)
        #expect(f.settings.mrActionIntents.first?.state == .running)

        f.gitlab.handler = original
        f.gitlab.write("mr", oldRequest)
        f.glab.resetAccountIdentity()
        try #require(f.settings.bindAuthenticatedAccount(previous))
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.assistantHandoffs.first?.execution?.state == .feedbackResolved)
        #expect(f.settings.mrActionIntents.first?.state == .completed)
    }

    @Test func queuedFollowUpWithAnOpenThreadKeepsWaiting() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        try resolveThread(f, resolved: false)
        f.settings.assistantHandoffs[0].execution = .init(state: .queued)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true })
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.assistantHandoffs[0].execution?.state == .queued)
        #expect(f.settings.mrActionIntents[0].state == .running)
    }

    @Test func queuedFollowUpKeepsWaitingWhenTheThreadReadIsIncomplete() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        try "[]".store(in: f.gitlab, as: "discussions")
        f.settings.assistantHandoffs[0].execution = .init(state: .queued)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true })
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.assistantHandoffs[0].execution?.state == .queued)
        #expect(f.settings.mrActionIntents[0].state == .running)
    }

    @Test func manualRetryOfResolvedFollowUpCompletesEvenWithoutACodingAgent() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        try resolveThread(f, resolved: true)
        f.settings.assistantHandoffs[0].execution = .init(state: .failed, error: "Original stopped attempt")
        f.settings.mrActionIntents[0].state = .failed
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        await router.run(f.settings.mrActionIntents[0].id, manual: true)
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(launches == 0)
    }

    @Test(arguments: [true, false])
    func manualFollowUpRetryReceivesOnlyTheMatchingRunWorkspace(_ sameAccount: Bool) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f, withReply: false)
        let original = f.settings.assistantHandoffs[0]
        let previous = AssistantAutomationRunner.Handoff(id: original.id,
            key: .init(assistant: .codex, work: original.key.work,
                username: sameAccount ? original.key.username : "other", workspace: "", access: .gitLabRead),
            title: original.title, prompt: original.prompt, createdAt: original.createdAt, allowsPush: false,
            execution: .init(state: .blocked, error: "Push failed", workingDirectory: f.root.path),
            workflow: .followUp, expectedHeadSHA: original.expectedHeadSHA)
        f.settings.assistantHandoffs[0] = previous
        f.settings.mrActionIntents[0].state = .failed
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .succeeded, summary: "Fixture"), output: "")
        })
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true },
            jobCoordinator: coordinator)

        await router.run(f.settings.mrActionIntents[0].id, manual: true)
        await coordinator.waitForTermination()

        let replacementID = try #require(f.settings.mrActionIntents[0].jobID)
        let replacement = try #require(f.settings.assistantHandoffs.first { $0.id == replacementID })
        #expect(replacement.id != previous.id)
        #expect(replacement.retryOf == (sameAccount ? previous.id : nil))
        #expect(replacement.prompt.contains(f.root.path) == sameAccount)
    }

    @Test func stoppedFollowUpDoesNotCompleteWhileUnpublishedRemoteWorkRemains() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.assistantHandoffs[0].execution = .init(state: .interrupted, error: "Stopped before completion")
        f.settings.mrActionIntents[0].state = .failed
        try #"[{"id":99,"author_id":1,"note":"An unpublished reply needs verification."}]"#
            .store(in: f.gitlab, as: "drafts")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        router.followUpAssessment = { _, _ in .init(notes: [
            .init(noteID: 42, state: .addressed, reason: "The source and existing reply are addressed.")
        ]) }
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.mrActionIntents[0].state == .failed)
        #expect(f.settings.assistantHandoffs[0].execution?.state == .interrupted)
        #expect(f.gitlab.text("drafts").contains("unpublished reply"))
        #expect(!f.gitlab.has("acks"))
    }

    @Test func unrelatedBlockingFeedbackDoesNotKeepAnAddressedSelectedIntentFailed() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.mrActionIntents[0].jobID = nil
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = "Earlier attempt"
        let file = f.root.appending(path: "discussions")
        let text = f.gitlab.text(file.lastPathComponent)
        try text.replacingOccurrences(of: "]}]", with: #",{"id":44,"author":{"id":2,"username":"other"},"system":false,"resolvable":false,"body":"A separate concern remains."}]}]"#)
            .store(in: f.gitlab, as: file.lastPathComponent)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        router.followUpAssessment = { _, _ in .init(notes: [
            .init(noteID: 42, state: .addressed, reason: "Selected concern and its published reply verified."),
            .init(noteID: 44, state: .blocking, reason: "Separate concern remains unaddressed.")
        ]) }
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(f.gitlab.text(file.lastPathComponent).contains("A separate concern remains."))
        #expect(!f.gitlab.has("acks"))
    }

    @Test func draftReviewRequestIsAdoptedThenStartsOnlyAfterReady() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        let file = f.root.appending(path: "mr")
        let ready = f.gitlab.text(file.lastPathComponent)
        try ready.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#)
            .store(in: f.gitlab, as: file.lastPathComponent)
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        #expect(await router.process([todo()], host: target.host, username: target.username, managed: []) == [10])
        #expect(f.settings.automation.scope[target] == .inherit)
        #expect(f.settings.automation.scope.isManaged(target))
        #expect(f.settings.mrActionIntents.first?.state == .pending)
        #expect(launches == 0)
        try ready.store(in: f.gitlab, as: file.lastPathComponent)
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(launches == 1)
        #expect(f.settings.mrActionIntents.first?.state == .running)
    }

    @Test func queuedReviewResumesWhenGitLabClearsItsDraftStatusWithoutANewCommit() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        let ready = f.gitlab.text("mr")
        f.gitlab.write("mr", ready.replacingOccurrences(of: #""draft":false"#,
            with: #""draft":false,"detailed_merge_status":"draft_status""#))
        var launched: [UUID] = []
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            launched.append(intent.id)
            return UUID()
        })

        #expect(await router.process([todo()], host: target.host, username: target.username, managed: [target]) == [10])
        let pending = try #require(f.settings.mrActionIntents.first)
        try #require(pending.state == .pending && pending.request.isDraft && launched.isEmpty)
        #expect(pending.isDeferredReview)
        f.gitlab.write("mr", ready)

        _ = await router.process([], host: target.host, username: target.username, managed: [target])

        #expect(launched == [pending.id])
        #expect(f.settings.mrActionIntents.first?.state == .running)
        #expect(f.gitlab.requests.filter { $0.method == "POST" }.count == 1)
    }

    @Test func queuedPipelineRechecksUpdatedLabelsAndTargetBranchAfterRestart() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        f.settings.automation.autoClaimPipelineFailures = true
        f.settings.automation.workflowRules[.pipelineFailure].mode = .assistant
        f.settings.automation.workflowRules[.pipelineFailure].requiredLabel = "ci"
        f.settings.automation.workflowRules[.pipelineFailure].targetBranches = "integration"
        var request = try #require(JSONSerialization.jsonObject(with: f.gitlab.data("mr")) as? [String: Any])
        request["head_pipeline"] = ["id": 99, "project_id": 7, "status": "failed", "sha": String(repeating: "a", count: 40)]
        try JSONSerialization.data(withJSONObject: request).store(in: f.gitlab, as: "mr")
        let initial = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let event = todo(action: .buildFailed, suffix: "/pipelines")
        #expect(await initial.process([event], host: target.host, username: target.username, managed: []) == [event.id])
        let restored = SettingsManager(defaults: f.defaults)
        let pending = try #require(restored.mrActionIntents.first)
        var launched: [UUID] = []
        let router = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            launched.append(intent.id)
            return UUID()
        })
        request["labels"] = ["ci"]
        try JSONSerialization.data(withJSONObject: request).store(in: f.gitlab, as: "mr")
        _ = await router.process([], host: target.host, username: target.username, managed: [])
        #expect(launched.isEmpty)

        request["target_branch"] = "integration"
        try JSONSerialization.data(withJSONObject: request).store(in: f.gitlab, as: "mr")
        _ = await router.process([], host: target.host, username: target.username, managed: [])

        #expect(launched == [pending.id])
        #expect(restored.mrActionIntents.first?.state == .running)
        #expect(f.gitlab.requests.filter { $0.method == "POST" }.map(\.endpoint) == ["/todos/10/mark_as_done"])
    }

    @Test func pausedDraftMentionRemainsUnreadWithoutPaidSemanticAssessment() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let file = f.root.appending(path: "mr")
        let text = f.gitlab.text(file.lastPathComponent)
        try text.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#)
            .store(in: f.gitlab, as: file.lastPathComponent)
        try #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"body":"@me informational context."}]}]"#
            .store(in: f.gitlab, as: "discussions")
        var assessments = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true })
        router.mentionDisposition = { _, _, _, _ in assessments += 1; return .informational }
        #expect(await router.process([todo(action: .mentioned, linked: true)], host: target.host,
                                     username: target.username, managed: []).isEmpty)
        #expect(assessments == 0)
        #expect(f.settings.mrActionIntents.isEmpty)
        #expect(!f.gitlab.has("acks"))
    }

    @Test func informationalMentionIsAcknowledgedWithoutAdoptingOrReviewingForeignDraft() async throws {
        // Global Draft automation allows notice classification without adopting the MR.
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.scope.pauseDraftsByDefault = false
        let file = f.root.appending(path: "mr")
        let text = f.gitlab.text(file.lastPathComponent)
        try text.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#)
            .store(in: f.gitlab, as: file.lastPathComponent)
        try #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"body":"@me review is deferred until the author finishes this draft."}]}]"#
            .store(in: f.gitlab, as: "discussions")
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        router.mentionDisposition = { request, discussions, user, noteID in
            #expect(request.draft == true && user.username == "me")
            #expect(discussions.flatMap(\.notes).contains { $0.id == noteID })
            return .informational
        }
        let event = todo(action: .mentioned, linked: true)
        #expect(await router.process([event], host: target.host, username: target.username, managed: []) == [event.id])
        #expect(f.settings.automation.scope[target] == .inherit)
        #expect(f.settings.mrActionIntents.first?.kind == .refresh)
        #expect(f.settings.mrActionIntents.first?.state == .completed)
        #expect(launches == 0)
    }

    @Test func informationalReceiptDoesNotManageALaterForeignReviewRequest() async throws {
        let f = try fixture(); defer { f.cleanup() }
        try #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"body":"@me status update only."}]}]"#
            .store(in: f.gitlab, as: "discussions")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        router.mentionDisposition = { _, _, _, _ in .informational }
        let notice = todo(action: .mentioned, linked: true)
        #expect(await router.process([notice], host: target.host, username: target.username, managed: []) == [notice.id])
        #expect(f.settings.mrActionIntents.first?.kind == .refresh)
        let request = todo(20, action: .reviewRequested)
        #expect(await router.process([request], host: target.host, username: target.username, managed: []).isEmpty)
        try #require(f.settings.mrActionIntents.count == 1)
        #expect(f.settings.automation.scope[target] == .inherit)
    }

    @Test(arguments: [MRTodoMentionDisposition.actionable, .uncertain])
    func foreignMentionWithoutInformationalEvidenceRemainsUnread(disposition: MRTodoMentionDisposition) async throws {
        let f = try fixture(); defer { f.cleanup() }
        try #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"body":"@me please inspect this."}]}]"#
            .store(in: f.gitlab, as: "discussions")
        f.settings.automation.reviewRequested.isEnabled = true
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true })
        router.mentionDisposition = { _, _, _, _ in disposition }
        #expect(await router.process([todo(action: .mentioned, linked: true)], host: target.host, username: target.username, managed: []).isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
        #expect(f.settings.automation.scope[target] == .inherit)
    }

    @Test func changedDiscussionDuringMentionAssessmentPreservesUnreadEvent() async throws {
        let f = try fixture(); defer { f.cleanup() }
        try #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"body":"@me informational context."}]}]"#
            .store(in: f.gitlab, as: "discussions")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true })
        router.mentionDisposition = { _, _, _, _ in
            try? #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"body":"@me please fix this immediately."}]}]"#
                .store(in: f.gitlab, as: "discussions")
            return .informational
        }
        #expect(await router.process([todo(action: .mentioned, linked: true)], host: target.host, username: target.username, managed: []).isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
    }

    @Test(arguments: ["ready", "resolved"])
    func changedReadinessOrThreadStateDuringNoticeAssessmentPreservesUnreadEvent(change: String) async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.scope.pauseDraftsByDefault = false
        let requestFile = f.root.appending(path: "mr")
        let ready = f.gitlab.text(requestFile.lastPathComponent)
        let draft = ready.replacingOccurrences(of: #""draft":false"#, with: #""draft":true"#)
        try draft.store(in: f.gitlab, as: requestFile.lastPathComponent)
        let threads = #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"body":"@me review once this is ready.","resolvable":true,"resolved":false}]}]"#
        try threads.store(in: f.gitlab, as: "discussions")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        router.mentionDisposition = { _, _, _, _ in
            if change == "ready" { try? ready.store(in: f.gitlab, as: requestFile.lastPathComponent) }
            else {
                try? threads.replacingOccurrences(of: #""resolved":false"#, with: #""resolved":true"#)
                    .store(in: f.gitlab, as: "discussions")
            }
            return .informational
        }
        let acknowledged = await router.process([todo(action: .mentioned, linked: true)], host: target.host,
                                                username: target.username, managed: [])
        #expect(acknowledged.isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
        #expect(!f.gitlab.has("acks"))
    }

    @Test("An independently verified no-op follow-up completes without a draft publication receipt",
          arguments: [ReReviewAssessment.Note.State.addressed, .informational])
    func verifiedNoOpFollowUpCompletes(state: ReReviewAssessment.Note.State) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f, withReply: state != .informational)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: state, reason: "Verified against current code and discussion.")]) }
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(f.settings.mrActionIntents[0].error == nil)
        let restoredIntent = try #require(SettingsManager(defaults: f.defaults).mrActionIntents.first)
        #expect(restoredIntent.state == .completed)
        #expect(!f.gitlab.has("proofs"))
    }

    @Test func recoveredNoOpKeepsThePreviousApplicationFailureInHistory() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        let previous = "This action needs a fresh check against the current merge request."
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = previous
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Existing reply and code verified.")]) }
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(f.settings.mrActionIntents[0].state == .completed)
        let retained = SettingsManager(defaults: f.defaults).automationEvents.filter { $0.intentID == f.settings.mrActionIntents[0].id && $0.state == .failed }
        #expect(retained.count == 1)
        #expect(retained.first?.message == previous)
        #expect(retained.first?.jobID == f.settings.mrActionIntents[0].jobID)
    }

    @Test(arguments: ["crossThreadOnly", "ownReply", "ownReplyEditedDuringRead"])
    func feedbackCompletionRequiresAFreshReplyInItsOwnThread(_ scenario: String) async throws {
        // given
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f, withReply: false)
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = "Current feedback evidence is missing."
        let ownReply = scenario == "crossThreadOnly" ? ""
            : #",{"id":44,"author":{"id":1,"username":"me"},"system":false,"body":"Corrected; see the earlier feedback and verified reply."}"#
        try #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"resolvable":true,"resolved":false,"body":"Please fix shared access."}\#(ownReply)]},{"id":"other-thread","notes":[{"id":43,"author":{"id":1,"username":"me"},"system":false,"body":"Shared access is corrected; this also addresses note 42."}]}]"#
            .store(in: f.gitlab, as: "discussions")
        let assessment = try JSONDecoder().decode(ReReviewAssessment.self, from: Data(#"{"notes":[{"noteID":42,"state":"addressed","reason":"Current code and the published reply in another thread cover the same concern.","publishedReplyNoteID":43}]}"#.utf8))
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpAssessment = { _, _ in
            if scenario == "ownReplyEditedDuringRead" {
                try? f.gitlab.text("discussions").replacingOccurrences(of: "Corrected; see the earlier feedback and verified reply.",
                    with: "This reply now concerns an unrelated change.").store(in: f.gitlab, as: "discussions")
            }
            return assessment
        }
        // when
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        // then
        #expect(f.settings.mrActionIntents[0].state == (scenario == "ownReply" ? .completed : .failed))
        #expect((f.settings.mrActionIntents[0].error == nil) == (scenario == "ownReply"))
        #expect(f.settings.assistantHandoffs.count == 1)
        #expect(launches == 0)
        #expect(!f.gitlab.has("acks"))
    }

    @Test(arguments: [AssistantJobExecution.State.succeeded, .failed])
    func backgroundStatusChangesAreAutomaticEvenWhenTheWorkerWasStartedManually(state: AssistantJobExecution.State) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.assistantHandoffs[0].manual = true
        if state == .failed { f.settings.assistantHandoffs[0].execution = .init(state: .failed, error: "The worker failed.") }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Current feedback verified.")]) }
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        let result = try #require(f.settings.automationEvents.first { $0.action == .followUp })
        #expect(result.state == .completed)
        #expect(result.origin == .automatic)
        #expect(SettingsManager(defaults: f.defaults).assistantHandoffs[0].manual == true)
    }

    @Test func reconciliationKeepsExistingHistoryAndDoesNotRelabelOldManualEvents() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.assistantHandoffs[0].manual = true
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = "Earlier application failure."
        let intent = f.settings.mrActionIntents[0]
        f.settings.recordAutomationEvent(target: target, action: .followUp, origin: .manual, state: .failed,
            message: intent.error, intentID: intent.id, jobID: intent.jobID)
        let historical = try #require(f.settings.automationEvents.first)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Current feedback verified.")]) }
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.automationEvents.first { $0.id == historical.id } == historical)
        #expect(f.settings.automationEvents.filter { $0.state == .failed }.count == 1)
        #expect(f.settings.automationEvents.first { $0.state == .completed }?.origin == .automatic)
    }

    @Test func anExplicitRetryFailureStillRecordsTheUsersManualTrigger() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, manual in
            #expect(manual)
            throw LaunchFailure.rejected
        })
        await router.run(f.settings.mrActionIntents[0].id, manual: true)
        #expect(f.settings.automationEvents.first { $0.action == .retry && $0.state == .requested }?.origin == .manual)
        #expect(f.settings.automationEvents.first { $0.action == .followUp && $0.state == .failed }?.origin == .manual)
    }

    @Test func aManualFailureIsNotDeduplicatedAgainstAnEarlierAutomaticFailureWithTheSameReason() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.assistantHandoffs[0].execution = .init(state: .failed, error: "rejected")
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = "rejected"
        let intent = f.settings.mrActionIntents[0]
        f.settings.recordAutomationEvent(target: target, action: .followUp, origin: .automatic, state: .failed,
            message: "rejected", intentID: intent.id, jobID: intent.jobID)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            throw LaunchFailure.rejected
        })
        await router.run(intent.id, manual: true)
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        let failures = f.settings.automationEvents.filter { $0.action == .followUp && $0.state == .failed }
        #expect(failures.count == 2)
        #expect(failures.filter { $0.origin == .manual }.count == 1)
        #expect(failures.filter { $0.origin == .automatic }.count == 1)
    }

    @Test func unchangedBackgroundObservationDoesNotDuplicateAnExistingManualFailureAsAutomatic() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.assistantHandoffs[0].execution = .init(state: .failed, error: "Existing failure")
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = "Existing failure"
        let intent = f.settings.mrActionIntents[0]
        f.settings.recordAutomationEvent(target: target, action: .followUp, origin: .manual, state: .failed,
            message: intent.error, intentID: intent.id, jobID: intent.jobID)
        let original = try #require(f.settings.automationEvents.first)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.automationEvents == [original])
        #expect(f.settings.mrActionIntents[0].state == .failed)
        #expect(f.settings.mrActionIntents[0].updatedAt == intent.updatedAt)
    }

    @Test func aConcurrentManualRetryDoesNotMakeAnAutomaticReconciliationManual() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        let gate = ProbeGate()
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { await gate.wait() }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Current feedback verified.")]) }
        let intentID = try #require(f.settings.mrActionIntents.first).id
        let retry = Task { await router.run(intentID, manual: true) }
        defer { gate.release(); retry.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while !gate.entered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.entered)
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.automationEvents.first { $0.state == .completed }?.origin == .automatic)
        #expect(f.settings.automationEvents.first { $0.action == .retry }?.origin == .manual)
        gate.release()
        await retry.value
    }

    @Test func blockedVerificationCannotBeClearedByANoWorkAssessment() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        f.settings.assistantHandoffs[0].execution = .init(state: .blocked, blocker: "Temporary-file creation was denied during tests.")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Current code appears addressed.")]) }
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(f.settings.mrActionIntents[0].state == .failed)
        #expect(f.settings.mrActionIntents[0].error == "Temporary-file creation was denied during tests.")
    }

    @Test func coldStartWaitsForCurrentVerificationThenReconcilesWithoutAnotherWorkerOrManualRefresh() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        let verification = Readiness()
        verification.ready = true
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpVerificationPending = { _, _ in verification.ready }
        router.followUpAssessment = { _, _ in verification.ready ? nil : .init(notes: [.init(noteID: 42, state: .addressed, reason: "Current code and published response verified.")]) }
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(f.settings.mrActionIntents[0].state == .verifying)
        #expect(f.settings.mrActionIntents[0].error == nil)
        #expect(!f.settings.automationEvents.contains { $0.state == .failed })
        verification.ready = false
        await router.refreshCompletionEvidence(host: target.host, username: target.username)
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(f.settings.assistantHandoffs.count == 1)
    }

    @Test(arguments: [false, true], [false, true])
    func finishingUnboundFollowUpVerificationMakesWorkAvailableAgain(workRemains: Bool, legacyRunning: Bool) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f, withReply: false)
        f.settings.assistantHandoffs.removeAll()
        f.settings.mrActionIntents[0].jobID = nil
        f.settings.mrActionIntents[0].state = legacyRunning ? .running : .pending
        f.settings.automation.authorFeedback.isEnabled = true
        f.settings.save()
        let settings = SettingsManager(defaults: f.defaults)
        let verification = Readiness()
        verification.ready = !legacyRunning
        var launches: [Bool] = []
        let launchedJobID = UUID()
        let router = MergeRequestTodoRouter(settings: settings, glab: f.glab, canAutomate: { true }, launcher: { _, manual in
            launches.append(manual)
            return launchedJobID
        })
        router.followUpVerificationPending = { _, _ in verification.ready }
        router.followUpAssessment = { _, _ in
            guard !verification.ready, workRemains else { return nil }
            return .init(notes: [.init(noteID: 42, state: .blocking, reason: "The requested change is still missing.")])
        }
        if !legacyRunning {
            _ = await router.process([], host: target.host, username: target.username, managed: [target])
            #expect(settings.mrActionIntents[0].state == .verifying)
            #expect(settings.mrActionIntents[0].jobID == nil && launches.isEmpty)
        }
        verification.ready = false

        await router.refreshCompletionEvidence(host: target.host, username: target.username)

        let intent = settings.mrActionIntents[0]
        #expect(intent.state == (workRemains ? .pending : .failed))
        #expect((intent.error == nil) == workRemains)
        #expect(intent.jobID == nil && launches.isEmpty)
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        if !workRemains {
            #expect(launches.isEmpty)
            await router.run(intent.id, manual: true)
        }
        #expect(launches == [!workRemains])
        #expect(settings.mrActionIntents[0].jobID == launchedJobID)
    }

    @Test func completionRefreshDoesNotConsumeEvidenceForAnotherAccount() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        router.followUpAssessment = { _, _ in .init(notes: [.init(noteID: 42, state: .addressed, reason: "Verified.")]) }
        await router.refreshCompletionEvidence(host: target.host, username: "another")
        #expect(f.settings.mrActionIntents[0].state == .running)
        #expect(f.settings.automationEvents.isEmpty)
    }

    @Test("An early failed or missing old worker cannot overwrite a retry during the live MR read",
          arguments: ["failed", "blocked", "missing", "sameIDAppeared", "closedMR"])
    func replacingAWorkerWhileCompletionRefreshReadsTheMRPreservesTheReplacement(scenario: String) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f)
        if scenario == "missing" || scenario == "sameIDAppeared" { f.settings.assistantHandoffs.removeAll() }
        else { f.settings.assistantHandoffs[0].execution = .init(state: scenario == "blocked" ? .blocked : .failed, error: "Old worker stopped.") }
        if scenario == "closedMR" {
            let file = f.root.appending(path: "mr")
            let text = f.gitlab.text(file.lastPathComponent)
            try text.replacingOccurrences(of: #""state":"opened""#, with: #""state":"closed""#)
                .store(in: f.gitlab, as: file.lastPathComponent)
        }
        try Data().store(in: f.gitlab, as: "pause-mr")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let task = Task { await router.refreshCompletionEvidence(host: target.host, username: target.username) }
        defer { task.cancel(); try? Data().store(in: f.gitlab, as: "release-mr") }
        let deadline = ContinuousClock.now + .seconds(3)
        while !f.gitlab.has("mr-entered"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(f.gitlab.has("mr-entered"))
        let replacementID: UUID
        if scenario == "sameIDAppeared" { replacementID = try #require(f.settings.mrActionIntents[0].jobID) }
        else { replacementID = UUID() }
        let replacementHead = scenario == "sameIDAppeared" ? f.settings.mrActionIntents[0].headSHA : String(repeating: "b", count: 40)
        f.settings.assistantHandoffs.append(.init(id: replacementID,
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                username: "me", workspace: "", access: .configuredTools), title: "Retry", prompt: "Retry",
            createdAt: Date(), allowsPush: false, execution: .init(state: .running),
            workflow: .followUp, expectedHeadSHA: replacementHead))
        f.settings.mrActionIntents[0].jobID = replacementID
        f.settings.mrActionIntents[0].headSHA = replacementHead
        f.settings.mrActionIntents[0].state = .running
        f.settings.mrActionIntents[0].error = nil
        try Data().store(in: f.gitlab, as: "release-mr")
        await task.value
        #expect(f.settings.mrActionIntents[0].jobID == replacementID)
        #expect(f.settings.mrActionIntents[0].headSHA == replacementHead)
        #expect(f.settings.mrActionIntents[0].state == .running)
        #expect(f.settings.mrActionIntents[0].error == nil)
        #expect(f.settings.automationEvents.isEmpty)
    }

    @Test("A successful worker cannot substitute for complete current no-work evidence",
          arguments: ["blocking", "uncertain", "missingAssessment", "missingNote", "missingReply", "newExpectation", "newHead", "newContext", "editedDiscussion", "wrongAccount", "replacementRun"])
    func unverifiedNoOpFollowUpRemainsFailed(scenario: String) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try completedFollowUp(f, withReply: scenario != "missingReply")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false }, proofDirectory: f.root.appending(path: "proofs"))
        router.followUpAssessment = { _, _ in
            if scenario == "missingAssessment" { return nil }
            var notes: [ReReviewAssessment.Note] = [.init(noteID: 42,
                state: scenario == "blocking" ? .blocking : scenario == "uncertain" ? .uncertain : .addressed,
                reason: "Current evidence.")]
            if scenario == "missingNote" { notes = [] }
            if scenario == "newExpectation" {
                let file = f.root.appending(path: "discussions")
                let text = f.gitlab.text(file.lastPathComponent)
                try! text.replacingOccurrences(of: "]}]", with: #",{"id":44,"author":{"id":2,"username":"other"},"system":false,"body":"Also fix the new case."}]}]"#)
                    .store(in: f.gitlab, as: file.lastPathComponent)
            }
            if scenario == "newHead" || scenario == "newContext" {
                let file = f.root.appending(path: "mr")
                let text = f.gitlab.text(file.lastPathComponent)
                try! text.replacingOccurrences(of: scenario == "newHead" ? String(repeating: "a", count: 40) : "Example MR",
                    with: scenario == "newHead" ? String(repeating: "b", count: 40) : "Changed expectations")
                    .store(in: f.gitlab, as: file.lastPathComponent)
            }
            if scenario == "editedDiscussion" {
                let file = f.root.appending(path: "discussions")
                let text = f.gitlab.text(file.lastPathComponent)
                try! text.replacingOccurrences(of: "Please fix this.", with: "Please fix a different case.")
                    .store(in: f.gitlab, as: file.lastPathComponent)
            }
            if scenario == "wrongAccount" { f.glab.currentUsername = "another" }
            if scenario == "replacementRun" {
                let replacementID = UUID()
                var replacement = f.settings.assistantHandoffs[0]
                replacement = .init(id: replacementID, key: replacement.key, title: replacement.title,
                    prompt: replacement.prompt, createdAt: Date(), allowsPush: false,
                    execution: .init(state: .running), workflow: .followUp, expectedHeadSHA: replacement.expectedHeadSHA)
                f.settings.assistantHandoffs.append(replacement)
                f.settings.mrActionIntents[0].jobID = replacementID
                f.settings.mrActionIntents[0].state = .running
            }
            return .init(notes: notes)
        }
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(f.settings.mrActionIntents[0].state != .completed)
        if scenario == "replacementRun" { #expect(f.settings.mrActionIntents[0].state == .running) }
    }
    private func todo(_ id: Int = 10, action: ActionName = .reviewRequested, linked: Bool = false,
                      suffix: String = "", url: URL? = nil) -> Todo {
        .init(id: id, actionName: action, targetType: .mergeRequest,
              targetURL: url ?? URL(string: "https://gitlab.example.test/team/repo/-/merge_requests/11" + suffix + (linked ? "#note_42" : ""))!,
              body: "Event", createdAt: Date(timeIntervalSince1970: 100), state: "pending",
              project: .init(id: 7, nameWithNamespace: "Team / Repo", pathWithNamespace: "team/repo"),
              author: .init(id: 2, username: "other", name: "Other", avatarURL: nil),
              target: .init(id: 11, iid: 11, title: "Example MR", state: "opened", draft: false, workInProgress: false))
    }

    @Test func managedReviewEventIsPersistedBeforeAcknowledgementAndSurvivesRestartWithoutLaunchingAI() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let event = todo()
        let acknowledged = await router.process([event], host: target.host, username: target.username, managed: [target])
        #expect(acknowledged == [event.id])
        try #require(f.settings.mrActionIntents.count == 1)
        #expect(f.settings.mrActionIntents[0].kind == .review)
        #expect(f.settings.mrActionIntents[0].state == .pending)
        let restored = SettingsManager(defaults: f.defaults)
        #expect(restored.mrActionIntents.count == 1)
        #expect(restored.routedMRTodoReceipts.count == 1)
        let afterRestart = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { false })
        _ = await afterRestart.process([event], host: target.host, username: target.username, managed: [target])
        #expect(restored.mrActionIntents.count == 1)
    }

    @Test func lateAcknowledgementCannotCopyAReceiptToAnotherAccountWithTheSameLogin() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let previous = GitLabAccountIdentity(host: target.host, username: target.username, userID: 1)
        let replacement = GitLabAccountIdentity(host: target.host, username: target.username, userID: 8)
        try #require(f.settings.bindAuthenticatedAccount(previous))
        let handler = try #require(f.gitlab.handler)
        f.gitlab.handler = { call in
            if call.method == "POST" {
                try #require(f.settings.routedMRTodoReceipts.count == 1)
                f.glab.resetAccountIdentity()
                try #require(f.settings.bindAuthenticatedAccount(replacement))
            }
            return try await handler(call)
        }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let event = todo()
        _ = await router.process([event], host: target.host, username: target.username, managed: [target])
        #expect(f.gitlab.requests.filter { $0.method == "POST" }.count == 1)
        let restored = SettingsManager(defaults: f.defaults)
        try #require(restored.bindAuthenticatedAccount(replacement))
        #expect(restored.routedMRTodoReceipts.count == 1)
        #expect(!restored.routedMRTodoReceipts.contains { $0.target == target })
        try #require(restored.bindAuthenticatedAccount(previous))
        #expect(restored.routedMRTodoReceipts.contains { $0.target == target && $0.event == event.feedbackIdentity })
    }

    @Test func acknowledgedReviewResumesAfterItsPrelaunchReadFails() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        f.settings.automation.scope[target] = .active
        let handler = try #require(f.gitlab.handler)
        f.gitlab.handler = { request in
            if request.endpoint == "/projects/7/merge_requests/11",
               f.gitlab.requests.filter({ $0.endpoint == request.endpoint }).count == 3 {
                return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1)
            }
            return try await handler(request)
        }
        let jobID = UUID()
        var launches = 0
        let launcher: MergeRequestTodoRouter.Launcher = { _, manual in
            #expect(!manual)
            launches += 1
            return jobID
        }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: launcher)

        let event = todo()
        #expect(await router.process([event], host: target.host, username: target.username, managed: [target]) == [event.id])
        let pending = try #require(f.settings.mrActionIntents.first)
        #expect(pending.state == .pending && pending.jobID == nil)
        #expect(launches == 0)

        let restored = SettingsManager(defaults: f.defaults)
        let restarted = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { true }, launcher: launcher)
        _ = await restarted.process([], host: target.host, username: target.username, managed: [target])

        #expect(restored.mrActionIntents.map(\.id) == [pending.id])
        #expect(restored.mrActionIntents.first?.jobID == jobID)
        #expect(restored.mrActionIntents.first?.state == .running)
        #expect(f.gitlab.requests.filter { $0.method != "GET" }.map(\.endpoint) == ["/todos/\(event.id)/mark_as_done"])
        #expect(launches == 1)
    }

    @Test(arguments: ["/user", "/projects/7/merge_requests/11", "auth-timeout", "wrong-account"])
    func acknowledgedReviewSurvivesAReadFailureInsideTheRealLaunch(_ failure: String) async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.applyPreset(.full, for: .codex)
        f.settings.automation.scope[target] = .active
        f.settings.glabPath = f.glab.glabPath
        let handler = try #require(f.gitlab.handler)
        var inAdmission = false
        var failures = 0
        f.gitlab.handler = { call in
            if call.arguments == ["config", "get", "host"] { return InMemoryGitLab.output("gitlab.example.test") }
            if call.arguments == ["auth", "status"] {
                inAdmission = true
                if failures == 0, failure == "auth-timeout" {
                    failures += 1
                    throw ProcessRunner.RunError.timedOut
                }
                if failures == 0, failure == "wrong-account" {
                    failures += 1
                    return InMemoryGitLab.output(error: "Logged in to gitlab.example.test as someone-else")
                }
                return InMemoryGitLab.output(error: "Logged in to gitlab.example.test as me")
            }
            if inAdmission, call.endpoint == failure, failures == 0 {
                failures += 1
                return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1)
            }
            return try await handler(call)
        }
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .succeeded, summary: "Review fixture"), output: "")
        })
        @MainActor func makeRouter(_ state: SettingsManager) -> MergeRequestTodoRouter {
            MergeRequestTodoRouter(settings: state, glab: f.glab, canAutomate: { true }, launcher: { intent, manual in
                let job = try await AssistantAutomationRunner.launch(.codex, title: "Review fixture",
                    mergeRequestURL: intent.request.webURL, prompt: "Review", workspace: "",
                    work: .init(host: intent.target.host, projectID: intent.target.projectID, iid: intent.request.iid),
                    username: intent.target.username, settings: state, feedbackTodos: intent.sourceEvents,
                    isReview: true, mrWorkflow: .review, manual: manual, jobCoordinator: coordinator,
                    configurationSnapshot: state.automation, glab: f.glab.freshSession())
                return job.id
            })
        }

        let event = todo()
        let router = makeRouter(f.settings)
        #expect(await router.process([event], host: target.host, username: target.username, managed: [target]) == [event.id])
        #expect(failures == 1)
        #expect(f.settings.assistantHandoffs.isEmpty)
        let initial = try #require(f.settings.mrActionIntents.first)
        let expectedState: MRTodoIntent.State = failure == "wrong-account" ? .failed : .pending
        #expect(initial.state == expectedState && initial.jobID == nil)

        let restored = SettingsManager(defaults: f.defaults)
        restored.glabPath = f.glab.glabPath
        let restarted = makeRouter(restored)
        _ = await restarted.process([], host: target.host, username: target.username, managed: [target])
        await coordinator.waitForTermination()

        #expect(restored.mrActionIntents.map(\.id) == [initial.id])
        if failure == "wrong-account" {
            #expect(restored.mrActionIntents.first?.state == .failed)
            #expect(restored.assistantHandoffs.isEmpty)
            #expect(f.gitlab.requests.filter { $0.arguments == ["auth", "status"] }.count == 1)
        } else {
            let job = try #require(restored.assistantHandoffs.first)
            #expect(restored.assistantHandoffs.map(\.id) == [job.id])
            #expect(restored.mrActionIntents.first?.jobID == job.id)
        }
        #expect(f.gitlab.requests.filter { $0.method != "GET" }.map(\.endpoint) == ["/todos/\(event.id)/mark_as_done"])
    }

    @Test func pendingReviewRequestsAcrossHeadsBecomeOneCurrentReviewAction() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        _ = await router.process([todo(10)], host: target.host, username: target.username, managed: [target])
        let file = f.root.appending(path: "mr")
        let updated = f.gitlab.text(file.lastPathComponent)
            .replacingOccurrences(of: String(repeating: "a", count: 40), with: String(repeating: "b", count: 40))
        try updated.store(in: f.gitlab, as: file.lastPathComponent)
        _ = await router.process([todo(20)], host: target.host, username: target.username, managed: [target])
        try #require(f.settings.mrActionIntents.count == 1)
        #expect(f.settings.mrActionIntents[0].todoIDs == [10, 20])
        #expect(f.settings.mrActionIntents[0].headSHA == String(repeating: "b", count: 40))
    }

    @Test func unknownEventOnManagedMRRemainsUnreadWhileKnownEventRoutes() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true })
        let known = todo(), unknown = todo(20, action: .unknown("new_event"))
        let acknowledged = await router.process([known, unknown], host: target.host, username: target.username, managed: [target])
        #expect(acknowledged == [known.id])
        #expect(f.settings.mrActionIntents.flatMap(\.todoIDs) == [known.id])
        let calls = f.gitlab.text("acks")
        #expect(!calls.contains("/20/"))
    }

    @Test func automaticAdoptionRequiresEnabledHandlerReadyCLIAndUnpausedScope() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let readiness = Readiness()
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { readiness.ready }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [])
        #expect(f.settings.mrActionIntents.isEmpty)
        f.settings.automation.reviewRequested.isEnabled = true
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [])
        #expect(f.settings.mrActionIntents.isEmpty)
        readiness.ready = true
        f.settings.automation.scope[target] = .paused
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [])
        #expect(f.settings.mrActionIntents.isEmpty)
        f.settings.automation.scope[target] = .inherit
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [])
        var restoredScope = SettingsManager(defaults: f.defaults).automation.scope
        #expect(restoredScope.isManaged(target))
        #expect(MRAutomationControl.summary(restoredScope, target: target, isDraft: false)
            == .init(active: true, source: .global, choice: .inherit))
        restoredScope.setEnabled(false, for: target.repository)
        #expect(MRAutomationControl.summary(restoredScope, target: target, isDraft: false)
            == .init(active: false, source: .repository, choice: .inherit))
        try #require(f.settings.mrActionIntents.count == 1)
        #expect(launches == 1)
        #expect(f.settings.mrActionIntents[0].state == .running)
    }

    @Test func acknowledgementFailureAndCompletedWorkerNeverReplayAcceptedEvent() async throws {
        let f = try fixture(acknowledgementFails: true); defer { f.cleanup() }
        var launches = 0
        f.settings.automation.reviewRequested.isEnabled = true
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        let event = todo()
        #expect(await router.process([event], host: target.host, username: target.username, managed: [target]).isEmpty)
        #expect(f.settings.routedMRTodoReceipts.count == 1)
        try #require(f.settings.mrActionIntents.count == 1)
        f.settings.mrActionIntents[0].state = .completed; f.settings.save()
        f.gitlab.remove("fail-ack")
        let restored = SettingsManager(defaults: f.defaults)
        let restarted = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        let acknowledged = await restarted.process([event], host: target.host, username: target.username, managed: [target])
        #expect(acknowledged == [event.id])
        #expect(restored.mrActionIntents.count == 1)
        #expect(launches == 1)
    }

    @Test func discussionMentionNeedsLiveUnresolvedFeedbackEvenWhenTargetAuthorIsMissing() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let event = todo(action: .mentioned, linked: true)
        #expect(await router.process([event], host: target.host, username: target.username, managed: []).isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
        try #"[{"id":"d","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"resolvable":true,"resolved":false,"body":"Please fix this."}]}]"#
            .store(in: f.gitlab, as: "discussions")
        let acknowledged = await router.process([event], host: target.host, username: target.username, managed: [])
        #expect(acknowledged == [event.id])
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.kind == .followUp)
        #expect(intent.noteIDs == [42])
    }
    @Test func manuallyAcceptedEventsRemainDurableWithoutAnAutomaticEventBanner() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        var banners = 0
        router.onAcceptedIntent = { _ in banners += 1 }
        let received = await router.process([todo()], host: target.host, username: target.username,
                                            managed: [target], automatically: false)
        #expect(received == [10])
        try #require(f.settings.mrActionIntents.count == 1)
        #expect(banners == 0)
    }

    @Test func acceptedEventBannerFollowsDurableIntentAndDoesNotRepeatOnAcknowledgementRetries() async throws {
        let f = try fixture(acknowledgementFails: true); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        var acceptedIDs: [UUID] = []
        router.onAcceptedIntent = { intent in
            #expect(SettingsManager(defaults: f.defaults).mrActionIntents.contains { $0.id == intent.id })
            acceptedIDs.append(intent.id)
        }
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        #expect(acceptedIDs.count == 1)
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        #expect(acceptedIDs.count == 1)
        f.gitlab.remove("fail-ack")
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        #expect(acceptedIDs.count == 1)
    }

    @Test func submittedReviewWithoutOpenFeedbackRefreshesOwnedMRAndAcknowledgesEvent() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let event = todo(action: .reviewSubmitted)
        let acknowledged = await router.process([event], host: target.host, username: target.username, managed: [])
        #expect(acknowledged == [event.id])
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.kind == .refresh)
        #expect(intent.state == .completed)
        #expect(SettingsManager(defaults: f.defaults).mrActionIntents.first?.sourceEvents == [event.feedbackIdentity])
    }

    @Test func submittedGeneralReviewRefreshesBeforeSharedSemanticAssessment() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try #"[{"id":"general","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"resolvable":false,"body":"Please also check the documented edge case."}]}]"#
            .store(in: f.gitlab, as: "discussions")
        f.settings.automation.authorFeedback.isEnabled = true
        var launchedNotes: Set<Int> = []
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            launchedNotes = intent.noteIDs; return UUID()
        })
        let event = todo(action: .reviewSubmitted)
        let acknowledged = await router.process([event], host: target.host, username: target.username, managed: [])
        #expect(acknowledged == [event.id])
        #expect(f.settings.mrActionIntents.first?.kind == .refresh)
        #expect(f.settings.mrActionIntents.first?.state == .completed)
        #expect(launchedNotes.isEmpty)
    }

    @Test func submittedReviewOnManagedForeignMRRefreshesWithoutAuthorFollowUp() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let event = todo(action: .reviewSubmitted)
        #expect(await router.process([event], host: target.host, username: target.username, managed: [target]) == [event.id])
        #expect(f.settings.mrActionIntents.first?.kind == .refresh)
    }

    @Test func failedReviewEvidenceReadKeepsEventUnreadWithoutDurableAcceptance() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try "unavailable".store(in: f.gitlab, as: "discussions")
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        #expect(await router.process([todo(action: .reviewSubmitted)], host: target.host, username: target.username, managed: []).isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
        #expect(!f.gitlab.has("acks"))
    }

    @Test func newEventDuringRunningReviewRemainsASeparatePendingAction() async throws {
        let f = try fixture(); defer { f.cleanup() }
        var launches = 0
        var activeJob: UUID?
        f.settings.automation.reviewRequested.isEnabled = true
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            launches += 1
            let id = UUID(); activeJob = id
            f.settings.assistantHandoffs.append(.init(id: id,
                key: .init(assistant: .codex, work: .init(host: intent.target.host, projectID: 7, iid: 11),
                           username: "me", workspace: "", access: .gitLabRead), title: "Review", prompt: "Review",
                createdAt: Date(), allowsPush: false, feedbackTodos: intent.sourceEvents,
                execution: .init(state: .running), workflow: .review, expectedHeadSHA: intent.headSHA))
            return id
        })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        _ = await router.process([todo(20)], host: target.host, username: target.username, managed: [target])
        try #require(f.settings.mrActionIntents.count == 2)
        #expect(f.settings.mrActionIntents[0].jobID == activeJob)
        #expect(f.settings.mrActionIntents[1].state == .pending)
        #expect(f.settings.mrActionIntents[1].jobID == nil)
        #expect(launches == 1)
    }

    @Test func legacyAttemptIsReceivedButRequiresExplicitManualRun() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let event = todo()
        f.settings.automation.reviewRequested.isEnabled = true
        f.settings.automationAttemptReceipts.insert(.init(host: target.host, username: target.username, todoID: event.id))
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        _ = await router.process([event], host: target.host, username: target.username, managed: [target])
        try #require(f.settings.mrActionIntents.count == 1)
        #expect(f.settings.mrActionIntents[0].state == .failed)
        #expect(launches == 0)
        await router.run(f.settings.mrActionIntents[0].id, manual: true)
        #expect(launches == 1)
    }

    @Test func mismatchedLiveMergeRequestIdentityRemainsUnread() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let file = f.root.appending(path: "mr")
        let decoded = try JSONSerialization.jsonObject(with: f.gitlab.data(file.lastPathComponent))
        var object = try #require(decoded as? [String: Any])
        object["web_url"] = "https://another.example.test/team/repo/-/merge_requests/11"
        try JSONSerialization.data(withJSONObject: object).store(in: f.gitlab, as: file.lastPathComponent)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let ack = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        #expect(ack.isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
        #expect(!f.gitlab.has("acks"))
    }

    @Test func interruptedRunWithUnboundIntentIsNeverAutomaticallyReplayed() async throws {
        let f = try fixture(); defer { f.cleanup() }
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        let intent = try #require(f.settings.mrActionIntents.first)
        f.settings.assistantHandoffs.append(.init(id: UUID(),
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                       username: "me", workspace: "", access: .gitLabRead), title: "Review", prompt: "Review",
            createdAt: Date(), allowsPush: false, feedbackTodos: intent.sourceEvents,
            execution: .init(state: .interrupted), workflow: .review, expectedHeadSHA: intent.headSHA))
        f.settings.automation.reviewRequested.isEnabled = true
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(launches == 0)
        #expect(f.settings.mrActionIntents[0].state == .failed)
        await router.run(intent.id, manual: true)
        #expect(launches == 1)
    }

    @Test func interruptedReviewOnAnOlderCommitExplainsWhyTheLatestRevisionNeedsReview() async throws {
        // given
        let f = try fixture(); defer { f.cleanup() }
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("mr"))
        let oldHead = String(repeating: "b", count: 40)
        let rawError = String(describing: CancellationError())
        let job = AssistantAutomationRunner.Handoff(id: UUID(),
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                username: target.username, workspace: "", access: .gitLabRead),
            title: "Review", prompt: "Review", createdAt: Date(), allowsPush: false,
            execution: .init(state: .interrupted, error: rawError), taskPrompt: "Review",
            mergeRequestURL: request.webURL, workflow: .review, manual: false, expectedHeadSHA: oldHead)
        let intent = MRTodoIntent(id: UUID(), target: target, kind: .review, state: .failed,
            todoIDs: [], noteIDs: [], sourceEvents: [], request: request, headSHA: oldHead,
            jobID: job.id, error: rawError, updatedAt: Date())
        f.settings.assistantHandoffs = [job]
        f.settings.mrActionIntents = [intent]
        let item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 7, iid: 11),
            title: request.title, url: request.webURL, mergeRequest: request)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true },
            launcher: { replacement, manual in
                #expect(manual && replacement.headSHA == request.sha)
                return UUID()
            })

        // when
        let action = try #require(MRHumanAction(row: .init(item: item, latestJob: job, intents: [intent]), assistantReady: true))
        await router.refreshCompletionEvidence(host: target.host, username: target.username)

        // then
        let explanation = String(localized: .MRHumanAction.mrHumanActionReviewInterruptedHeadChanged)
        #expect(action.explanation == explanation)
        #expect(action.retryIntent?.id == intent.id)
        #expect(f.settings.mrActionIntents.first?.error == explanation)
        #expect(f.settings.mrActionIntents.first?.jobID == job.id)
        await router.run(intent.id, manual: true)
        #expect(f.settings.mrActionIntents.first?.state == .running)
        #expect(f.settings.mrActionIntents.first?.headSHA == request.sha)
    }

    @Test(arguments: ["enabled", "paused", "overridden", "stopped", "older", "newer", "missing", "linked", "other-owner"])
    func rejectedReviewGetsOneRecoveryAfterItsDraftIsPublished(_ scenario: String) async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        f.settings.automation.workflowRules[.reviewUpdate].mode = .assistant
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("mr"))
        let oldHead = String(repeating: "b", count: 40)
        let job = AssistantAutomationRunner.Handoff(id: UUID(),
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                username: target.username, workspace: "", access: .gitLabRead),
            title: "Review", prompt: "Review", createdAt: Date(), allowsPush: false,
            execution: .init(state: .succeeded, cancellationOrigin: scenario == "stopped" ? .user : nil),
            taskPrompt: "Review", mergeRequestURL: request.webURL,
            workflow: .review, manual: false, expectedHeadSHA: oldHead)
        f.settings.assistantHandoffs = [job]
        let intent = MRTodoIntent(id: UUID(), target: target, kind: .review, state: .running,
            todoIDs: [], noteIDs: [], sourceEvents: [], request: request, headSHA: oldHead,
            jobID: job.id, updatedAt: Date())
        f.settings.mrActionIntents = [intent]
        if scenario == "paused" { f.settings.automation.scope[target] = .paused }
        if scenario == "overridden" { f.settings.automation.workflowRules[.reviewUpdate].mode = .notify }
        if scenario == "other-owner" { f.settings.assistantHandoffs[0].accountUserID = 8 }
        if ["older", "newer", "missing", "linked"].contains(scenario) {
            let linked = scenario == "linked" ? job.id : UUID()
            let date = job.createdAt.addingTimeInterval(scenario == "newer" ? 1 : -1)
            let event = MergeWorkflowEvent(kind: .reviewUpdate, mergeRequest: request, identity: "re-review", context: "Re-review")
            f.settings.workflowActivity = [.init(id: "re-review", event: event, createdAt: date,
                host: target.host, user: .init(id: 1, username: target.username), state: .waitingForAssistant, assistantJobID: linked)]
            if linked != job.id, scenario != "missing" {
                f.settings.assistantHandoffs.append(.init(id: linked, key: job.key, title: "Re-review", prompt: "Re-review",
                    createdAt: date, allowsPush: false, execution: .init(state: .succeeded), taskPrompt: "Re-review",
                    mergeRequestURL: request.webURL, workflow: .review, manual: false, expectedHeadSHA: request.sha))
            }
        }
        var launched: [String] = []
        var replacementID: UUID?
        func poll() async {
            let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true },
                launcher: { replacement, manual in
                    #expect(!manual)
                    launched.append(replacement.headSHA)
                    let reserved = try #require(replacement.reviewRecoveryJobID)
                    #expect(f.settings.mrActionIntents.first?.reviewRecoveryJobID == reserved)
                    replacementID = reserved
                    return reserved
                })
            _ = await router.process([], host: target.host, username: target.username, managed: [target])
        }

        f.gitlab.write("drafts", #"[{"id":5,"author_id":1,"note":"Reviewed finding"}]"#)
        await poll()
        #expect(launched.isEmpty)
        f.gitlab.write("drafts", "[]")
        await poll()
        await poll()

        let currentHead = try #require(request.sha)
        let recovers = ["enabled", "older", "linked"].contains(scenario)
        #expect(launched == (recovers ? [currentHead] : []))
        #expect(f.settings.mrActionIntents.first?.jobID == (recovers ? replacementID : job.id))
        #expect(!f.gitlab.has("acks"))
    }

    @Test func missingRunAndChangedHeadSuccessBecomeVisibleFailures() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        try #require(f.settings.mrActionIntents.count == 1)
        #expect(f.settings.mrActionIntents[0].state == .failed)
        let intent = f.settings.mrActionIntents[0]
        let id = try #require(intent.jobID)
        f.settings.assistantHandoffs.append(.init(id: id,
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                       username: "me", workspace: "", access: .gitLabRead), title: "Review", prompt: "Review",
            createdAt: Date(), allowsPush: false, feedbackTodos: intent.sourceEvents, execution: .init(state: .succeeded), workflow: .review, expectedHeadSHA: intent.headSHA))
        f.settings.mrActionIntents[0].state = .running
        let file = f.root.appending(path: "mr")
        let decoded = try JSONSerialization.jsonObject(with: f.gitlab.data(file.lastPathComponent))
        var object = try #require(decoded as? [String: Any]); object["sha"] = String(repeating: "b", count: 40)
        try JSONSerialization.data(withJSONObject: object).store(in: f.gitlab, as: file.lastPathComponent)
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(f.settings.mrActionIntents[0].state == .failed)
        await router.run(intent.id, manual: true)
        #expect(launches == 2)
        #expect(f.settings.mrActionIntents[0].jobID != id)
        #expect(f.settings.mrActionIntents[0].headSHA == String(repeating: "b", count: 40))
    }

    @Test func legacyAttemptCannotBeCoalescedIntoANewAutomaticAction() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        f.settings.automationAttemptReceipts.insert(.init(host: target.host, username: target.username, todoID: 10))
        var launchedTodoIDs: Set<Int> = []
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            launchedTodoIDs.formUnion(intent.todoIDs); return UUID()
        })
        _ = await router.process([todo(20), todo(10)], host: target.host, username: target.username, managed: [target])
        try #require(f.settings.mrActionIntents.count == 2)
        #expect(launchedTodoIDs == [20])
        #expect(f.settings.mrActionIntents.first { $0.todoIDs.contains(10) }?.state == .failed)
    }

    @Test func accountChangeDuringReadinessCheckPreventsAdoptionAndAcknowledgement() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.reviewRequested.isEnabled = true
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: {
            f.glab.currentUsername = "another-account"; return true
        })
        let acknowledged = await router.process([todo()], host: target.host, username: target.username, managed: [])
        #expect(acknowledged.isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
        #expect(!f.gitlab.has("acks"))
    }

    @Test func aNewDiscussionFallbackPersistsItsAdmissionRule() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        try #"[{"id":"thread","notes":[{"id":42,"author":{"id":2,"username":"other"},"system":false,"resolvable":true,"resolved":false,"body":"Please fix this."}]}]"#.store(in: f.gitlab, as: "discussions")
        f.settings.automation.authorFeedback.isEnabled = false
        f.settings.automation.authorFeedback.runner = .assistant
        f.settings.automation.workflowRules[.newDiscussion].mode = .assistant
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            #expect(intent.workflowEventKind == .newDiscussion)
            return UUID()
        })
        _ = await router.process([todo(action: .mentioned, linked: true)], host: target.host, username: target.username, managed: [target])
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.workflowEventKind == .newDiscussion)
        #expect(SettingsManager(defaults: f.defaults).mrActionIntents.first?.workflowEventKind == .newDiscussion)
    }

    @Test("configured assistant restrictions and title placeholders survive semantic routing", arguments: [MRTodoIntent.Kind.review, .followUp])
    func configuredInstructionsArePreserved(kind: MRTodoIntent.Kind) throws {
        let f = try fixture(owned: kind == .followUp); defer { f.cleanup() }
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: f.gitlab.data("mr"))
        let event = todo(action: kind == .review ? .reviewRequested : .mentioned)
        let intent = MRTodoIntent(id: UUID(), target: target, kind: kind, state: .pending, todoIDs: [event.id], noteIDs: [],
            sourceEvents: [event.feedbackIdentity], request: request, headSHA: request.sha!, updatedAt: Date(), sourceTodo: event)
        var configuration = f.settings.automation
        let task: TodoAutomationEvent = kind == .review ? .reviewRequested : .authorFeedback
        var rule = configuration[task]
        rule.promptTemplate = "Do not push. Restrict work to {project}; inspect {url} for {actorUsername}."
        rule.titleTemplate = "{repo} !{iid}"
        if task == .reviewRequested { configuration.reviewRequested = rule }
        else { configuration.authorFeedback = rule }
        let rendered = MergeRequestTodoRouter.configuredAssistantContext(intent, configuration: configuration)
        #expect(rendered.instructions.contains("Do not push."))
        #expect(rendered.instructions.contains("Restrict work to team/repo"))
        #expect(rendered.instructions.contains(event.targetURL.absoluteString))
        #expect(rendered.instructions.contains("for other."))
        #expect(rendered.title == "repo !11")
    }

    @Test func configuredShellActionIsNotSilentlyReplacedWithGenericAI() async throws {
        let f = try fixture(); defer { f.cleanup() }
        f.settings.automation.reviewRequested.runner = .shell
        f.settings.automation.reviewRequested.command = "echo manual"
        f.settings.automation.reviewRequested.projects = "team/repo"
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        let intent = try #require(f.settings.mrActionIntents.first)
        await router.run(intent.id, manual: true)
        #expect(launches == 0)
        #expect(f.settings.mrActionIntents[0].state == .failed)
    }

    @Test func jobControlsRetryRebindsOnlyUnfinishedIntentsToReplacementRun() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        try #require(f.settings.mrActionIntents.count == 1)
        let oldID = UUID(), newID = UUID()
        f.settings.mrActionIntents[0].jobID = oldID
        f.settings.mrActionIntents[0].state = .failed
        f.settings.mrActionIntents[0].error = "Old failure"
        let original = try #require(f.settings.mrActionIntents.first)
        f.settings.mrActionIntents.append(.init(id: UUID(), target: target, kind: .review, state: .completed,
            todoIDs: [], noteIDs: [], sourceEvents: [], request: original.request, headSHA: original.headSHA,
            jobID: oldID, updatedAt: Date()))
        let replacement = AssistantAutomationRunner.Handoff(id: newID,
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                       username: "me", workspace: "", access: .gitLabRead), title: "Retry", prompt: "Retry",
            createdAt: Date(), allowsPush: false, execution: .init(state: .queued), expectedHeadSHA: "new-head")
        router.rebindJob(oldID: oldID, replacement: replacement)
        #expect(f.settings.mrActionIntents[0].jobID == newID)
        #expect(f.settings.mrActionIntents[0].state == .running)
        #expect(f.settings.mrActionIntents[0].headSHA == "new-head")
        #expect(f.settings.mrActionIntents[0].error == nil)
        #expect(f.settings.mrActionIntents[1].jobID == oldID)
        #expect(f.settings.mrActionIntents[1].state == .completed)
    }

    @Test func failedPipelineLaunchWithoutJobIDCanExplicitlyReacquireItsReceipt() throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        let file = f.root.appending(path: "mr")
        let decoded = try JSONSerialization.jsonObject(with: f.gitlab.data(file.lastPathComponent))
        var object = try #require(decoded as? [String: Any])
        object["head_pipeline"] = ["id": 100, "project_id": 7, "sha": String(repeating: "a", count: 40), "status": "failed"]
        let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: object))
        var intent = MRTodoIntent(id: UUID(), target: target, kind: .pipeline, state: .pending, todoIDs: [], noteIDs: [],
            sourceEvents: [], request: request, headSHA: request.sha!, updatedAt: Date())
        let detector = ExistingPipelineWorkDetector(directory: f.root.appending(path: "claims"))
        let firstClaim = try MergeRequestTodoRouter.reservePipeline(for: intent, manual: true, detector: detector)
        let first = try #require(firstClaim)
        try detector.finishHandoff(for: first)
        intent.state = .failed
        #expect(intent.jobID == nil)
        let retryClaim = try MergeRequestTodoRouter.reservePipeline(for: intent, manual: true, detector: detector)
        let retry = try #require(retryClaim)
        #expect(retry.reservationID != first.reservationID)
        try detector.finishHandoff(for: retry)
    }

    @Test("live GitLab resolution clears local actions while retaining failed execution history", arguments: [MRTodoIntent.Kind.review, .pipeline, .conflict])
    func resolvedLiveStateClearsFailedIntent(kind: MRTodoIntent.Kind) async throws {
        let f = try fixture(owned: kind != .review); defer { f.cleanup() }
        let file = f.root.appending(path: "mr")
        let decoded = try JSONSerialization.jsonObject(with: f.gitlab.data(file.lastPathComponent))
        var object = try #require(decoded as? [String: Any])
        if kind == .pipeline { object["head_pipeline"] = ["id": 100, "project_id": 7, "sha": String(repeating: "a", count: 40), "status": "failed"] }
        if kind == .conflict { object["has_conflicts"] = true }
        try JSONSerialization.data(withJSONObject: object).store(in: f.gitlab, as: file.lastPathComponent)
        let action: ActionName = kind == .pipeline ? .buildFailed : (kind == .conflict ? .unmergeable : .reviewRequested)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        _ = await router.process([todo(action: action)], host: target.host, username: target.username, managed: [target])
        let intent = try #require(f.settings.mrActionIntents.first)
        let jobID = UUID()
        f.settings.mrActionIntents[0].jobID = jobID
        f.settings.mrActionIntents[0].state = .failed
        f.settings.assistantHandoffs.append(.init(id: jobID,
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                       username: "me", workspace: "", access: .gitLabRead), title: "Failed", prompt: "Failed",
            createdAt: Date(), allowsPush: false, execution: .init(state: .failed), expectedHeadSHA: intent.headSHA))
        if kind == .pipeline { object["head_pipeline"] = ["id": 100, "project_id": 7, "sha": String(repeating: "a", count: 40), "status": "success"] }
        else if kind == .conflict { object["has_conflicts"] = false }
        else { object["state"] = "closed" }
        try JSONSerialization.data(withJSONObject: object).store(in: f.gitlab, as: file.lastPathComponent)
        _ = await router.process([], host: target.host, username: target.username, managed: [target])
        #expect(f.settings.mrActionIntents[0].state == .completed)
        #expect(f.settings.assistantHandoffs[0].execution?.state == .failed)
    }

    @Test func ownedFailedPipelineTabEventRoutesToCanonicalMRAction() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        let file = f.root.appending(path: "mr")
        var request = try #require(JSONSerialization.jsonObject(with: f.gitlab.data(file.lastPathComponent)) as? [String: Any])
        request["head_pipeline"] = ["id": 99, "project_id": 7, "status": "failed", "sha": String(repeating: "a", count: 40)]
        try JSONSerialization.data(withJSONObject: request).store(in: f.gitlab, as: file.lastPathComponent)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let event = todo(action: .buildFailed, suffix: "/pipelines")

        let acknowledged = await router.process([event], host: target.host, username: target.username, managed: [])

        #expect(acknowledged == [event.id])
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.kind == .pipeline)
        #expect(intent.request.webURL.absoluteString == "https://gitlab.example.test/team/repo/-/merge_requests/11")
        #expect(intent.state == .pending)
    }

    @Test(arguments: ["/pipelines/extra", "/pipelines/pipelines", "/notes"])
    func pipelineEventWithUnexpectedAdditionalPathStaysUnread(suffix: String) async throws {
        let f = try fixture(); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let acknowledged = await router.process([todo(suffix: suffix)], host: target.host,
            username: target.username, managed: [target])
        #expect(acknowledged.isEmpty && f.settings.mrActionIntents.isEmpty)
        #expect(!f.gitlab.has("acks"))
    }

    @Test(arguments: ["https://other.example.test/team/repo/-/merge_requests/11/pipelines",
                      "https://gitlab.example.test/team/repo/-/merge_requests/12/pipelines"])
    func pipelineEventWithDifferentHostOrIIDStaysUnread(address: String) async throws {
        let f = try fixture(); defer { f.cleanup() }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let url = try #require(URL(string: address))
        let event = todo(url: url)
        #expect(await router.process([event], host: target.host, username: target.username, managed: [target]).isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
    }

    @Test func newEventCannotCoalesceIntoUnboundIntentWithAnInterruptedAttempt() async throws {
        let f = try fixture(); defer { f.cleanup() }
        var launchedIDs: Set<Int> = []
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            launchedIDs.formUnion(intent.todoIDs); return UUID()
        })
        _ = await router.process([todo(10)], host: target.host, username: target.username, managed: [target])
        let original = try #require(f.settings.mrActionIntents.first)
        f.settings.assistantHandoffs.append(.init(id: UUID(),
            key: .init(assistant: .codex, work: .init(host: target.host, projectID: 7, iid: 11),
                       username: "me", workspace: "", access: .gitLabRead), title: "Interrupted", prompt: "Interrupted",
            createdAt: Date(), allowsPush: false, feedbackTodos: original.sourceEvents,
            execution: .init(state: .interrupted), expectedHeadSHA: original.headSHA))
        f.settings.automation.reviewRequested.isEnabled = true
        _ = await router.process([todo(20)], host: target.host, username: target.username, managed: [target])
        try #require(f.settings.mrActionIntents.count == 2)
        #expect(f.settings.mrActionIntents[0].state == .failed)
        #expect(launchedIDs == [20])
    }

    @Test func explicitRoutingPassWaitsForAnAlreadyRunningRefresh() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let gate = ProbeGate()
        f.settings.automation.reviewRequested.isEnabled = true
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: {
            if !gate.entered { return await gate.wait() }
            return false
        })
        let refresh = Task { await router.process([todo(10)], host: target.host, username: target.username, managed: []) }
        defer { gate.release(); refresh.cancel() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !gate.entered, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(gate.entered)
        let explicit = Task { await router.process([todo(20)], host: target.host, username: target.username, managed: [target]) }
        try await Task.sleep(for: .milliseconds(10))
        gate.release()
        _ = await refresh.value
        let received = await explicit.value
        #expect(received == [20])
        #expect(f.settings.mrActionIntents.contains { $0.todoIDs.contains(20) })
    }

    @Test func ignoringMRWhileManualLaunchAwaitsCancelsTheReturnedJob() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let jobID = UUID()
        var cancelled: UUID?
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, _ in
            f.settings.ignoredMergeRequests.insert(intent.target)
            return jobID
        }, cancelJob: { id, _ in cancelled = id })
        _ = await router.process([todo()], host: target.host, username: target.username, managed: [target])
        let intentID = try #require(f.settings.mrActionIntents.first).id
        await router.run(intentID, manual: true)
        #expect(cancelled == jobID)
        #expect(f.settings.mrActionIntents[0].state == .failed)
        #expect(f.settings.mrActionIntents[0].jobID == jobID)
    }

    @Test func newEventDoesNotCoalesceWhileTheOriginalActionIsAwaitingLaunch() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let gate = ProbeGate()
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            _ = await gate.wait(); return UUID()
        })
        _ = await router.process([todo(10)], host: target.host, username: target.username, managed: [target])
        let originalID = try #require(f.settings.mrActionIntents.first).id
        let manual = Task { await router.run(originalID, manual: true) }
        for _ in 0..<100 where !gate.entered { try await Task.sleep(for: .milliseconds(2)) }
        #expect(gate.entered)
        _ = await router.process([todo(20)], host: target.host, username: target.username, managed: [target])
        gate.release()
        await manual.value
        try #require(f.settings.mrActionIntents.count == 2)
        #expect(f.settings.mrActionIntents[0].todoIDs == [10])
        #expect(f.settings.mrActionIntents[1].todoIDs == [20])
        #expect(f.settings.mrActionIntents[1].jobID == nil)
    }

    @Test func cancellingAQueuedRoutingPassDoesNotBlockLaterPasses() async throws {
        let f = try fixture(); defer { f.cleanup() }
        let gate = ProbeGate()
        f.settings.automation.reviewRequested.isEnabled = true
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: {
            if !gate.entered { return await gate.wait() }
            return false
        })
        let refresh = Task { await router.process([todo(10)], host: target.host, username: target.username, managed: []) }
        for _ in 0..<100 where !gate.entered { try await Task.sleep(for: .milliseconds(2)) }
        let cancelled = Task { await router.process([todo(20)], host: target.host, username: target.username, managed: [target]) }
        try await Task.sleep(for: .milliseconds(10))
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        #expect(cancelledResult.isEmpty)
        gate.release()
        _ = await refresh.value
        let next = await router.process([todo(30)], host: target.host, username: target.username, managed: [target])
        #expect(next == [30])
    }

    @Test func mismatchedPipelineSHAIsReceivedAsRefreshWithoutStartingWork() async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        let file = f.root.appending(path: "mr")
        let decoded = try JSONSerialization.jsonObject(with: f.gitlab.data(file.lastPathComponent))
        var request = try #require(decoded as? [String: Any])
        request["head_pipeline"] = ["id": 99, "project_id": 7, "status": "failed", "sha": String(repeating: "b", count: 40)]
        try JSONSerialization.data(withJSONObject: request).store(in: f.gitlab, as: file.lastPathComponent)
        var launches = 0
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { _, _ in
            launches += 1; return UUID()
        })
        let event = todo(action: .buildFailed, suffix: "/pipelines")
        let acknowledged = await router.process([event], host: target.host, username: target.username, managed: [])
        #expect(acknowledged == [event.id])
        let intent = try #require(f.settings.mrActionIntents.first)
        #expect(intent.kind == .refresh)
        #expect(intent.state == .completed)
        #expect(intent.jobID == nil)
        #expect(launches == 0)
    }

    @Test("pipeline events without a usable source SHA remain unread", arguments: [false, true])
    func missingPipelineSHARemainsUnknown(includeEmptySHA: Bool) async throws {
        let f = try fixture(owned: true); defer { f.cleanup() }
        let file = f.root.appending(path: "mr")
        let decoded = try JSONSerialization.jsonObject(with: f.gitlab.data(file.lastPathComponent))
        var request = try #require(decoded as? [String: Any])
        var pipeline: [String: Any] = ["id": 99, "status": "failed"]
        if includeEmptySHA { pipeline["sha"] = "" }
        request["head_pipeline"] = pipeline
        try JSONSerialization.data(withJSONObject: request).store(in: f.gitlab, as: file.lastPathComponent)
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { false })
        let acknowledged = await router.process([todo(action: .buildFailed, suffix: "/pipelines")],
                                                host: target.host, username: target.username, managed: [target])
        #expect(acknowledged.isEmpty)
        #expect(f.settings.mrActionIntents.isEmpty)
    }

}

extension MergeRequestTodoRoutingTests {
    private func setPipeline(_ status: String, in fixture: Fixture) throws {
        let contents = try JSONSerialization.jsonObject(with: fixture.gitlab.data("mr"))
        var request = try #require(contents as? [String: Any])
        request["head_pipeline"] = ["id": 99, "project_id": 7, "status": status,
            "sha": String(repeating: "a", count: 40), "ref": "feature"]
        try JSONSerialization.data(withJSONObject: request).store(in: fixture.gitlab, as: "mr")
    }

    private func enablePipelineActions(_ fixture: Fixture) throws {
        fixture.settings.automation.applyPreset(.full, for: .codex)
        fixture.settings.automation.scope[target] = .active
        fixture.settings.automation.workflowRules[.pipelineFailure].mode = .assistant
        fixture.settings.glabPath = fixture.glab.glabPath
        try #require(fixture.settings.save())
        try setPipeline("failed", in: fixture)
        let base = try #require(fixture.gitlab.handler)
        fixture.gitlab.handler = { call in
            if call.arguments == ["config", "get", "host"] { return InMemoryGitLab.output(self.target.host) }
            if call.arguments == ["auth", "status"] { return InMemoryGitLab.output(error: "Logged in to \(self.target.host) as me") }
            if call.endpoint == "/projects/7" { return InMemoryGitLab.output(#"{"default_branch":"main"}"#) }
            if call.endpoint.contains("/merge_requests?") || call.endpoint.contains("/blocks?") || call.endpoint.contains("/diffs?") {
                return InMemoryGitLab.output("[]")
            }
            return try await base(call)
        }
    }

    @Test(arguments: [AssistantJobExecution.State.failed, .blocked], [true, false])
    func routedDiagnosisFinishesAfterRestartAndOnlyGreenCIRetiresTheFailure(
        _ result: AssistantJobExecution.State, green: Bool
    ) async throws {
        let f = try fixture(owned: true)
        defer { f.cleanup() }
        try enablePipelineActions(f)
        let event = todo(action: .buildFailed, suffix: "/pipelines")
        let detector = ExistingPipelineWorkDetector(directory: f.root.appending(path: "claims"))
        let coordinator = AssistantJobCoordinator(healthStore: AssistantCLIHealthStore(defaults: f.defaults), execute: { _, _ in
            if result == .failed { throw CocoaError(.fileReadUnknown) }
            return .init(result: .init(status: .blocked, summary: "CI", blocker: "Still red"), output: "")
        })
        coordinator.onFinished = { job in
            if let key = job.pipelineReservation { try? detector.finishHandoff(for: key) }
        }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: { intent, manual in
            let reservation = try MergeRequestTodoRouter.reservePipeline(for: intent, manual: manual, detector: detector)
            let handoff = try await AssistantAutomationRunner.launch(.codex, title: "CI", mergeRequestURL: intent.request.webURL,
                prompt: AssistantAutomationRunner.TaskIntent.routedPipeline, workspace: "", access: .configuredTools,
                work: .init(host: intent.target.host, projectID: 7, iid: 11), username: "me", settings: f.settings,
                pipelineReservation: reservation, feedbackNoteIDs: intent.noteIDs.sorted(), feedbackTodos: intent.sourceEvents,
                mrWorkflow: .followUp, manual: manual, jobCoordinator: coordinator, glab: f.glab.freshSession(), taskIntent: .pipelineDiagnosis)
            return handoff.id
        })
        let accepted = await router.process([event], host: target.host, username: target.username, managed: [target])
        try #require(accepted == [event.id])
        await coordinator.waitForTermination()
        let job = try #require(f.settings.assistantHandoffs.first)
        try #require(job.feedbackTodos == [event.feedbackIdentity] && job.pipelineReservation != nil)
        try #require(job.execution?.state == result && job.expectedHeadSHA == String(repeating: "a", count: 40))

        if green { try setPipeline("success", in: f) }
        let restored = SettingsManager(defaults: f.defaults)
        let resumed = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { false })
        await resumed.refreshCompletionEvidence(host: target.host, username: "me")
        let intent = try #require(restored.mrActionIntents.first)
        let live = try await f.glab.fetchMergeRequest(projectID: 7, iid: 11, host: target.host)
        let unfinished = AssistantJobExecution.hasUnfinishedWork(in: restored.assistantHandoffs, for: job.key.work,
            username: "me", currentRequest: live)

        #expect(intent.state == (green ? .completed : .failed))
        #expect(unfinished == !green)
        #expect(restored.assistantHandoffs.map(\.execution?.state) == [result])
        #expect(f.gitlab.requests.filter { $0.method != "GET" }.map(\.endpoint) == ["/todos/\(event.id)/mark_as_done"])
    }
}

extension MergeRequestTodoRoutingTests {
    @Test(arguments: ["/user", "/projects/7/pipelines/99", "/projects/7/repository/branches/feature"])
    func acknowledgedPipelineIntentSurvivesATransientReadBeforeDispatch(_ endpoint: String) async throws {
        let f = try fixture(owned: true)
        defer { f.cleanup() }
        try enablePipelineActions(f)
        let event = todo(action: .buildFailed, suffix: "/pipelines")
        let base = try #require(f.gitlab.handler)
        var interrupted = false
        f.gitlab.handler = { call in
            if !interrupted, f.gitlab.has("acks"), call.method == "GET", call.endpoint == endpoint {
                interrupted = true
                return InMemoryGitLab.output(error: "HTTP 503 Service Unavailable", code: 1)
            }
            return try await base(call)
        }
        var launches = 0
        let launcher: MergeRequestTodoRouter.Launcher = { intent, manual in
            #expect(!manual && intent.kind == .pipeline)
            launches += 1
            return UUID()
        }
        let router = MergeRequestTodoRouter(settings: f.settings, glab: f.glab, canAutomate: { true }, launcher: launcher)
        let accepted = await router.process([event], host: target.host, username: target.username, managed: [target])
        try #require(accepted == [event.id] && interrupted && launches == 0)
        let restored = SettingsManager(defaults: f.defaults)
        try #require(restored.mrActionIntents.first?.state == .pending)
        let restarted = MergeRequestTodoRouter(settings: restored, glab: f.glab, canAutomate: { true }, launcher: launcher)
        _ = await restarted.process([], host: target.host, username: target.username, managed: [target])
        _ = await restarted.process([], host: target.host, username: target.username, managed: [target])

        #expect(launches == 1)
        #expect(f.gitlab.requests.filter { $0.method != "GET" }.map(\.endpoint) == ["/todos/\(event.id)/mark_as_done"])
    }
}
