import Foundation
import Testing
@testable import MergeTether

@MainActor
struct GitHubWorkerTests {
    @MainActor
    final class Worker {
        let github = InMemoryGitHub()
        let suite = "Worker.\(UUID().uuidString)"
        let defaults: UserDefaults
        let settings: SettingsManager
        let service: CodeHostService
        let request: ChangeRequest
        let handoff: AssistantAutomationRunner.Handoff
        let access: WorkerCodeHostAccess

        init(followUp: Bool = false) async throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            settings = SettingsManager(defaults: defaults)
            settings.gitHubHost = github.host
            settings.gitHubEnabled = true
            let api = github
            api.inline(109, "Please validate the value", submitted: true)
            if followUp {
                api.authorID = api.userID
                settings.automation.applyPreset(.full, for: .codex)
                var comments = api.comments(0)
                comments[0]["author"] = ["databaseId": 18, "login": "other"] as InMemoryGitHub.JSON
                api.threads[0]["comments"] = api.connection(comments)
            }
            service = try await api.connect()
            service.ownershipSettings = settings
            request = try await service.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
            handoff = .init(id: UUID(), key: .init(assistant: .codex,
                work: .init(host: api.host, projectID: api.project, iid: api.iid), username: api.login,
                workspace: "", access: .gitLabRead), title: "PR review", prompt: "Review", createdAt: .now, allowsPush: false,
                followUpPushAllowed: followUp ? true : nil, execution: .init(state: .running), taskPrompt: "Review", mergeRequestURL: api.url,
                workflow: followUp ? .followUp : .review, manual: true, expectedHeadSHA: api.head, configurationSnapshot: settings.automation,
                taskIntent: followUp ? nil : .review())
            settings.assistantHandoffs = [handoff]
            access = WorkerCodeHostAccess(service: service, settings: settings, job: handoff, original: request,
                user: .init(id: api.userID, username: api.login), directory: api.directory.appendingPathComponent("Automation Evidence"),
                temporary: api.directory)
        }

