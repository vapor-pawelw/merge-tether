import Foundation
import Testing
@testable import MergeTether

@Suite struct AssistantJobExecutionTests {
    @Test(arguments: [
        (AssistantJobExecutor.ExecutionError.disabledPermission, "This task is blocked by the current automation settings. Check Settings → Automation and this MR’s automation rules before trying again."),
        (.cliUnavailable, "The coding agent is unavailable. Check Settings → General → Coding agent, then try again."),
        (.wrongAccount, "The signed-in account or host has changed. Restore the account used for this run, then try again."),
        (.inactiveMergeRequest, "This merge request or its pipeline is no longer eligible for this task. Refresh the MR before starting a new run."),
        (.contextUnavailable, "The current merge request state or source commit is unavailable. Automatic work will wait for complete remote evidence."),
        (.missingResult, "The agent finished without a task result. Inspect the run transcript before trying again."),
        (.headChanged, "The merge request has new commits. Refresh it and start a new run for the current commit.")
    ])
    func executorFailuresExplainTheProblemAndNextStep(_ error: AssistantJobExecutor.ExecutionError, _ expected: String) {
        let execution = AssistantJobExecution(state: .failed, error: String(describing: error))
        #expect(execution.attentionExplanation == expected)
    }

    @Test(arguments: ["missing", "invalid", "unknown", "closed", "merged", "current"])
    func currentMergeRequestEvidenceDistinguishesUnknownContextFromConfirmedClosure(_ scenario: String) throws {
        let head = String(repeating: "a", count: 40)
        let state = ["closed", "merged", "unknown"].contains(scenario) ? scenario : "opened"
        let actualHead: String? = scenario == "missing" ? nil : (scenario == "invalid" ? "incomplete" : head)
        do {
            let confirmed = try AssistantJobExecutor.validateMergeRequestContext(state: .init(rawValue: state), head: actualHead)
            #expect(scenario == "current" && confirmed == head)
        } catch {
            #expect(scenario != "current")
            #expect(error as? AssistantJobExecutor.ExecutionError == (["closed", "merged"].contains(scenario) ? .inactiveMergeRequest : .contextUnavailable))
        }
    }

