import Foundation
import Testing
@testable import MergeTether

@Suite("To-do automation")
struct TodoAutomationTests {
    @MainActor @Test func safeRetainsALegacyShellCommandButNeverStartsItAutomatically() async throws {
        let suite = "SafeShell.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "unexpected-shell-launch")
        let settings = SettingsManager(defaults: defaults)
        settings.automation.reviewRequested.runner = .shell
        settings.automation.reviewRequested.command = "touch '\(marker.path)'"
        let command = settings.automation.reviewRequested.command
        settings.automation.applyPreset(.safe, for: .codex)
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let service = TodoAutomationService(canAutomate: { _ in true })
        let acknowledged = try await service.prepareToAcknowledge(todo, event: .reviewRequested,
            host: "gitlab.example.org", username: "me", settings: settings, glab: GlabService(), isPending: { true })
        #expect(!acknowledged && !FileManager.default.fileExists(atPath: marker.path))
        #expect(settings.automationAttemptReceipts.isEmpty && settings.automationReceipts.isEmpty)
        #expect(settings.automation.reviewRequested.runner == .shell && settings.automation.reviewRequested.command == command)
    }
    @Test("review request titles identify the MR author rather than the event actor")
    func reviewRequest() throws {
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let event = try #require(TodoAutomationEvent(todo: todo, username: "me"))
        let author = try #require(todo.target.author)
        let context = TodoAutomationContext(todo: todo, event: event, author: author, iid: 1220)

        #expect(event == .reviewRequested)
        #expect(context.render("{repo} !{iid} ({author})") == "cards-api !1220 (Anna W)")
        #expect(context.render("{project} {actor} {unknown}") == "bank/cards-api Peter Reviewer {unknown}")
        #expect(context.environment(taskTitle: "test")["GITLAB_MR_AUTHOR"] == "Anna White")
    }

    @Test("only feedback from other people on my open MRs matches")
    func authorFeedback() throws {
        let review = try makeTodo(action: "review_submitted", author: "me")
        let comment = try makeTodo(action: "mentioned", author: "me", fragment: "#note_42")
        let description = try makeTodo(action: "mentioned", author: "me")
        let otherMR = try makeTodo(action: "directly_addressed", author: "anna", fragment: "#note_42")
        let selfComment = try makeTodo(action: "directly_addressed", author: "me", actor: "me", fragment: "#note_42")
        let closed = try makeTodo(action: "review_requested", author: "anna", state: "closed")
        let issue = try makeTodo(action: "review_requested", author: "anna", type: "Issue")

        #expect(TodoAutomationEvent(todo: review, username: "me") == .authorFeedback)
        #expect(TodoAutomationEvent(todo: comment, username: "me") == .authorFeedback)
        #expect(TodoAutomationEvent(todo: description, username: "me") == nil)
        let otherEvent = try #require(TodoAutomationEvent(todo: otherMR, username: "me"))
        #expect(!otherEvent.accepts(author: try #require(otherMR.target.author), username: "me"))
        #expect(TodoAutomationEvent(todo: selfComment, username: "me") == nil)
        #expect(TodoAutomationEvent(todo: closed, username: "me") == nil)
        #expect(TodoAutomationEvent(todo: issue, username: "me") == nil)
    }

    @MainActor
    @Test("existing installations opt in explicitly and completed launches survive reload")
    func settingsRoundTrip() throws {
        let name = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        #expect(!settings.automation.reviewRequested.isEnabled)
        #expect(!settings.automation.authorFeedback.isEnabled)

        settings.automation.authorFeedback.isEnabled = true
        settings.automation.authorFeedback.runner = .shell
        settings.automation.authorFeedback.command = "printf '%s' \"$GITLAB_MR_URL\""
        let key = TodoAutomationReceipt(host: "gitlab.example.org", username: "me", todoID: 42)
        settings.automationReceipts.insert(key)
        settings.save()

        let reloaded = SettingsManager(defaults: defaults)
        #expect(reloaded.automation == settings.automation)
        #expect(reloaded.automationReceipts.contains(key))
        #expect(!reloaded.automationReceipts.contains(.init(host: "gitlab.example.org", username: "other", todoID: 42)))
    }

