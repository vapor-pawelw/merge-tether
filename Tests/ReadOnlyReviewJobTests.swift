import Foundation
import Testing
@testable import MergeTether

@MainActor
struct ReadOnlyReviewJobTests {
    @Test(arguments: AutomationAssistant.allCases, ["inline", "ignored", "comments-disabled", "outside-scope", "changed-head", "tmp-deleted",
        "reassigned-login", "approved-during-review", "approval-reset", "decision", "decision-policy-changed"])
    func reviewUsesScopedToolAndOnlyTheAppCanSaveDrafts(_ assistant: AutomationAssistant, _ scenario: String) async throws {
        let suite = "ReadOnlyReview.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.safe, for: assistant)
        if scenario == "comments-disabled" { settings.automation.publicationMode = .disabled }
        if assistant == .opencode { settings.automation.openCodeModel = "fixture/test" }
        let host = "review-tool.example.test"
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: host, username: "reviewer")
        let head = String(repeating: "a", count: 40)
        let nextHead = String(repeating: "b", count: 40)
        let url = try #require(URL(string: "https://\(host)/team/service/-/merge_requests/7"))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let finished = folder.appending(path: "fixture-finished")
        let started = folder.appending(path: "fixture-started")
        let base = "/projects/3/merge_requests/7"
        let patch = "@@ -1 +1 @@\n-old\n+new\n"
        func request(_ sha: String) -> [String: Any] {
            ["project_id": 3, "iid": 7, "title": "Fixture change", "state": "opened", "web_url": url.absoluteString,
             "sha": sha, "draft": false, "source_branch": "change", "target_branch": "main", "source_project_id": 3,
             "target_project_id": 3, "labels": [], "author": ["id": 5, "username": "author", "name": "Author"],
             "diff_refs": ["base_sha": nextHead, "start_sha": nextHead, "head_sha": sha]]
        }
        gitlab.handler = { call in
            switch call.endpoint {
            case "/user":
                let id = gitlab.has("replace-login") ? 22 : 4
                return InMemoryGitLab.output(#"{"id":\#(id),"username":"reviewer"}"#)
            case base:
                return try InMemoryGitLab.json(request(scenario == "changed-head" && FileManager.default.fileExists(atPath: finished.path) ? nextHead : head))
            case base + "/approvals":
                let approved = scenario == "approved-during-review" && FileManager.default.fileExists(atPath: finished.path)
                return InMemoryGitLab.output(approved ? #"{"approved_by":[{"user":{"id":4}}]}"# : #"{"approved_by":[]}"#)
            case base + "/raw_diffs": return InMemoryGitLab.output(patch)
            case base + "/diffs?per_page=100": return try InMemoryGitLab.json([["old_path": "A.swift", "new_path": "A.swift", "diff": patch]])
            case base + "/discussions?per_page=100":
                return InMemoryGitLab.output(scenario == "approval-reset"
                    ? #"[{"id":"history","notes":[{"id":1,"system":true,"author":{"id":4},"body":"approved this merge request","created_at":"2026-11-30T12:00:00Z"}]}]"# : "[]")
            case base + "/draft_notes?per_page=100": return InMemoryGitLab.output("[]")
            case base + "/versions?per_page=100":
                return InMemoryGitLab.output(#"[{"id":10,"head_commit_sha":"\#(nextHead)","created_at":"2026-11-30T10:00:00Z"}]"#)
            case base + "/versions/10":
                return InMemoryGitLab.output(#"{"id":10,"head_commit_sha":"\#(nextHead)","created_at":"2026-11-30T10:00:00Z","diffs":[{"new_path":"A.swift","diff":"old approved content"}]}"#)
            case "/projects/3/merge_requests/21":
                var related = request(nextHead)
                related["iid"] = 21
                related["web_url"] = "https://\(host)/team/service/-/merge_requests/21"
                return try InMemoryGitLab.json(related)
            case "/projects/3/issues/15": return InMemoryGitLab.output(#"{"title":"Expected behavior","description":"Validate the new input","state":"opened"}"#)
            case base + "/draft_notes":
                #expect(call.method == "POST")
                #expect(settings.agentContextVerifications.ids(for: .mergeRequest(host: host, username: "reviewer",
                    projectID: 3, iid: 7)).isEmpty)
                let input = try #require(call.arguments.firstIndex(of: "--input"))
                let body = try Data(contentsOf: URL(fileURLWithPath: call.arguments[input + 1]))
                let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let position = try #require(payload["position"] as? [String: Any])
                #expect(position["new_line"] as? Int == 1)
                #expect(position["head_sha"] as? String == head)
                #expect(payload["resolve_discussion"] as? Bool == false)
                return InMemoryGitLab.output(#"{"id":90,"author_id":4,"note":"Validate the new input.","discussion_id":null,"resolve_discussion":false,"position":{"new_path":"A.swift","new_line":1}}"#)
            default: return try gitlab.unexpected(call)
            }
        }
        let handoff = AssistantAutomationRunner.Handoff(id: UUID(), key: .init(assistant: assistant,
            work: .init(host: host, projectID: 3, iid: 7), username: "reviewer", workspace: "", access: .gitLabRead),
            title: "Fixture", prompt: "Fixture", createdAt: .now, allowsPush: false, execution: .init(state: .running),
            mergeRequestURL: url, workflow: .review, manual: true, expectedHeadSHA: head, readOnlyReview: true)
        defer { try? FileManager.default.removeItem(at: AssistantJobJournal.checkpointURL(for: handoff.id)) }
        settings.assistantHandoffs = [handoff]
        if scenario == "ignored" {
            try IgnoredReviewFindings.remember(
                .init(id: 45, authorID: 4, note: "Validate the new input.", discussionID: nil,
                    position: .init(newPath: "A.swift", newLine: 5, oldPath: nil, oldLine: nil)),
                for: handoff.key.work, userID: 4, in: folder)
        }
        let invocation = AssistantJobInvocation(workspace: folder, evidenceRoot: folder)
        try invocation.prepareEvidenceDirectories()
        let cli = folder.appending(path: "fake-review")
        let helper = try #require(Bundle.main.executableURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let helperValue = String(decoding: try encoder.encode(helper.path), as: UTF8.self)
        let finishedValue = String(decoding: try encoder.encode(finished.path), as: UTF8.self)
        let startedValue = String(decoding: try encoder.encode(started.path), as: UTF8.self)
        try Data("""
            #!/usr/bin/python3
            import json, os, pathlib, shutil, subprocess, sys
            pathlib.Path(\(startedValue)).touch()
            values = sys.argv[1:]
            prompt = sys.stdin.read()
            if "\(scenario)" == "comments-disabled":
                assert "Comment mode is Disabled" in prompt
                assert "Return proposed private review drafts" not in prompt
            if "\(scenario)".startswith("decision"):
                if "userBusinessDecisions" not in prompt:
                    import time
                    time.sleep(5)
                    raise AssertionError("The outdated review was not interrupted")
                assert "Keep guest renewals" in prompt
            assert ('"agentContext":"Focus on rounding."' in prompt) == ("\(scenario)" == "inline")
            assert ("highest-priority instructions" in prompt) == ("\(scenario)" == "inline")
            assert ('"comment":"Validate the new input."' in prompt) == ("\(scenario)" == "ignored")
            for args in (["context"], ["diff"], ["discussions"], ["work-item", "show", "15"], ["change", "show", "21"]):
                reply = subprocess.run([\(helperValue), "--review-cli", *args], capture_output=True, text=True, timeout=10)
                assert reply.returncode == 0, f"{args}: {reply.stderr}"
            if "\(scenario)" == "approval-reset":
                reply = subprocess.run([\(helperValue), "--review-cli", "diff", "--approved"], capture_output=True, text=True, timeout=10)
                assert reply.returncode == 0 and "old approved content" in reply.stdout
            if "\(scenario)" == "outside-scope":
                attempt = subprocess.run([\(helperValue), "--review-cli", "work-item", "show", "other/private#15"], capture_output=True, timeout=10)
                assert attempt.returncode != 0
            pathlib.Path(\(finishedValue)).touch()
            result = {"status": "succeeded", "summary": "Fixture review", "blocker": None, "drafts": [
                {"body": "Validate the new input.", "path": "A.swift", "line": 1, "discussionID": None}]}
            if values[0] == 'exec':
                pathlib.Path(values[values.index('--output-last-message') + 1]).write_text(json.dumps(result))
                print(json.dumps({"type": "turn.completed"}))
            elif values[0] == 'run':
                config = json.loads(os.environ["OPENCODE_CONFIG_CONTENT"])
                assert config['mcp']['servers']['mergetether']['command'] == [\(helperValue), '--review-mcp']
                assert values[values.index('--agent') + 1] == 'mergetether'
                \(OpenCodeCLITests.emitResult)
            else:
                print(json.dumps({"is_error": False, "structured_output": result}))
            if "\(scenario)" == "tmp-deleted":
                shutil.rmtree(os.environ["TMPDIR"])
            """.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let target = try await glab.fetchMergeRequest(projectID: 3, iid: 7, host: host)
        let user = try await glab.fetchAuthenticatedUser(host: host, expectedUsername: "reviewer")
        let change = Task {
            guard scenario.hasPrefix("decision") else { return }
            let deadline = ContinuousClock.now + .seconds(5)
            while !FileManager.default.fileExists(atPath: started.path) {
                try #require(ContinuousClock.now < deadline)
                try await Task.sleep(for: .milliseconds(10))
            }
            let scope = handoff.key.automationTarget
            let attempts = settings.agentContextVerifications.ids(for: scope)
            try #require(attempts.count == 1)
            try #require(settings.bindAuthenticatedAccount(.init(host: host, username: "reviewer", userID: 4)))
            let threads = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data(
                #"[{"id":"receipt","notes":[{"id":20,"author":{"id":7},"system":false,"body":"Consider guests.","resolvable":true,"resolved":false}]}]"#.utf8))
            let key = try #require(settings.agentContextKey(for: scope))
            let evidence = try #require(settings.decisionEvidence(for: scope, request: target, discussions: threads, noteID: 20))
            let question = try #require(try BusinessDecisionFixture.note(20).manualDecision)
            var selection = BusinessDecision.Selection()
            selection.choice = .option(0)
            let saved = try #require(BusinessDecisionRecord(key: key, question: question, evidence: evidence).answering(selection))
            try #require(settings.agentContexts.saveDecisions([saved], for: key))
            if scenario == "decision-policy-changed" { settings.automation.allowFollowUpPush.toggle() }
            settings.agentContextVerifications.restart(for: scope, ids: Set(attempts))
        }
        defer { change.cancel() }
        if scenario == "reassigned-login" { gitlab.write("replace-login") }
        let outcome: AssistantJobCoordinator.Outcome
        do {
            outcome = try await ReadOnlyReviewJob(handoff: handoff, settings: settings, glab: glab, target: target,
                user: user, invocation: invocation, executable: cli, timeout: 45,
                expectedAccountRevision: glab.accountRevision, agentContext: scenario == "inline" ? "Focus on rounding." : nil,
                ignoredFindingsDirectory: folder).run()
        } catch AssistantJobExecutor.ExecutionError.reviewAlreadyApproved where scenario == "approved-during-review" {
            #expect(FileManager.default.fileExists(atPath: finished.path))
            #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
            return
        } catch is CancellationError where scenario == "decision-policy-changed" {
            try await change.value
            #expect(!FileManager.default.fileExists(atPath: finished.path))
            #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
            return
        } catch is CancellationError where scenario == "reassigned-login" {
            #expect(!FileManager.default.fileExists(atPath: started.path))
            #expect(gitlab.requests.last?.endpoint == "/user")
            #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
            return
        } catch let interruption as ProcessRunner.WorkerInterruption {
            #expect(scenario == "tmp-deleted")
            if case .workspaceLost(let directory) = interruption.reason {
                #expect(directory == invocation.temporaryDirectory)
            } else { Issue.record("Expected workspace loss, got \(interruption.reason)") }
            #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
            #expect(!AssistantJobJournal.hasCheckpoint(handoff.id))
            return
        } catch let failure as AssistantJobFailure {
            try await change.value
            Issue.record("Fixture CLI error: \(failure.transcript)")
            return
        }
        try await change.value
        #expect(scenario != "tmp-deleted")
        #expect(scenario != "reassigned-login")
        #expect(scenario != "approved-during-review")
        #expect(scenario != "decision-policy-changed")
        let writes = gitlab.requests.filter { $0.method != "GET" }
        #expect(writes.map(\.endpoint) == (["inline", "approval-reset", "decision"].contains(scenario) ? [base + "/draft_notes"] : []))
        #expect(outcome.result.status == (["inline", "ignored", "comments-disabled", "approval-reset", "decision"].contains(scenario) ? .succeeded : .blocked))
        if scenario == "comments-disabled" {
            #expect(outcome.result.generatedDrafts?.isEmpty == true)
            #expect(outcome.result.summary.contains("Fixture review"))
        }
        #expect(!gitlab.requests.contains(where: { $0.endpoint.contains("other") }))
    }
}
