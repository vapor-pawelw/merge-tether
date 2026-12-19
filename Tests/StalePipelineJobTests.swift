import Foundation
import Testing
@testable import MergeTether

@MainActor
struct StalePipelineJobTests {
    private static let sha = String(repeating: "a", count: 40)
    private static let host = "gitlab.example.test"

    private func request(status: String = "success", pipelineID: Int = 10, head: String = Self.sha,
                         host: String = Self.host) throws -> GitLabMergeRequest {
        try JSONDecoder().decode(GitLabMergeRequest.self, from: Data("""
            {"project_id":7,"iid":11,"author":{"id":1,"username":"me","name":"Me"},
             "title":"Fixture","web_url":"https://\(host)/team/repo/-/merge_requests/11",
             "state":"opened","draft":false,"sha":"\(head)","source_branch":"feature","target_branch":"main","labels":[],
             "head_pipeline":{"id":\(pipelineID),"project_id":7,"status":"\(status)","sha":"\(head)"}}
            """.utf8))
    }

    private func job(host: String = Self.host, createdAt: Date = Date(timeIntervalSince1970: 80)) -> AssistantAutomationRunner.Handoff {
        .init(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: host, projectID: 7, iid: 11), username: "me", workspace: "", access: .gitLabRead),
            title: "Pipeline diagnosis", prompt: "Diagnose the failed pipeline", createdAt: createdAt, allowsPush: false,
            pipelineReservation: .init(host: host, projectID: 7, mergeRequestIID: 11, pipelineID: 10),
            execution: .init(state: .blocked, blocker: "Pipeline 10 failed"), taskPrompt: "Diagnose pipeline 10",
            mergeRequestURL: URL(string: "https://\(host)/team/repo/-/merge_requests/11"), workflow: .followUp,
            expectedHeadSHA: Self.sha)
    }

    private func projection(_ catalog: GitLabMergeRequest, jobs: [AssistantAutomationRunner.Handoff],
                            intents: [MRTodoIntent] = [], details: GitLabMergeRequest? = nil,
                            checkedAt: TimeInterval = 200) throws -> (MergeRequestBoardSnapshot.Row, UserAttentionSnapshot) {
        let account = GitLabAccountSession(host: Self.host, username: "me", revision: 1)
        let item = MergeRequestAttentionMonitor.Item(id: catalog.mergeRequestID, title: catalog.title, url: catalog.webURL,
            catalogIssues: MergeRequestAttentionMonitor.CatalogIssue.observed(in: catalog),
            mergeRequest: catalog, isAuthored: true)
        var input = MRBoardProjector.Input(account: account)
        input.attention = .init(host: account.host, username: account.username, revision: account.revision,
            evidence: [item], attention: item.needsAttention ? [item] : [], catalog: [item])
        input.automation.applyPreset(.manual, for: .codex)
        input.assistantReady = true
        input.reviewAssistantReady = true
        input.handoffs = jobs
        input.intents = intents
        input.pipelineEvidence = [details].compactMap { $0 }
        input.pipelineEvidenceCheckedAt = Date(timeIntervalSince1970: checkedAt)
        let projector = MRBoardProjector(input: input)
        let presenter = BoardAttentionPresenter()
        presenter.updateAttention(projector.pendingUserAttention)
        let snapshot = presenter.userAttention(account: account)
        return (try #require(projector.board(humanAttention: snapshot).own.first), snapshot)
    }

    @Test(arguments: ["passedPipeline", "resolvedOtherNote", "resolvedSameNote"])
    func newObsoleteRunDoesNotConcealAnIndependentFailureThatStillBlocksMerge(_ scenario: String) throws {
        let live = try request()
        var newest = job()
        let failure = AssistantAutomationRunner.Handoff(id: UUID(), key: newest.key, title: "Fix feedback", prompt: "Fix",
            createdAt: Date(timeIntervalSince1970: 60), allowsPush: false, feedbackNoteIDs: [21],
            execution: .init(state: .failed, blocker: "Could not run tests"), taskPrompt: "Fix",
            mergeRequestURL: live.webURL, workflow: .followUp, expectedHeadSHA: Self.sha)
        var intents: [MRTodoIntent] = []
        let unresolved = scenario != "resolvedSameNote"
        if scenario != "passedPipeline" {
            newest.pipelineReservation = nil
            newest.feedbackNoteIDs = unresolved ? [22] : [21]
            newest.execution = .init(state: .feedbackResolved)
        } else {
            intents = [.init(id: UUID(), target: .init(host: Self.host, username: "me", projectID: 7, iid: 11),
                kind: .pipeline, state: .failed, todoIDs: [], noteIDs: [], sourceEvents: [], request: live, headSHA: Self.sha,
                jobID: newest.id, error: "Obsolete", updatedAt: newest.createdAt)]
        }
        let jobs = [failure, newest]
        try #require(AssistantJobExecution.hasUnfinishedWork(in: jobs, for: newest.key.work, username: "me", currentRequest: live) == unresolved)

        let (row, attention) = try projection(live, jobs: jobs, intents: intents)
        let model = MRCardPresentation(row: row, reviewingContext: .init(row: row), allowsRemoval: false, assistantReady: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(row.item, account: "me@\(Self.host)"), model: model)

        #expect(row.attentionIntents.isEmpty)
        #expect(row.intents.map(\.id) == intents.map(\.id))
        #expect(attention.hasAttention == unresolved)
        #expect(phone.needsAttention == unresolved)
        #expect(phone.detail.contains("Could not run tests") == unresolved)
        if unresolved {
            #expect(attention.items.first?.reasons == [.failedWork])
            #expect(model.humanAction?.retryJob?.id == failure.id)
        } else {
            #expect(model.humanAction == nil)
        }
    }

    @Test(arguments: ["passed", "running", "replaced", "newFailure", "outdatedRead", "wrongHead", "olderPipeline"])
    func matchingPipelineDetailsKeepBothCardsAndMenuInSyncWithoutReplacingEvidence(_ scenario: String) throws {
        let catalog = try request(status: "failed")
        let status = scenario == "running" ? "running" : scenario == "newFailure" ? "failed" : "success"
        let id = scenario == "olderPipeline" ? 9 : ["replaced", "newFailure"].contains(scenario) ? 11 : 10
        let details = try request(status: status, pipelineID: id,
            head: scenario == "wrongHead" ? String(repeating: "b", count: 40) : Self.sha)
        let (row, attention) = try projection(catalog, jobs: [job()], details: details,
            checkedAt: scenario == "outdatedRead" ? 50 : 200)
        let model = MRCardPresentation(row: row, reviewingContext: .init(row: row), allowsRemoval: false, assistantReady: true)
        let phone = RemoteBoardAdapter.presentation(RemoteBoardAdapter.card(row.item, account: "me@\(Self.host)"), model: model)
        let hasFailure = !["passed", "running", "replaced"].contains(scenario)
        let failed = String(localized: .Board.boardCompactPipelineFailed)

        #expect(row.item.failedPipeline && row.item.mergeRequest?.headPipeline?.id == 10)
        #expect(attention.hasAttention == hasFailure)
        #expect((model.humanAction != nil) == hasFailure)
        #expect(model.chips.map { String(localized: $0.title) }.contains(failed) == hasFailure)
        #expect(phone.needsAttention == hasFailure)
        #expect(phone.presentation?.chips.contains { $0.title == failed } == hasFailure)
        if scenario == "newFailure" {
            #expect(attention.items.first?.actionTokens == ["pipeline:11"])
            #expect(model.humanAction?.action == .reviewIssue)
        }
    }

    @Test(arguments: ["passed", "superseded", "running"], ["none", "draft", "feedback", "intent", "oldPipelineIntent", "independentFollowUp"])
    func freshPipelineEvidenceRetiresOnlyTheObsoleteStoppedRun(_ pipeline: String, _ independent: String) throws {
        let request = try request(status: pipeline == "passed" ? "success" : pipeline == "running" ? "running" : "failed",
                                  pipelineID: pipeline == "superseded" ? 11 : 10)
        let job = job()
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 7, iid: 11), title: request.title,
            url: request.webURL, mergeRequest: request, isAuthored: true)
        item.drafts = attentionFixtureDrafts(independent == "draft" ? 1 : 0)
        item.discussionObservation = independent == "feedback" ? .unresolvedIncoming : .resolved
        let hasIntent = ["intent", "oldPipelineIntent", "independentFollowUp"].contains(independent)
        let intents: [MRTodoIntent] = hasIntent ? [.init(id: UUID(),
            target: .init(host: Self.host, username: "me", projectID: 7, iid: 11),
            kind: independent == "oldPipelineIntent" ? .pipeline : independent == "independentFollowUp" ? .followUp : .conflict,
            state: .failed, todoIDs: [], noteIDs: [], sourceEvents: [], request: request, headSHA: Self.sha,
            jobID: independent == "intent" ? nil : job.id,
            error: "Verification failed", updatedAt: Date())] : []
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: intents)

        #expect(!row.stoppedJobNeedsAttention)
        #expect(row.needsAttention == !["none", "oldPipelineIntent"].contains(independent))
        #expect(MRHumanAction(row: row, assistantReady: true)?.action != .retryRun)
        if independent == "draft" { #expect(MRHumanAction(row: row, assistantReady: true)?.action == .reviewDrafts) }
        #expect(row.latestJob?.execution?.state == .blocked)
        #expect(row.latestJob?.execution?.blocker == "Pipeline 10 failed")
    }

    @Test(arguments: ["branch", "headRef", "mergeRef", "wrongCommit", "wrongProject"])
    func forkProgressCanBeDisplayedWithoutReleasingTheStoppedRun(_ scenario: String) throws {
        func fork(_ status: String, id: Int) throws -> GitLabMergeRequest {
            var data = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request(status: status, pipelineID: id))) as? [String: Any])
            data["source_project_id"] = 8
            data["target_project_id"] = 7
            var pipeline = try #require(data["head_pipeline"] as? [String: Any])
            pipeline["project_id"] = scenario == "wrongProject" ? 9 : 8
            pipeline["ref"] = scenario == "headRef" ? "refs/merge-requests/11/head"
                : scenario == "mergeRef" ? "refs/merge-requests/11/merge" : "feature"
            if scenario == "wrongCommit" { pipeline["sha"] = String(repeating: "b", count: 40) }
            data["head_pipeline"] = pipeline
            return try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let run = job()
        let details = try fork("running", id: 11)
        let (row, _) = try projection(fork("failed", id: 10), jobs: [run], details: details)
        let card = MRCardPresentation(row: row, reviewingContext: .init(row: row), allowsRemoval: false, assistantReady: true)
        let running = String(localized: .Board.boardCompactPipelineRunning)
        #expect(card.chips.map { String(localized: $0.title) }.contains(running) == ["branch", "headRef"].contains(scenario))
        #expect(row.stoppedJobNeedsAttention)
        #expect(AssistantJobExecution.hasUnfinishedWork(in: [run], for: run.key.work, username: "me", currentRequest: details))
    }

    @Test(arguments: ["matching", "differentHead", "differentSource", "differentTarget", "differentText",
                      "wrongAuthor", "reassigned", "wrongPipelineProject", "oldRead", "unknownRead"])
    func detailPipelineEvidenceEnrichesOnlyReconciliationWithoutReplacingCatalogOrDraftContext(_ scenario: String) throws {
        let detail = try request()
        var catalogPayload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(detail)) as? [String: Any])
        catalogPayload.removeValue(forKey: "head_pipeline")
        let catalog = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: catalogPayload))
        var evidencePayload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(detail)) as? [String: Any])
        switch scenario {
        case "differentHead": evidencePayload["sha"] = String(repeating: "b", count: 40)
        case "differentSource": evidencePayload["source_branch"] = "other-feature"
        case "differentTarget": evidencePayload["target_branch"] = "release"
        case "differentText": evidencePayload["description"] = "A different current contract"
        case "wrongAuthor": evidencePayload["author"] = ["id":2,"username":"other","name":"Other"]
        case "reassigned": evidencePayload["assignees"] = [["id":2,"username":"other","name":"Other"]]
        case "wrongPipelineProject":
            var pipeline = try #require(evidencePayload["head_pipeline"] as? [String: Any])
            pipeline["project_id"] = 42
            evidencePayload["head_pipeline"] = pipeline
        default: break
        }
        let evidence = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: evidencePayload))
        var job = job()
        job.execution?.finishedAt = Date(timeIntervalSince1970: 100)
        var catalogItem = MergeRequestAttentionMonitor.Item(id: .init(projectID: 7, iid: 11), title: catalog.title,
            url: catalog.webURL, mergeRequest: catalog, isAuthored: true)
        catalogItem.drafts = try JSONDecoder().decode([GitLabDraftNote].self,
            from: Data(#"[{"id":123,"author_id":1,"note":"Keep my draft"}]"#.utf8))
        catalogItem.requiresDiscussionRecheck = true
        catalogItem.observedDiscussionFingerprint = "current-discussions"
        let board = MergeRequestBoardSnapshot(own: [catalogItem], reviewed: [], todos: [], attention: [catalogItem],
            handoffs: [job], host: Self.host, username: "me", pipelineEvidence: [evidence],
            pipelineEvidenceCheckedAt: scenario == "unknownRead" ? nil
                : Date(timeIntervalSince1970: scenario == "oldRead" ? 50 : 200))
        let row = try #require(board.own.first)
        #expect(row.stoppedJobNeedsAttention == (scenario != "matching"))
        if scenario == "matching" { #expect(MRHumanAction(row: row, assistantReady: true)?.action == .reviewDrafts) }
        #expect(row.item.mergeRequest?.headPipeline == nil)
        #expect(row.item.mergeRequest?.sourceBranch == "feature")
        #expect(row.item.drafts.map(\.id) == [123])
        #expect(row.item.requiresDiscussionRecheck && row.item.observedDiscussionFingerprint == "current-discussions")
        #expect(row.latestJob?.execution?.state == .blocked)
    }

    @Test func passedPipelineStopsBlockingAutomationWithoutRewritingItsHistoricalRun() throws {
        let job = job()
        let current = try request()
        #expect(!AssistantJobExecution.hasUnfinishedWork(in: [job], for: job.key.work, username: "me", currentRequest: current))
        #expect(AssistantJobExecution.hasUnfinishedWork(in: [job], for: job.key.work, username: "me"))
        #expect(job.execution?.state == .blocked && job.execution?.blocker == "Pipeline 10 failed")
    }

    @Test(arguments: ["failed", "unknown", "succeeded"])
    func retiringTheNewestPipelineKeepsTheLatestRemainingIndependentWork(_ remaining: String) throws {
        let retired = job(createdAt: Date(timeIntervalSince1970: 100))
        let older = AssistantAutomationRunner.Handoff(id: UUID(), key: retired.key, title: "Independent work", prompt: "Work",
            createdAt: Date(timeIntervalSince1970: 90), allowsPush: false,
            execution: remaining == "unknown" ? nil : .init(state: remaining == "failed" ? .failed : .succeeded))
        #expect(AssistantJobExecution.hasUnfinishedWork(in: [older, retired], for: retired.key.work, username: "me",
            currentRequest: try request()) == (remaining != "succeeded"))
        #expect(older.execution?.state == (remaining == "unknown" ? nil : remaining == "failed" ? .failed : .succeeded))
    }

    @Test func aRealLatestSuccessStillCompletesItsEarlierWork() throws {
        let retired = job(createdAt: Date(timeIntervalSince1970: 100))
        let older = AssistantAutomationRunner.Handoff(id: UUID(), key: retired.key, title: "Earlier work", prompt: "Work",
            createdAt: Date(timeIntervalSince1970: 90), allowsPush: false, execution: .init(state: .failed))
        let completed = AssistantAutomationRunner.Handoff(id: UUID(), key: retired.key, title: "Completed work", prompt: "Work",
            createdAt: Date(timeIntervalSince1970: 110), allowsPush: false, execution: .init(state: .succeeded))
        #expect(!AssistantJobExecution.hasUnfinishedWork(in: [older, retired, completed], for: retired.key.work, username: "me",
            currentRequest: try request()))
    }

    @Test(arguments: ["genericFailure", "active", "mixedFeedback", "wrongHead", "wrongAccount", "wrongHost", "newerGenericFailure"])
    func unfinishedWorkFilterPreservesIndependentFailuresAndCurrentAccountHeadGuards(_ scenario: String) throws {
        var historical = job()
        if scenario == "genericFailure" { historical.pipelineReservation = nil }
        if scenario == "active" { historical.execution?.state = .running }
        if scenario == "mixedFeedback" { historical.feedbackNoteIDs = [20] }
        var current = try request(head: scenario == "wrongHead" ? String(repeating: "b", count: 40) : Self.sha,
                                  host: scenario == "wrongHost" ? "another.example.test" : Self.host)
        if scenario == "wrongAccount" {
            var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(current)) as? [String: Any])
            payload["author"] = ["id":2,"username":"other","name":"Other"]
            current = try JSONDecoder().decode(GitLabMergeRequest.self, from: JSONSerialization.data(withJSONObject: payload))
        }
        var jobs = [historical]
        if scenario == "newerGenericFailure" {
            jobs.append(.init(id: UUID(), key: historical.key, title: "Independent work", prompt: "Work",
                createdAt: Date(timeIntervalSince1970: 90), allowsPush: false,
                execution: .init(state: .failed, blocker: "Independent verification failed")))
        }
        #expect(AssistantJobExecution.hasUnfinishedWork(in: jobs, for: historical.key.work, username: "me", currentRequest: current))
    }

    @Test(arguments: ["failed", "unknown", "differentHead", "differentHost", "mixedFeedback"])
    func missingOrUnrelatedEvidenceNeverRetiresAnUnfinishedRun(_ scenario: String) throws {
        var job = job()
        var item = MergeRequestAttentionMonitor.Item(id: .init(projectID: 7, iid: 11), title: "Fixture",
            url: URL(string: "https://\(Self.host)/team/repo/-/merge_requests/11")!, isAuthored: true)
        if scenario != "unknown" {
            item.mergeRequest = try request(status: scenario == "failed" ? "failed" : "success",
                head: scenario == "differentHead" ? String(repeating: "b", count: 40) : Self.sha,
                host: scenario == "differentHost" ? "another.example.test" : Self.host)
        }
        if scenario == "mixedFeedback" { job.feedbackNoteIDs = [20] }
        let row = MergeRequestBoardSnapshot.Row(item: item, latestJob: job, intents: [])
        #expect(row.stoppedJobNeedsAttention && row.needsAttention)
    }

    @Test func failedPipelineRetryCarriesItsVerifiedHeadIntoTheReplacementAndPrompt() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "StalePipelineRetryBinding.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let host = "gitlab-\(UUID().uuidString.lowercased()).example.test"
        let old = job(host: host)
        var retryReservation: ExistingPipelineWorkDetector.Key?
        defer {
            if let reservation = retryReservation {
                try? ExistingPipelineWorkDetector().finishHandoff(for: reservation)
            }
        }
        var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request(status: "failed", host: host))) as? [String: Any])
        payload["source_project_id"] = 7
        payload["target_project_id"] = 7
        var pipeline = try #require(payload["head_pipeline"] as? [String: Any])
        pipeline["ref"] = "feature"
        payload["head_pipeline"] = pipeline
        try JSONSerialization.data(withJSONObject: payload).write(to: directory.appending(path: "request.json"))
        try JSONSerialization.data(withJSONObject: pipeline).write(to: directory.appending(path: "pipeline.json"))
        let executable = directory.appending(path: "glab")
        try Data("""
            #!/bin/sh
            case "$*" in
              'config get host') printf '%s' '\(host)' ;;
              'auth status') printf '%s' 'Logged in to \(host) as me' >&2 ;;
              'api /user '*) printf '%s' '{"id":1,"username":"me"}' ;;
              'api /projects/7/merge_requests/11 '*) cat "${0%/*}/request.json" ;;
              'api /projects/7/pipelines/10 '*) cat "${0%/*}/pipeline.json" ;;
              'api /projects/7/repository/branches/feature '*) printf '%s' '{"commit":{"id":"\(Self.sha)"}}' ;;
              *) exit 20 ;;
            esac
            """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        settings.gitLabEnabled = true
        settings.glabPath = executable
        settings.assistantHandoffs = [old]
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .blocked, summary: "Fixture worker", blocker: "No external commands"), output: "")
        })
        defer { coordinator.prepareForTermination(settings: settings) }

        let replacement = try await AssistantAutomationRunner.retry(old.id, settings: settings, jobCoordinator: coordinator)
        retryReservation = replacement.pipelineReservation

        #expect(replacement.expectedHeadSHA == Self.sha)
        #expect(replacement.prompt.contains("Expected head: \(Self.sha)"))
        #expect(settings.assistantHandoffs.first(where: { $0.id == replacement.id })?.expectedHeadSHA == Self.sha)
        #expect(settings.assistantHandoffs.first(where: { $0.id == old.id })?.execution?.state == .blocked)
    }

    @Test(arguments: ["passed", "superseded", "running", "missingPipeline", "missingPipelineID", "manual", "changedHead", "olderPipeline"])
    func retryPreflightExplainsTheCurrentPipelineWithoutStartingAWorker(_ scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "StalePipelineJobTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let host = "gitlab-\(UUID().uuidString.lowercased()).example.test"
        let request = try request(status: scenario == "passed" ? "success" : scenario == "running" ? "running"
            : scenario == "manual" ? "manual" : "failed",
            pipelineID: ["superseded", "changedHead"].contains(scenario) ? 11 : scenario == "olderPipeline" ? 9 : 10,
            head: scenario == "changedHead" ? String(repeating: "b", count: 40) : Self.sha, host: host)
        var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
        if scenario == "missingPipeline" { payload.removeValue(forKey: "head_pipeline") }
        if scenario == "missingPipelineID", var pipeline = payload["head_pipeline"] as? [String: Any] {
            pipeline.removeValue(forKey: "id")
            payload["head_pipeline"] = pipeline
        }
        try JSONSerialization.data(withJSONObject: payload).write(to: directory.appending(path: "request.json"))
        let executable = directory.appending(path: "glab")
        try Data("""
            #!/bin/sh
            case "$*" in
              'config get host') printf '%s' '\(host)' ;;
              'auth status') printf '%s' 'Logged in to \(host) as me' >&2 ;;
              'api /user '*) printf '%s' '{"id":1,"username":"me"}' ;;
              'api /projects/7/merge_requests/11 '*) cat "${0%/*}/request.json" ;;
              *) exit 20 ;;
            esac
            """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        settings.gitLabEnabled = true
        settings.glabPath = executable
        settings.assistantHandoffs = [job(host: host)]
        var ran = false
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            ran = true
            return .init(result: .init(status: .succeeded, summary: "Unexpected worker"), output: "")
        })
        do {
            _ = try await AssistantAutomationRunner.retry(settings.assistantHandoffs[0].id, settings: settings,
                                                          jobCoordinator: coordinator)
            Issue.record("A stale pipeline task must not start")
        } catch {
            if scenario == "changedHead" {
                #expect(error as? AssistantJobExecutor.ExecutionError == .headChanged)
            } else {
                let message = error.localizedDescription.lowercased()
                #expect(message.contains("pipeline"))
                let expected = scenario == "passed" ? "passed" : scenario == "superseded" ? "newer"
                    : scenario == "running" ? "running" : scenario == "manual" ? "manual" : "unknown"
                #expect(message.contains(expected))
                if scenario.hasPrefix("missing") || scenario == "olderPipeline" { #expect(!message.contains("newer")) }
                #expect(!message.contains("cli"))
            }
        }
        #expect(!ran && settings.assistantHandoffs.count == 1)
        #expect(settings.assistantHandoffs[0].execution?.state == .blocked)
    }

    @Test(arguments: ["failed", "passed", "replaced", "running", "missing", "changed-head", "changed-account",
                      "changed-pipeline-project", "recovered-during-read", "unbound-legacy"])
    func foreignPipelineRetryRequiresTheRecordedPipelineToStillBeFailed(_ scenario: String) async throws {
        let suite = "ForeignPipelineRetry.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        let host = "gitlab-\(UUID().uuidString.lowercased()).example.test"
        let url = try #require(URL(string: "https://\(host)/team/repo/-/merge_requests/11"))
        let stop = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: .codex,
            work: .init(host: host, projectID: 7, iid: 11), username: "me", workspace: "", access: .gitLabRead),
            title: "Pipeline diagnosis", prompt: "Diagnose pipeline 10", createdAt: Date(), allowsPush: false,
            execution: .init(state: .blocked, blocker: "Pipeline diagnosis interrupted"),
            taskPrompt: "Diagnose pipeline 10", mergeRequestURL: url, workflow: .review, manual: true,
            expectedHeadSHA: Self.sha, taskIntent: .pipelineDiagnosis)
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(stop)) as? [String: Any])
        if scenario != "unbound-legacy" {
            saved["foreignPipelineDiagnosis"] = [
                "pipelineID": 10, "projectID": 7, "sha": Self.sha, "reviewerID": 1, "authorID": 2,
            ]
        }
        let stopped = try JSONDecoder().decode(AssistantAutomationRunner.Handoff.self,
            from: JSONSerialization.data(withJSONObject: saved))
        settings.assistantHandoffs = [stopped]
        settings.save()

        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let currentHead = scenario == "changed-head" ? String(repeating: "b", count: 40) : Self.sha
        let currentPipeline = scenario == "replaced" ? 11 : 10
        let pipelineProject = scenario == "changed-pipeline-project" ? 8 : 7
        let initialStatus = scenario == "passed" ? "success" : scenario == "running" ? "running" : "failed"
        func pipelineData() -> [String: Any] {
            ["id": currentPipeline, "project_id": pipelineProject, "sha": currentHead, "ref": "feature",
             "status": gitlab.has("pipeline-recovered") ? "success" : initialStatus]
        }
        gitlab.handler = { call in
            #expect(call.method == "GET")
            if call.arguments == ["config", "get", "host"] { return InMemoryGitLab.output(host) }
            if call.arguments == ["auth", "status"] { return InMemoryGitLab.output(error: "Logged in to \(host) as me") }
            switch call.endpoint {
            case "/user": return try InMemoryGitLab.json(["id": scenario == "changed-account" ? 3 : 1, "username": "me"])
            case "/projects/7/merge_requests/11":
                var payload: [String: Any] = ["project_id": 7, "iid": 11, "author": ["id": 2, "username": "other", "name": "Other"],
                    "title": "Fixture", "web_url": url.absoluteString, "state": "opened", "draft": false,
                    "sha": currentHead, "source_project_id": 7, "source_branch": "feature", "target_project_id": 7,
                    "target_branch": "main", "labels": []]
                if scenario != "missing" { payload["head_pipeline"] = pipelineData() }
                return try InMemoryGitLab.json(payload)
            case "/projects/7/pipelines/10": return try InMemoryGitLab.json(pipelineData())
            case "/projects/7/repository/branches/feature":
                if scenario == "recovered-during-read" { gitlab.write("pipeline-recovered") }
                return try InMemoryGitLab.json(["commit": ["id": currentHead]])
            default: return try gitlab.unexpected(call)
            }
        }
        let glab = gitlab.service(host: host, username: "me")
        let restored = SettingsManager(defaults: defaults)
        restored.glabPath = glab.glabPath
        var launches = 0
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            launches += 1
            return .init(result: .init(status: .succeeded, summary: "Fixture diagnosis"), output: "")
        })

        let replacement = try? await AssistantAutomationRunner.retry(stopped.id, settings: restored,
            jobCoordinator: coordinator, glab: glab)
        await coordinator.waitForTermination()

        if scenario == "failed" {
            let run = try #require(replacement)
            #expect(run.pipelineReservation == nil && !run.allowsPush && run.resolvesOwnThreads != true)
            #expect(run.expectedHeadSHA == Self.sha && run.taskIntent == .pipelineDiagnosis)
            #expect(gitlab.requests.contains { $0.endpoint == "/projects/7/pipelines/10" })
        } else {
            #expect(replacement == nil)
            #expect(restored.assistantHandoffs.count == 1)
        }
        #expect(launches == (scenario == "failed" ? 1 : 0))
        #expect(restored.assistantHandoffs.first { $0.id == stopped.id }?.execution?.state == .blocked)
    }
}