    @Test("the fallback keeps Duo comments without a TODO and yields to matching GitLab TODOs")
    func fallbackCoverage() throws {
        let discussions = try JSONDecoder().decode([GitLabMergeRequestDiscussion].self, from: Data("""
        [{"notes":[
          {"id":42,"author":{"id":7,"username":"GitLabDuo"},"system":false,"resolvable":true,"resolved":false},
          {"id":43,"author":{"id":8,"username":"another-reviewer"},"system":false,"resolvable":true,"resolved":false},
          {"id":44,"author":{"id":9,"username":"me"},"system":false,"resolvable":true,"resolved":false},
          {"id":45,"author":{"id":7,"username":"GitLabDuo"},"system":false,"resolvable":true,"resolved":true}
        ]}]
        """.utf8))
        let comment = try makeTodo(action: "mentioned", author: "me", fragment: "#note_42")
        let open = GitLabMergeRequestDiscussion.unresolvedFeedback(in: discussions, excluding: 9)
        func remaining(_ todos: [Todo]) -> [Int] {
            TodoAutomationEvent.feedbackWithoutTodo(
                open, todos: todos, host: "gitlab.example.org", projectID: comment.project.id, iid: 1220, username: "me"
            ).compactMap(\.id)
        }
        #expect(remaining([]) == [42, 43])
        #expect(remaining([comment]) == [43])
    }