    @Test func savedPermissionFailureIsReadableWithoutRewritingHistory() throws {
        let data = Data(#"{"state":"failed","error":"disabledPermission"}"#.utf8)
        let execution = try JSONDecoder().decode(AssistantJobExecution.self, from: data)
        #expect(execution.attentionExplanation == "This task is blocked by the current automation settings. Check Settings → Automation and this MR’s automation rules before trying again.")
        #expect(execution.errorExplanation == execution.attentionExplanation)
        #expect(execution.error == "disabledPermission")
        #expect(try JSONDecoder().decode(AssistantJobExecution.self, from: JSONEncoder().encode(execution)) == execution)
    }

    @Test func arbitraryDiagnosticsArePreservedInsteadOfInterpretedAsErrorNames() {
        let diagnostic = "The tool reported disabledPermission while inspecting the repository."
        let execution = AssistantJobExecution(state: .failed, error: diagnostic)
        #expect(execution.attentionExplanation == diagnostic)
    }

    @Test func failedCLIResultUsesTheReadableCauseAndKeepsItsTranscript() {
        let failure = AssistantJobFailure(error: AssistantJobExecutor.ExecutionError.missingResult,
            output: .init(stdout: Data("Partial work saved".utf8), stderr: "No result file", exitCode: 1))
        #expect(failure.description == "The agent finished without a task result. Inspect the run transcript before trying again.")
        #expect(failure.transcript.contains("Partial work saved"))
        #expect(failure.transcript.contains("No result file"))
    }

    @MainActor @Test(arguments: ["current", "head", "context", "discussion", "account", "mr"])
    func anIndependentCodeQuestionHoldsMergeOnlyForItsCurrentContext(_ changed: String) throws {
        // given
        let request = try MRDependencyPresentationTests().request(2, project: 1)
        let work = AssistantAutomationRunner.MergeRequestWork(host: "gitlab.example.test", projectID: 1, iid: 2)
        let question = ReReviewAssessment.CodeReviewRequest(sourceNoteID: 10, sourceQuote: "Original feedback",
            kind: .potentialDefect, summary: "Check a possible related issue.", question: "Does the related path leak caller data?")
        let status = AuthorFeedbackStatus(head: changed == "head" ? "obsolete" : request.sha!, fingerprint: "comments",
            semanticContextFingerprint: changed == "context" ? "obsolete" : request.semanticContextFingerprint,
            phase: .complete, codeReviewRequests: [question], addressedNoteIDs: [10])
        let actualWork = changed == "mr" ? AssistantAutomationRunner.MergeRequestWork(host: work.host, projectID: 1, iid: 3) : work
        // when
        let unfinished = AssistantJobExecution.hasUnfinishedWork(in: [], for: actualWork,
            username: changed == "account" ? "someone-else" : request.author.username, currentRequest: request,
            feedbackStatus: status, discussionFingerprint: changed == "discussion" ? "obsolete" : "comments")
        // then
        #expect(unfinished == (changed == "current"))
    }

    @MainActor @Test func obsoleteReminderCannotBlockCompletionButAnOlderRealFailureStillDoes() {
        let work = AssistantAutomationRunner.MergeRequestWork(host: "gitlab.example.org", projectID: 1, iid: 2)
        let key = AssistantAutomationRunner.JobKey(assistant: .codex, work: work, username: "me", workspace: "", access: .gitLabRead)
        let reminder = AssistantAutomationRunner.Handoff(id: UUID(), key: key, title: "Reminder", prompt: "", createdAt: Date(timeIntervalSince1970: 200),
            allowsPush: false, execution: .init(state: .cancelled), workflow: .draftReply)
        let review = AssistantAutomationRunner.Handoff(id: UUID(), key: key, title: "Review", prompt: "", createdAt: Date(timeIntervalSince1970: 100),
            allowsPush: false, execution: .init(state: .failed), workflow: .review)
        #expect(!AssistantJobExecution.hasUnfinishedWork(in: [reminder], for: work, username: "me"))
        #expect(AssistantJobExecution.hasUnfinishedWork(in: [review, reminder], for: work, username: "me"))
    }

    @Test func blockedRunsShowTheCauseInsteadOfTheCompletedWork() {
        let summary = "[Open MR](https://gitlab.example.org/g/p/-/merge_requests/2)\n\nBoth fixes are already present.\n\nTests could not start because temporary file creation was denied."
        let legacy = AssistantJobExecution(state: .blocked, summary: summary)
        #expect(legacy.attentionExplanation == "Tests could not start because temporary file creation was denied.")
        var explicit = legacy
        explicit.blocker = "The test runner cannot create temporary files."
        #expect(explicit.attentionExplanation == "The test runner cannot create temporary files.")
        explicit.state = .succeeded
        #expect(explicit.attentionExplanation == nil)
    }

    @Test func legacyResultsAndConcreteBlockersBothDecode() throws {
        let old = try AssistantJobResult.codex(Data(#"{"status":"blocked","summary":"Missing evidence"}"#.utf8))
        #expect(old.blocker == nil)
        let current = try AssistantJobResult.codex(Data(#"{"status":"blocked","summary":"Code checked","blocker":"The test runner cannot start."}"#.utf8))
        #expect(current.blocker == "The test runner cannot start.")
    }

    @Test func bothWorkerProvidersPreserveStructuredRecoverySuggestions() throws {
        let payload = #"{"status":"blocked","summary":"Conflict resolved locally","recovery":{"kind":"skipCheckstyleOnce","title":"Bypass local hooks","plan":"The hook only found inherited violations.","risk":"The commit could carry over those violations."}}"#
        let results = [
            try AssistantJobResult.codex(Data(payload.utf8)),
            try AssistantJobResult.claude(Data("{\"is_error\":false,\"structured_output\":\(payload)}".utf8))
        ]
        for result in results {
            let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? [String: Any])
            #expect(encoded["recovery"] as? [String: String] == [
                "kind": "skipCheckstyleOnce", "title": "Bypass local hooks", "plan": "The hook only found inherited violations.",
                "risk": "The commit could carry over those violations."
            ])
        }
    }

    @Test(arguments: ["Approve description update", "Publish comments", "Merge now"])
    func storedManualRecoveryShowsTheActionTheButtonActuallyPerforms(_ title: String) throws {
        let payload = """
            {"status":"blocked","summary":"A release note is missing.",
            "recovery":{"kind":"manualSteps","title":"\(title)",
            "plan":"Authorise the update, apply the prepared description and verify it.","risk":null}}
            """
        let result = try AssistantJobResult.codex(Data(payload.utf8))
        let stored = AssistantJobExecution(state: .blocked, summary: result.summary, recovery: result.blockedRecovery)
        let restored = try JSONDecoder().decode(AssistantJobExecution.self, from: JSONEncoder().encode(stored))

        for candidate in [result.blockedRecovery, restored.recovery] {
            let recovery = try #require(candidate)
            for (locale, expected) in [("en", "View recovery steps"), ("pl", "Zobacz kroki naprawy")] {
                var label = recovery.actionTitle
                label.locale = Locale(identifier: locale)
                #expect(String(localized: label) == expected)
            }
        }
    }

    @Test func unusableRecoveryAdviceDoesNotReplaceTheExistingRetry() {
        let valid = AssistantJobRecovery(kind: "retryWithPlan", title: "Retry the affected checks again",
            plan: "Rerun the affected tests with their existing configuration.", risk: nil)
        #expect(valid.sanitized?.title == "")
        #expect(AssistantJobResult(status: .succeeded, summary: "Done", recovery: valid).blockedRecovery == nil)
        let unknown = AssistantJobRecovery(kind: "runShell", title: "Run fix", plan: "Run a command.", risk: nil)
        #expect(AssistantJobResult(status: .blocked, summary: "Blocked", recovery: unknown).blockedRecovery == nil)
    }

    @Test func explicitGeneratedDraftDeclarationsDecodeWithoutChangingLegacyWorkerResults() throws {
        let hash = AICommentAssessmentStore.digest("Generated reply")
        let result = try AssistantJobResult.codex(Data("{\"status\":\"succeeded\",\"summary\":\"Saved draft\",\"generatedDrafts\":[{\"id\":11,\"bodySHA256\":\"\(hash)\"}]}".utf8))
        #expect(result.generatedDrafts == [.init(id: 11, bodySHA256: hash)])
        let legacy = try AssistantJobResult.codex(Data(#"{"status":"succeeded","summary":"Older worker"}"#.utf8))
        #expect(legacy.generatedDrafts == nil)
        let claude = try AssistantJobResult.claude(Data("{\"is_error\":false,\"structured_output\":{\"status\":\"succeeded\",\"summary\":\"Saved draft\",\"generatedDrafts\":[{\"id\":11,\"bodySHA256\":\"\(hash)\"}]}}".utf8))
        #expect(claude.generatedDrafts == result.generatedDrafts)
    }

    @Test func generatedDraftsCarryOptionalAppOnlyExtraContext() throws {
        let hash = AICommentAssessmentStore.digest("Generated reply")
        let codex = try AssistantJobResult.codex(Data("{\"status\":\"succeeded\",\"summary\":\"Saved\",\"blocker\":null,\"generatedDrafts\":[{\"id\":11,\"bodySHA256\":\"\(hash)\",\"extraContext\":\"**Why** it matters\"},{\"id\":12,\"bodySHA256\":\"\(hash)\",\"extraContext\":null}]}".utf8))
        #expect(codex.generatedDrafts == [.init(id: 11, bodySHA256: hash, extraContext: "**Why** it matters"), .init(id: 12, bodySHA256: hash)])
        let claude = try AssistantJobResult.claude(Data("{\"is_error\":false,\"structured_output\":{\"status\":\"succeeded\",\"summary\":\"Saved\",\"generatedDrafts\":[{\"id\":11,\"bodySHA256\":\"\(hash)\",\"extraContext\":\"**Why** it matters\",\"proposedSolution\":true}]}}".utf8))
        #expect(claude.generatedDrafts?.first?.extraContext == "**Why** it matters")
        #expect(claude.generatedDrafts?.first?.proposedSolution == true)
        // Strict structured output lists every property as required; null is the default.
        let schema = try #require(JSONSerialization.jsonObject(with: Data(AssistantJobResult.schema.utf8)) as? [String: Any])
        let item = try #require(((schema["properties"] as? [String: Any])?["generatedDrafts"] as? [String: Any])?["items"] as? [String: Any])
        #expect((item["required"] as? [String])?.contains("extraContext") == true)
        #expect((item["required"] as? [String])?.contains("proposedSolution") == true)
        let field = try #require((item["properties"] as? [String: Any])?["extraContext"] as? [String: Any])
        #expect(field["type"] as? [String] == ["string", "null"] && field["maxLength"] as? Int == 4_000)
        #expect(AssistantJobResult.extraContextInstructions.contains("never posted to GitLab"))
        #expect(AssistantJobResult.extraContextInstructions.contains("Leave it null by default"))
    }

    @Test func proposedSolutionSurvivesWorkerResultDecodingAndEncoding() throws {
        let hash = AICommentAssessmentStore.digest("I suggest keeping the existing API contract.")
        let result = try AssistantJobResult.codex(Data("""
            {"status":"succeeded","summary":"Saved proposal","generatedDrafts":[
              {"id":11,"bodySHA256":"\(hash)","extraContext":"The existing contract covers every caller.","proposedSolution":true}
            ]}
            """.utf8))
        let draft = try #require(result.generatedDrafts?.first)
        let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        #expect(encoded["proposedSolution"] as? Bool == true)
    }

    @Test func legacyAttentionReasonsRedactCredentials() {
        let execution = AssistantJobExecution(state: .blocked, summary: "Work checked.\n\nCommand failed with token=glpat-synthetic123456789")
        #expect(execution.attentionExplanation?.contains("glpat-synthetic123456789") == false)
    }
    @Test func runningAndQueuedJobsBecomeInterruptedAfterRestart() {
        #expect(AssistantJobExecution(state: .running).recoverAfterRestart().state == .interrupted)
        #expect(AssistantJobExecution(state: .queued).recoverAfterRestart().state == .interrupted)
        #expect(AssistantJobExecution(state: .succeeded).recoverAfterRestart().state == .succeeded)
    }

    @Test func structuredClaudeErrorIsNeverACompletedJob() throws {
        let data = Data(#"{"type":"result","is_error":true,"subtype":"error_max_turns","result":"Incomplete"}"#.utf8)
        #expect(throws: AssistantJobResult.Error.self) {
            try AssistantJobResult.claude(data)
        }
    }

    @Test func structuredResultDistinguishesBlockedWorkFromSuccess() throws {
        let data = Data(#"{"type":"result","is_error":false,"structured_output":{"status":"blocked","summary":"Need repository access"}}"#.utf8)
        let result = try AssistantJobResult.claude(data)
        #expect(result.status == .blocked)
        #expect(result.summary == "Need repository access")
    }

    @Test func codexRequiresExplicitValidStructuredResult() throws {
        #expect(throws: AssistantJobResult.Error.self) { try AssistantJobResult.codex(Data("Everything is fine".utf8)) }
        let result = try AssistantJobResult.codex(Data(#"{"status":"succeeded","summary":"Saved two private drafts"}"#.utf8))
        #expect(result.status == .succeeded)
        #expect(result.summary == "Saved two private drafts")
    }

    @Test func missingEmptyOrUnknownResultIsNotSuccess() {
        for payload in [#"{"status":"succeeded","summary":" "}"#, #"{"summary":"Done"}"#, #"{"status":"complete","summary":"Done"}"#] {
            #expect(throws: AssistantJobResult.Error.self) { try AssistantJobResult.codex(Data(payload.utf8)) }
        }
        #expect(throws: AssistantJobResult.Error.self) {
            try AssistantJobResult.claude(Data(#"{"is_error":false,"result":"Done"}"#.utf8))
        }
    }
    @Test func claudePermissionDenialsOrIncompleteSubtypeAreNotSuccess() {
        for payload in [
            #"{"is_error":false,"subtype":"error_max_turns","structured_output":{"status":"succeeded","summary":"Done"}}"#,
            #"{"is_error":false,"permission_denials":[{"tool_name":"Bash"}],"structured_output":{"status":"succeeded","summary":"Done"}}"#
        ] {
            #expect(throws: AssistantJobResult.Error.self) { try AssistantJobResult.claude(Data(payload.utf8)) }
        }
    }

    @Test func codexEventStreamMustFinishWithoutFatalErrors() throws {
        try AssistantJobResult.validateCodexEvents(Data("{\"type\":\"turn.started\"}\n{\"type\":\"turn.completed\"}\n".utf8))
        for text in ["{\"type\":\"turn.started\"}\n", "{\"type\":\"turn.completed\"}\n{\"type\":\"error\"}\n", "{\"type\":\"turn.failed\"}\n"] {
            #expect(throws: AssistantJobResult.Error.self) { try AssistantJobResult.validateCodexEvents(Data(text.utf8)) }
        }
    }

}