extension StalePipelineJobTests {
    @Test(arguments: ["same", "new", "mixed", "otherMR", "linkedNote", "remoteEffect", "decision", "otherTask", "wrongHead"])
    func onlyAnUnmixedBuildNotificationCanRetireAStoppedDiagnosis(_ scenario: String) throws {
        let live = try request(pipelineID: scenario == "new" ? 11 : 10)
        var stopped = job()
        stopped.taskIntent = scenario == "otherTask" ? nil : .pipelineDiagnosis
        let target = switch scenario {
        case "otherMR": live.webURL.deletingLastPathComponent().appending(path: "12/pipelines")
        case "linkedNote": try #require(URL(string: live.webURL.absoluteString + "#note_42"))
        default: live.webURL.appending(path: "pipelines")
        }
        stopped.feedbackTodos = [.init(id: 1, targetURL: target, actorID: 2, action: .buildFailed, createdAt: .now, updatedAt: nil)]
        if scenario == "mixed" {
            stopped.feedbackTodos?.append(.init(id: 2, targetURL: live.webURL, actorID: 2,
                                                action: .mentioned, createdAt: .now, updatedAt: nil))
        }
        if scenario == "remoteEffect" { stopped.execution?.remoteEffects = [.changedDraft] }
        if scenario == "decision" { stopped.execution?.businessDecisionNoteIDs = [42] }
        if scenario == "wrongHead" { stopped.expectedHeadSHA = String(repeating: "b", count: 40) }

        let (row, _) = try projection(live, jobs: [stopped], details: live)
        let blocked = AssistantJobExecution.hasUnfinishedWork(in: [stopped], for: stopped.key.work,
            username: "me", currentRequest: live)
        #expect(blocked == !["same", "new"].contains(scenario))
        #expect(row.stoppedJobNeedsAttention == blocked)
        #expect(stopped.execution?.state == .blocked)
    }
}