    @MainActor
    @Test("Codex follow-up permissions and remote-proof order are explicit without requiring an MR skill", arguments: [true, false])
    func codexFollowUpUsesLocalGitLabRead(pushAllowed: Bool) async throws {
        let todo = try makeTodo(action: "mentioned", author: "me", fragment: "#note_42")
        let suite = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .blocked, summary: "Fixture has no remote write permission"), output: "")
        })
        let automation = TodoAutomationService(canAutomate: { _ in true }, jobCoordinator: coordinator)
        settings.automation.allowFollowUpPush = pushAllowed
        settings.automation.codexReviewModel = .astra
        settings.automation.codexReviewThinking = .high

        let acknowledge = try await automation.prepareToAcknowledge(
            todo, event: .authorFeedback, host: "gitlab.example.org", username: "me",
            settings: settings, glab: GlabService(), manual: true, isPending: { true }
        )
        #expect(!acknowledge)
        let handoff = try #require(settings.assistantHandoffs.first)
        #expect(handoff.title == "cards-api !1220 (Own)")
        #expect(handoff.key.access == .gitLabRead)
        #expect(handoff.feedbackTodos == [todo.feedbackIdentity])
        #expect(handoff.manual == true)
        #expect(SettingsManager(defaults: defaults).pendingTodoAcknowledgements.isEmpty)
        let prompt = handoff.prompt
        #expect(prompt.contains("glab"))
        #expect(handoff.followUpPushAllowed == pushAllowed)
        #expect(handoff.reviewModel == nil && handoff.reviewThinking == nil)
        #expect(handoff.codingModel == .astra && handoff.codingThinking == .high)
        if pushAllowed {
            #expect(prompt.contains("without a separate push prompt"))
            let target = "--host gitlab.example.org --project-id 1 --iid 1220"
            let run = "--run-id \(handoff.id.uuidString.lowercased())"
            let commands = prompt.split(separator: "`").filter { $0.contains("author_follow_up.py") }
            let status = try #require(commands.firstIndex { $0.contains(" status \(target) \(run)") })
            let verify = try #require(commands.firstIndex {
                $0.contains(" verify \(target) \(run) --head-sha <tested-pushed-sha> --evidence-file")
            })
            let seal = try #require(commands.firstIndex {
                $0.contains(" seal \(target) --verification-id <returned-id> --draft-ids")
            })
            #expect(status < verify && verify < seal)
            #expect(prompt.contains("For likely manual, unclassified or uncertain source comments, leave drafts private"))
            #expect(prompt.contains("private `draft_notes` endpoint"))
            #expect(prompt.contains("Never substitute a published note or a chat-only draft"))
        } else {
            #expect(prompt.contains("Automatic author-follow-up push is OFF"))
            #expect(prompt.contains("do not push, save author-follow-up response drafts, or publish anything"))
            #expect(!prompt.contains("--evidence-file"))
            #expect(!prompt.contains("save replies as GitLab drafts"))
        }
        #expect(prompt.hasPrefix("\(todo.targetURL.absoluteString)\n\ncards-api !1220 (Own)\n\n"))
        #expect(prompt.contains("Start your final update with a clickable Markdown link"))
        #expect(prompt.contains("git worktree add --detach"))
        if pushAllowed { #expect(prompt.contains("Get my explicit approval before publishing")) }
        #expect(!prompt.contains("<gitlab-evidence>"))
        #expect(prompt.contains("load and follow the applicable installed MR skills"))
        #expect(prompt.contains("only the indicated feedback"))
        #expect(prompt.contains("Do not perform a fresh general code review of my own MR"))
        #expect(prompt.contains("Do not create merge requests"))
        #expect(prompt.contains("Preserve unrelated and user-created drafts"))
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.isWorking(on: handoff.key.work), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(settings.assistantHandoffs.first?.execution?.state == .blocked)
        #expect(settings.assistantHandoffs.first?.deliveredFeedbackTodos.isEmpty == true)
        #expect(settings.pendingTodoAcknowledgements.isEmpty)
    }

    @MainActor
    @Test func claudeFollowUpRecordsTheSelectedCodingModelAndEffort() async throws {
        let todo = try makeTodo(action: "mentioned", author: "me", fragment: "#note_42")
        let suite = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        settings.automation.assistant = .claude
        settings.automation.claudeCodingModel = .fable
        settings.automation.claudeCodingThinking = .max
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .blocked, summary: "Fixture has no remote write permission"), output: "")
        })
        let automation = TodoAutomationService(canAutomate: { _ in true }, jobCoordinator: coordinator)

        _ = try await automation.prepareToAcknowledge(
            todo, event: .authorFeedback, host: "gitlab.example.org", username: "me",
            settings: settings, glab: GlabService(), manual: true, isPending: { true }
        )

        let handoff = try #require(settings.assistantHandoffs.first)
        #expect(handoff.key.assistant == .claude)
        #expect(handoff.claudeCodingModel == .fable && handoff.codingThinking == .max)
        #expect(handoff.codingModel == nil && handoff.reviewModel == nil)
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.isWorking(on: handoff.key.work), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    @Test(arguments: [true, false])
    func reviewAcknowledgementWaitsForSuccessfulExecution(manual: Bool) async throws {
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let name = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        settings.automation.reviewRequested.isEnabled = true
        settings.automation.reviewRequested.markDoneOnSuccess = !manual
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .succeeded, summary: "Fixture review completed"), output: "")
        })
        let service = TodoAutomationService(canAutomate: { _ in true }, jobCoordinator: coordinator)
        #expect(try await !service.prepareToAcknowledge(todo, event: .reviewRequested,
            host: "gitlab.example.org", username: "me", settings: settings, glab: GlabService(),
            manual: manual, isPending: { true }))
        #expect(settings.pendingTodoAcknowledgements.isEmpty)
        let handoff = try #require(settings.assistantHandoffs.first)
        #expect(handoff.feedbackTodos == [todo.feedbackIdentity])
        let deadline = ContinuousClock.now + .seconds(5)
        while coordinator.isWorking(on: handoff.key.work), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(settings.assistantHandoffs.first?.deliveredFeedbackTodos == [todo.feedbackIdentity])
    }

    @MainActor
    @Test func queuedManualAssistantTaskDoesNotAcknowledgeTodo() async throws {
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let name = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        let service = TodoAutomationService(canAutomate: { _ in false })
        settings.automationReceipts.insert(.init(host: "gitlab.example.org", username: "me", todoID: todo.id))
        #expect(try await !service.prepareToAcknowledge(todo, event: .reviewRequested,
            host: "gitlab.example.org", username: "me", settings: settings, glab: GlabService(),
            manual: true, isPending: { true }))
        #expect(settings.pendingTodoAcknowledgements.isEmpty)
    }

    @MainActor
    @Test func automaticShellRequiresCLIWhileManualShellCanRun() async throws {
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let name = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        settings.automation.reviewRequested.isEnabled = true
        settings.automation.reviewRequested.runner = .shell
        settings.automation.reviewRequested.projects = "bank/cards-api"
        settings.automation.reviewRequested.command = "exit 0"
        let service = TodoAutomationService(canAutomate: { _ in false })
        #expect(try await !service.prepareToAcknowledge(todo, event: .reviewRequested,
            host: "gitlab.example.org", username: "me", settings: settings, glab: GlabService(), isPending: { true }))
        #expect(settings.automationReceipts.isEmpty && settings.automationAttemptReceipts.isEmpty)
        #expect(try await service.prepareToAcknowledge(todo, event: .reviewRequested,
            host: "gitlab.example.org", username: "me", settings: settings, glab: GlabService(),
            manual: true, isPending: { true }))
    }

    @MainActor @Test(arguments: [true, false])
    func policyCancellationStopsARunningShellWithoutAcknowledgingTodo(manual: Bool) async throws {
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let suite = "CancelShell.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "started")
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        settings.automation.reviewRequested.isEnabled = true
        settings.automation.reviewRequested.runner = .shell
        settings.automation.reviewRequested.projects = "bank/cards-api"
        settings.automation.reviewRequested.command = "touch '\(marker.path)'; sleep 30"
        let service = TodoAutomationService(canAutomate: { _ in true })
        let worker = Task {
            try await service.prepareToAcknowledge(todo, event: .reviewRequested,
                host: "gitlab.example.org", username: "me", settings: settings, glab: GlabService(),
                manual: manual, isPending: { true })
        }
        defer { worker.cancel() }
        let startDeadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        var scope = settings.automation.scope
        scope[.init(host: "gitlab.example.org", username: "me", projectID: 1, iid: 99)] = .paused
        service.cancelRunningScripts(outsideScope: scope)
        try await Task.sleep(for: .milliseconds(100))
        #expect(service.actionState(for: todo, host: "gitlab.example.org", username: "me",
                                    settings: settings, available: []) == .running)
        scope[.init(host: "gitlab.example.org", username: "me", projectID: 1, iid: 1220)] = .paused
        service.cancelRunningScripts(outsideScope: scope)
        if manual {
            try await Task.sleep(for: .milliseconds(100))
            #expect(service.actionState(for: todo, host: "gitlab.example.org", username: "me",
                                        settings: settings, available: []) == .running)
        }
        service.cancelRunningScripts()
        let stopDeadline = ContinuousClock.now + .seconds(2)
        while service.actionState(for: todo, host: "gitlab.example.org", username: "me",
                                  settings: settings, available: []) == .running, ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(service.actionState(for: todo, host: "gitlab.example.org", username: "me",
                                    settings: settings, available: []) == .failed)
        #expect(settings.automationReceipts.isEmpty && settings.pendingTodoAcknowledgements.isEmpty)
        worker.cancel()
        _ = try? await worker.value
    }

    @MainActor
    @Test func freshAuthoredDraftObservationStopsOnlyTheMatchingAutomaticShell() async throws {
        let suite = "LiveDraftShell.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        settings.glabPath = URL(fileURLWithPath: "/usr/bin/false")
        settings.resolvedHost = "gitlab.example.org"
        settings.automation.authorFeedback.isEnabled = true
        settings.automation.authorFeedback.runner = .shell
        settings.automation.authorFeedback.projects = "bank/cards-api"
        settings.automation.authorFeedback.command = "touch \"\(folder.path)/$GITLAB_TODO_ID\"; sleep 30"
        let glab = GlabService()
        glab.resolvedHost = "gitlab.example.org"
        glab.currentUsername = "me"
        let service = TodoAutomationService(canAutomate: { _ in true })
        let monitor = TodoMonitorService(settings: settings, glab: glab, automation: service)
        defer { monitor.stopTimer() }
        func request(_ iid: Int, draft: Bool) throws -> GitLabMergeRequest {
            try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(#"{"project_id":1,"iid":\#(iid),"author":{"id":3,"username":"me","name":"Me"},"title":"Fixture","web_url":"https://gitlab.example.org/bank/cards-api/-/merge_requests/\#(iid)","state":"opened","draft":\#(draft),"sha":"abc","source_branch":"feature","target_branch":"main","labels":[]}"#.utf8))
        }
        let callback = try #require(monitor.authoredMergeRequests.onObservedMergeRequests)
        await callback([try request(1220, draft: false), try request(1221, draft: false)], Date())
        let automatic = try makeTodo(action: "mentioned", author: "me", fragment: "#note_42", id: 42)
        let manual = try makeTodo(action: "mentioned", author: "me", fragment: "#note_43", id: 43)
        let sibling = try makeTodo(action: "mentioned", author: "me", fragment: "#note_44", id: 44, iid: 1221)
        let workers = [(automatic, false), (manual, true), (sibling, false)].map { todo, manual in
            Task {
                try await service.prepareToAcknowledge(todo, event: .authorFeedback,
                    host: "gitlab.example.org", username: "me", settings: settings, glab: glab,
                    manual: manual, isPending: { true })
            }
        }
        defer {
            service.cancelRunningScripts()
            for worker in workers { worker.cancel() }
        }
        let startDeadline = ContinuousClock.now + .seconds(5)
        while ![42, 43, 44].allSatisfy({ FileManager.default.fileExists(atPath: folder.appending(path: String($0)).path) }),
              ContinuousClock.now < startDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require([42, 43, 44].allSatisfy { FileManager.default.fileExists(atPath: folder.appending(path: String($0)).path) })
        func state(_ todo: Todo) -> TodoAutomationService.ActionState? {
            service.actionState(for: todo, host: "gitlab.example.org", username: "me", settings: settings, available: [])
        }
        #expect(state(automatic) == .running && state(manual) == .running && state(sibling) == .running)
        await callback([try request(1220, draft: true)], Date())
        let stopDeadline = ContinuousClock.now + .seconds(2)
        while state(automatic) == .running, ContinuousClock.now < stopDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state(automatic) == .failed)
        #expect(state(manual) == .running)
        #expect(state(sibling) == .running)
        #expect(settings.automationReceipts.isEmpty && settings.pendingTodoAcknowledgements.isEmpty)
        service.cancelRunningScripts()
        for worker in workers { _ = try? await worker.value }
    }

    @MainActor
    @Test("a repeat review on the same MR runs once for its new to-do ID")
    func shellReceipt() async throws {
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let repeatRequest = try makeTodo(action: "review_requested", author: "anna", id: 43)
        let name = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        let glab = GlabService()
        let automation = TodoAutomationService(canAutomate: { _ in true })

        settings.automation.reviewRequested.isEnabled = true
        settings.automation.reviewRequested.markDoneOnSuccess = true
        settings.automation.reviewRequested.runner = .shell
        settings.automation.reviewRequested.projects = "bank/cards-api"
        settings.automation.reviewRequested.command = """
            [ "$GITLAB_TASK_TITLE" = "cards-api !1220 (Anna W)" ] &&
            [ "$GITLAB_PROJECT_PATH" = "bank/cards-api" ] &&
            [ "$GITLAB_TODO_EVENT" = "review_requested" ]
            """

        func run(_ todo: Todo) async throws -> Bool {
            let event = try #require(TodoAutomationEvent(todo: todo, username: "me"))
            return try await automation.prepareToAcknowledge(
                todo, event: event, host: "gitlab.example.org", username: "me",
                settings: settings, glab: glab, isPending: { true }
            )
        }

        #expect(try await run(todo))
        settings.automation.reviewRequested.command = "exit 17"
        #expect(try await run(todo))

        settings.automation.reviewRequested.command = #"[ "$GITLAB_TODO_ID" = "43" ]"#
        #expect(try await run(repeatRequest))
        #expect(Set(settings.automationReceipts.map(\.todoID)) == [42, 43])

        let acknowledgement = TodoActionAcknowledgement(host: "gitlab.example.org", username: "me", todo: todo.feedbackIdentity)
        settings.pendingTodoAcknowledgements.insert(acknowledgement)
        func prune(_ ids: Set<Int>) {
            automation.prune(fetchedIDs: ids, host: "gitlab.example.org", username: "me", settings: settings)
        }

        prune([43])
        #expect(Set(settings.automationReceipts.map(\.todoID)) == [42, 43])
        #expect(Set(settings.automationAttemptReceipts.map(\.todoID)) == [42, 43])
        #expect(settings.pendingTodoAcknowledgements.contains(acknowledgement))
        prune([42, 43])
        prune([43])
        #expect(settings.pendingTodoAcknowledgements.contains(acknowledgement))
        #expect(try await run(todo))
        prune([43])
        #expect(Set(settings.automationReceipts.map(\.todoID)) == [43])
        #expect(Set(settings.automationAttemptReceipts.map(\.todoID)) == [43])
        #expect(!settings.pendingTodoAcknowledgements.contains(acknowledgement))
        settings.automation.reviewRequested.command = "exit 17"
        #expect(try await run(repeatRequest))
        await #expect(throws: (any Error).self) { try await run(todo) }
        #expect(try await !run(todo))
    }

    @MainActor
    @Test("legacy shell rules leave review assignments and their to-dos available")
    func legacyShellRuleLeavesReviewAssignmentAndTodoAvailable() async throws {
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([todo]).write(to: folder.appending(path: "inbox.json"))
        let request = """
        {"project_id":1,"iid":1220,"author":{"id":3,"username":"anna","name":"Anna White"},
         "title":"Review","web_url":"https://gitlab.example.org/bank/cards-api/-/merge_requests/1220",
         "state":"opened","draft":false,"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
         "source_project_id":1,"source_branch":"feature","target_project_id":1,"target_branch":"main",
         "labels":[],"has_conflicts":false}
        """
        try request.write(to: folder.appending(path: "mr.json"), atomically: true, encoding: .utf8)
        let glab = folder.appending(path: "glab")
        try Data("""
            #!/bin/sh
            set -eu
            cd "$(dirname "$0")"
            case "$*" in
                'config get host') echo gitlab.example.org; exit 0 ;;
                'auth status') echo 'Logged in to gitlab.example.org as me' >&2; exit 0 ;;
                'api --paginate /todos?per_page=100&state=pending --hostname gitlab.example.org')
                    cat inbox.json; exit 0 ;;
                'api --method POST /todos/42/mark_as_done --hostname gitlab.example.org')
                    touch acknowledged; echo '{}'; exit 0 ;;
            esac
            case "$2" in
                /user) echo '{"id":1,"username":"me"}' ;;
                /merge_requests?scope=created_by_me*) echo '[]' ;;
                /merge_requests?scope=all*) printf '['; cat mr.json; printf ']' ;;
                /projects/1/merge_requests/1220) cat mr.json ;;
                */draft_notes*|*/discussions*|*/reviewers*) echo '[]' ;;
                *) exit 100 ;;
            esac
            """.utf8).write(to: glab)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: glab.path)
        let suite = "LegacyScriptMonitor.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.glabPath = glab
        settings.onboardingCompleted = true
        settings.notificationsEnabled = false
        settings.automation.reviewRequested.isEnabled = true
        settings.automation.reviewRequested.markDoneOnSuccess = true
        settings.automation.reviewRequested.runner = .shell
        settings.automation.reviewRequested.projects = "bank/cards-api"
        let actionLog = folder.appending(path: "action.log")
        settings.automation.reviewRequested.command = "echo run >> '\(actionLog.path)'"
        let monitor = TodoMonitorService(settings: settings, automation: TodoAutomationService(canAutomate: { _ in true }))
        defer { monitor.stopTimer() }
        let deadline = ContinuousClock.now + .seconds(5)
        while monitor.lastRefresh == nil || monitor.isLoading, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(monitor.lastRefresh != nil && !monitor.isLoading)
        await monitor.refreshNow()
        #expect(monitor.lastError == nil)
        #expect(monitor.visibleTodos.map(\.id) == [42])
        #expect(settings.mrActionIntents.isEmpty)
        #expect(settings.routedMRTodoReceipts.isEmpty)
        #expect(settings.assistantHandoffs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: actionLog.path))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "acknowledged").path))
        let assignmentDeadline = ContinuousClock.now + .seconds(5)
        while monitor.reviewedMergeRequestItems.isEmpty, ContinuousClock.now < assignmentDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let board = monitor.boardSnapshot
        #expect(board.reviewed.map(\.id.iid) == [1220])
        #expect(board.otherTodos.map(\.id) == [42])
    }

    @MainActor
    @Test("a click bypasses automatic scope and prevents a later duplicate")
    func manualDispatch() async throws {
        let todo = try makeTodo(action: "review_requested", author: "anna")
        let event = try #require(TodoAutomationEvent(todo: todo, username: "me"))
        let name = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        let service = TodoAutomationService(canAutomate: { _ in true })
        let glab = GlabService()
        settings.automation.reviewRequested.runner = .shell
        settings.automation.reviewRequested.projects = "bank/cards-api"
        settings.automation.reviewRequested.command = "exit 0"
        settings.automation.scope.mode = .selected
        settings.automation.reviewRequested.isEnabled = true
        let automatic = try await service.prepareToAcknowledge(
            todo, event: event, host: "gitlab.example.org", username: "me", settings: settings,
            glab: glab, isPending: { true }
        )
        #expect(!automatic)
        #expect(settings.automationReceipts.isEmpty)
        let acknowledge = try await service.prepareToAcknowledge(
            todo, event: event, host: "gitlab.example.org", username: "me", settings: settings,
            glab: glab, manual: true, isPending: { true }
        )
        #expect(acknowledge)
        #expect(settings.automationReceipts.count == 1)

        settings.automation.reviewRequested.command = "exit 41"
        _ = try await service.prepareToAcknowledge(
            todo, event: event, host: "gitlab.example.org", username: "me", settings: settings,
            glab: glab, isPending: { true }
        )
        #expect(settings.automationReceipts.count == 1)
    }

    @MainActor
    @Test("click and automatic polling share a reservation before awaiting MR details")
    func sharedReservation() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }

        let todo = try makeTodo(action: "review_requested", author: "anna", hasTargetAuthor: false)
        let event = try #require(TodoAutomationEvent(todo: todo, username: "me"))
        let executable = folder.appending(path: "glab")
        try Data("""
            #!/bin/sh
            set -eu
            cd "$(dirname "$0")"
            touch lookup-started
            for i in 1 2 3 4 5 6 7 8 9 10; do
                [ ! -f release-lookup ] || break
                sleep 0.1
            done
            printf '%s\\n' '{"author":{"id":3,"username":"anna","name":"Anna White"}}'
            """.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let name = "MergeTetherTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.selectedAssistant = .codex
        settings.automation.packageDecision = .enabled
        let glab = GlabService()
        glab.glabPath = executable
        let service = TodoAutomationService(canAutomate: { _ in true })
        settings.automation.reviewRequested.runner = .shell
        settings.automation.reviewRequested.projects = "bank/cards-api"
        settings.automation.reviewRequested.command = "mkdir '\(folder.path)/launched-once'"
        settings.automation.reviewRequested.isEnabled = true
        let automatic = Task {
            try await service.prepareToAcknowledge(
                todo, event: event, host: "gitlab.example.org", username: "me",
                settings: settings, glab: glab, isPending: { true }
            )
        }
        let lookupDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < lookupDeadline {
            if FileManager.default.fileExists(atPath: folder.appending(path: "lookup-started").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "lookup-started").path))
        _ = try await service.prepareToAcknowledge(
            todo, event: event, host: "gitlab.example.org", username: "me",
            settings: settings, glab: glab, manual: true, isPending: { true }
        )
        try Data().write(to: folder.appending(path: "release-lookup"))
        _ = try await automatic.value
        #expect(settings.automationReceipts.count == 1)
    }

    private func makeTodo(
        action: String,
        author: String,
        actor: String = "peter",
        fragment: String = "",
        state: String = "opened",
        type: String = "MergeRequest",
        id: Int = 42,
        iid: Int = 1220,
        hasTargetAuthor: Bool = true
    ) throws -> Todo {
        let targetAuthor = hasTargetAuthor ? #", "author": {"id": 3, "username": "\#(author)", "name": "Anna White"}"# : ""
        let json = """
        [{
          "id": \(id), "action_name": "\(action)", "target_type": "\(type)",
          "target_url": "https://gitlab.example.org/bank/cards-api/-/merge_requests/\(iid)\(fragment)",
          "body": "Title", "created_at": "2026-11-04T10:00:00Z", "state": "pending",
          "project": {"id": 1, "name_with_namespace": "Bank / Cards API", "path_with_namespace": "bank/cards-api"},
          "author": {"id": 2, "username": "\(actor)", "name": "Peter Reviewer"},
          "target": {"iid": \(iid), "state": "\(state)"\(targetAuthor)}
        }]
        """
        return try #require(GlabService.decodeTodos(Data(json.utf8)).first)
    }
}