        func cleanup() {
            access.stop()
            github.cleanup()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @Test func helperRecordsTheSameEvidenceAndStableDraftIDAfterPartialPublication() async throws {
        let worker = try await Worker()
        defer { worker.cleanup() }
        let api = worker.github
        let listener = try ReviewToolSession(worker: worker.access)
        let endpoint = try await listener.start()
        defer { listener.stop() }
        var env = worker.access.environment(endpoint: endpoint)
        env["MERGETETHER_STORAGE_ROOT"] = api.directory.path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        let cli = try #require(env["MERGETETHER_PROVIDER_CLI"])
        let json = #"{"body":"I also found this edge case.","discussionID":"thread109"}"#
        let output = try await ProcessRunner.run(URL(fileURLWithPath: "/bin/sh"),
            arguments: [cli, "provider", "save"], environment: env, input: Data(json.utf8))
        try #require(output.exitCode == 0, "\(output.stderr)")
        let saved = try JSONDecoder().decode(ReviewDraft.self, from: output.stdout)
        let stable = try #require(saved.id)
        #expect(saved.discussionID == "thread109")
        #expect(saved.authorID == api.userID)
        api.inline(110, "Separate draft")
        let selection = try await api.drafts(worker.service).filter { $0.id != stable }
        try await api.publish(selection, using: worker.service)
        let after = try await api.drafts(worker.service)
        #expect(after == [saved])
        let discussions = try await worker.service.fetchMergeRequestDiscussions(projectID: api.project, iid: api.iid, host: api.host)
        let fingerprint = try #require(ReviewVerdict.fingerprint(discussions))
        let helper = URL(fileURLWithPath: cli).deletingLastPathComponent().appendingPathComponent("evidence.py")
        let first = try #require(GitHubCommentKind.inline.noteID(109))
        let second = try #require(GitHubCommentKind.inline.noteID(110))
        let levels = #"{"general":"none","discussions":{"\#(first)":"none","\#(second)":"none"},"drafts":{"\#(stable)":"major"}}"#
        let result = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/python3"), arguments: [
            helper.path, "record-verdict", api.host, String(api.project), String(api.iid), api.head,
            "classified_findings", "--username", api.login, "--run-id", worker.handoff.id.uuidString,
            "--findings-json", levels
        ], environment: env, timeout: 40)
        try #require(result.exitCode == 0, "\(result.stderr)")
        let proof = api.directory.appendingPathComponent("Automation Evidence/verdicts/\(api.host)/7-13.json")
        let record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: proof)) as? [String: Any])
        #expect(record["discussionFingerprint"] as? String == fingerprint)
        #expect((record["draftBodyDigests"] as? [String: String])?[String(stable)] == AICommentAssessmentStore.digest(saved.note ?? ""))
        #expect(api.submitted == [["Separate draft"]])
    }

    @Test(arguments: ["stopped", "head", "account", "target", "disabled", "comments-disabled", "job", "publish", "quick-action", "occupied"])
    func workerCapabilityIsNarrowAndRevocable(_ scenario: String) async throws {
        let worker = try await Worker()
        defer { worker.cleanup() }
        let api = worker.github
        var command = ["save", #"{"body":"new finding","discussionID":"thread109"}"#]
        switch scenario {
        case "stopped": worker.access.stop()
        case "head": api.head = String(repeating: "d", count: 40)
        case "account": api.userID += 1
        case "target": api.branch = "release"
        case "disabled": worker.settings.gitHubEnabled = false
        case "comments-disabled":
            worker.settings.automation.publicationMode = .disabled
            _ = try await worker.access.perform(["discussions"])
        case "job": worker.settings.assistantHandoffs = []
        case "publish": command = ["publish"]
        case "quick-action": command = ["save", #"{"body":"/close"}"#]
        case "occupied":
            api.summary = "User's pending review"
            command = ["save", #"{"body":"replace it"}"#]
        default: break
        }
        await #expect(throws: (any Error).self) { try await worker.access.perform(command) }
        #expect(api.operations.isEmpty)
    }
}

extension GitHubWorkerTests {
    @Test func followUpRequiresDeliveredFilesBeforeReplyAndSealsOnlyTheVerifiedDraft() async throws {
        let worker = try await Worker(followUp: true)
        defer { worker.cleanup() }
        let api = worker.github
        let live = worker.service
        let handoff = worker.handoff
        let evidence = api.directory.appendingPathComponent("Automation Evidence")
        FollowUpVerificationStore.register(handoff, settings: worker.settings, in: evidence)
        let listener = try ReviewToolSession(worker: worker.access)
        let endpoint = try await listener.start()
        defer { listener.stop() }
        var env = worker.access.environment(endpoint: endpoint)
        env["MERGETETHER_STORAGE_ROOT"] = api.directory.path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        let cli = try #require(env["MERGETETHER_PROVIDER_CLI"])
        let helper = URL(fileURLWithPath: cli).deletingLastPathComponent().appendingPathComponent("author_follow_up.py")
        let path = "Sources/Example.swift"
        let data = Data("fixed".utf8)
        let hash = AICommentAssessmentStore.digest("fixed")
        let sourceSHA = String(repeating: "d", count: 40)
        let command = ["save", #"{"body":"The new guard rejects that value.","discussionID":"thread109"}"#]
        var content = data
        api.additionalEndpoint = { endpoint, args, _ in
            if endpoint == "repos/org/example/branches/feature" {
                return ["name": "feature", "commit": ["sha": sourceSHA]] as InMemoryGitHub.JSON
            }
            guard endpoint == "repos/org/example/contents/\(path)?ref=\(sourceSHA)" else { throw InMemoryGitHub.Failure.unexpected }
            if args.contains("Accept: application/vnd.github.raw+json") { return content }
            return ["type": "file", "path": path, "encoding": "base64",
                    "content": content.base64EncodedString(), "size": content.count] as InMemoryGitHub.JSON
        }
        api.head = sourceSHA
        api.pendingReview = nil
        let discussions = try await live.fetchMergeRequestDiscussions(projectID: api.project, iid: api.iid, host: api.host)
        let fingerprint = try #require(ReviewVerdict.fingerprint(discussions))
        let file = api.directory.appendingPathComponent("files.json")
        let bytes = try JSONSerialization.data(withJSONObject: [
            "discussionFingerprint": fingerprint, "files": [["path": path, "sha256": hash]]
        ] as InMemoryGitHub.JSON)
        try bytes.write(to: file)
        func run(_ action: String, _ arguments: [String]) async throws -> ProcessRunner.Output {
            try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/python3"), arguments: [
                helper.path, action, "--host", api.host, "--project-id", "7", "--iid", "13"
            ] + arguments, environment: env, timeout: 45)
        }
        await #expect(throws: (any Error).self) { try await worker.access.perform(command) }
        #expect(api.operations.isEmpty)
        let verified = try await run("verify", ["--run-id", handoff.id.uuidString, "--head-sha", sourceSHA, "--evidence-file", file.path])
        try #require(verified.exitCode == 0, "\(verified.stderr)")
        let preflight = try #require(FollowUpVerificationStore.deliveryPreflight(work: handoff.key.work, username: api.login, in: evidence))
        #expect(!preflight.sealed && preflight.drafts.isEmpty)
        content = Data("different".utf8)
        await #expect(throws: (any Error).self) { try await worker.access.perform(command) }
        #expect(api.operations.isEmpty)
        content = data
        let json = try await worker.access.perform(command)
        let saved = try JSONDecoder().decode(ReviewDraft.self, from: Data(json.utf8))
        let id = try #require(saved.id)
        let seal = try await run("seal", ["--verification-id", preflight.verificationID.uuidString.lowercased(),
                                          "--draft-ids", "[\(id)]"])
        try #require(seal.exitCode == 0, "\(seal.stderr)")
        let receipt = try #require(FollowUpVerificationStore.receipt(work: handoff.key.work, username: api.login, in: evidence))
        let request = try await live.fetchMergeRequest(projectID: api.project, iid: api.iid, host: api.host)
        #expect(receipt.covers(saved, request: request, host: api.host, user: .init(id: api.userID, username: api.login),
                               runID: handoff.id))
        #expect(api.submitted.isEmpty)
    }
}
