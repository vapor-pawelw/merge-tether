import Foundation
import Testing
@testable import MergeTether

@MainActor
@Suite("Job permissions")
struct JobPermissionTests {
    private let work = AssistantAutomationRunner.MergeRequestWork(host: "gitlab.example.org", projectID: 1, iid: 2)

    private func followUpJob(manual: Bool, allowsPush: Bool = false) -> AssistantAutomationRunner.Handoff {
        .init(id: UUID(), key: .init(assistant: .codex, work: work, username: "me", workspace: "", access: .gitLabRead),
              title: "Follow up", prompt: "", createdAt: Date(), allowsPush: allowsPush, followUpPushAllowed: true,
              execution: .init(state: .running), manual: manual)
    }

    @Test func jobsTheUserStartsKeepPermissionsInManualAndWithAutomationSwitchedOff() {
        // given
        var configured = AutomationSettings()
        configured.applyPreset(.full, for: .codex)
        var manualPreset = configured
        manualPreset.applyPreset(.manual, for: .codex)
        var suspended = configured
        suspended.isGloballySuspended = true

        for configuration in [manualPreset, suspended] {
            // then
            #expect(configuration.permitsFollowUpPush(manual: true))
            #expect(!configuration.permitsFollowUpPush(manual: false))
            #expect(configuration.permitsOwnThreadResolution(manual: true))
            #expect(!configuration.permitsOwnThreadResolution(manual: false))
            #expect(configuration.permitsConflictPush(project: "group/repo", manual: true))
            #expect(!configuration.permitsConflictPush(project: "group/repo"))
        }
        #expect(configured.permitsFollowUpPush(manual: false) && configured.permitsConflictPush(project: "group/repo"))
    }

    @Test func untouchedDefaultsGrantNoWritesBeforeAPresetIsChosen() {
        // given
        let undecided = AutomationSettings()

        // then
        #expect(undecided.allowFollowUpPush && undecided.autoResolveOwnReviewThreads)
        #expect(!undecided.permitsFollowUpPush(manual: true))
        #expect(!undecided.permitsOwnThreadResolution(manual: true))
        #expect(!undecided.permitsConflictPush(project: "group/repo", manual: true))
    }

    @Test func permissionsStillBindJobsTheUserStarts() {
        // given
        var configuration = AutomationSettings()
        configuration.applyPreset(.full, for: .codex)
        configuration.applyPreset(.manual, for: .codex)

        // when
        configuration.allowFollowUpPush = false
        configuration.autoResolveOwnReviewThreads = false
        configuration.conflictPushProjects = "group/other"

        // then
        #expect(!configuration.permitsFollowUpPush(manual: true))
        #expect(!configuration.permitsOwnThreadResolution(manual: true))
        #expect(!configuration.permitsConflictPush(project: "group/repo", manual: true))
        configuration.allowAssistantTools = false
        #expect(!configuration.permitsConflictPush(project: "group/other", manual: true))
    }

    @Test func manualConflictPushDoesNotNeedAutomaticConflictTasks() {
        // given
        var configuration = AutomationSettings()
        configuration.applyPreset(.full, for: .codex)

        // when
        configuration.conflictTasksEnabled = false

        // then
        #expect(configuration.permitsConflictPush(project: "group/repo", manual: true))
        #expect(!configuration.permitsConflictPush(project: "group/repo"))
    }

    @Test func switchingToManualKeepsPermissionsButAFirstManualChoiceStartsWithoutThem() {
        // given
        var existing = AutomationSettings()
        existing.applyPreset(.full, for: .codex)

        // when
        existing.applyPreset(.manual, for: .codex)
        var fresh = AutomationSettings()
        fresh.applyPreset(.manual, for: .codex)

        // then
        #expect(existing.matchingPreset == .manual && !existing.hasEnabledAutomation)
        #expect(existing.allowFollowUpPush && existing.allowConflictPush)
        #expect(existing.allowAssistantTools && existing.autoResolveOwnReviewThreads)
        #expect(!existing.autoMergeEnabled && !existing.autoApproveEnabled && !existing.autoResolveAcceptedFeedback)
        #expect(!fresh.allowFollowUpPush && !fresh.allowConflictPush)
        #expect(!fresh.allowAssistantTools && !fresh.autoResolveOwnReviewThreads)
    }

    @Test func executorAcceptsUserStartedDeliveryButRejectsAutomaticDeliveryWhileSwitchedOff() throws {
        // given
        var configuration = AutomationSettings()
        configuration.applyPreset(.full, for: .codex)
        configuration.isGloballySuspended = true

        // then
        try AssistantJobExecutor.validateConfiguration(followUpJob(manual: true), automation: configuration)
        #expect(throws: AssistantJobExecutor.ExecutionError.self) {
            try AssistantJobExecutor.validateConfiguration(followUpJob(manual: false), automation: configuration)
        }
    }

    @Test func privateAutomaticWorkDoesNotRevokePushForJobsTheUserStarts() {
        // given
        var configuration = AutomationSettings()
        configuration.assistant = .codex
        configuration.allowFollowUpPush = true

        // when
        configuration.allowAutomaticPublicActions = false

        // then
        #expect(FollowUpVerificationStore.canPush(followUpJob(manual: true), configuration: configuration))
        #expect(!FollowUpVerificationStore.canPush(followUpJob(manual: false), configuration: configuration))
    }

    @Test(arguments: ["review", "follow-up", "diagnosis"])
    func disabledCommentsKeepReviewEvidenceAndDeliveryButNeverRequestDrafts(_ role: String) async throws {
        let suite = "DisabledWorkerComments.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.full, for: .codex)
        settings.automation.publicationMode = .disabled
        let coordinator = AssistantJobCoordinator(execute: { _, _ in
            .init(result: .init(status: .succeeded, summary: "Checked."), output: "")
        })
        let workflow: AssistantAutomationRunner.MRWorkflow? = switch role {
        case "review": .review
        case "follow-up": .followUp
        default: nil
        }
        let host = "disabled-\(UUID().uuidString.lowercased()).example.test"
        let work = AssistantAutomationRunner.MergeRequestWork(host: host, projectID: 1, iid: 2)
        let url = try #require(URL(string: "https://\(host)/team/repo/-/merge_requests/2"))
        let permission = FollowUpVerificationStore.recordURL(kind: "follow-up-runs", work: work, username: "me",
            in: FollowUpVerificationStore.directory)
        defer { try? FileManager.default.removeItem(at: permission.deletingLastPathComponent()) }
        let job = try await AssistantAutomationRunner.launch(.codex, title: "Check", mergeRequestURL: url,
            prompt: "Check this change.", workspace: "", work: work, username: "me", settings: settings,
            mrWorkflow: workflow, expectedHeadSHA: String(repeating: "a", count: 40), jobCoordinator: coordinator)
        defer { coordinator.cancel(job.id) }

        #expect(job.configurationSnapshot?.publicationMode == .disabled)
        #expect(job.prompt.contains("Comment mode is Disabled"))
        #expect(job.prompt.contains("Do not create, edit, delete or publish"))
        #expect(!job.prompt.contains("draft_notes"))
        #expect(!job.prompt.contains("Save warranted"))
        #expect(!job.prompt.contains("Save distinct new findings"))
        #expect(!job.prompt.contains("save a private reply"))
        #expect(!job.prompt.contains(" --draft-ids "))
        #expect(job.prompt.contains("record-verdict") == (role == "review"))
        #expect(job.prompt.contains(" --evidence-file ") == (role == "follow-up"))
        #expect((job.followUpPushAllowed == true) == (role == "follow-up"))
        if role == "follow-up" {
            let record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: permission)) as? [String: Any])
            #expect(record["draftRepliesAllowed"] as? Bool == false)
        }
    }

    @Test func disablingCommentsRevokesQueuedDraftInstructionsEvenForAJobTheUserStarted() throws {
        var configuration = AutomationSettings()
        configuration.applyPreset(.full, for: .codex)
        var job = followUpJob(manual: true)
        job.configurationSnapshot = configuration
        configuration.publicationMode = .disabled
        #expect(throws: AssistantJobExecutor.ExecutionError.disabledPermission) {
            try AssistantJobExecutor.validateConfiguration(job, automation: configuration)
        }
        job.configurationSnapshot = configuration
        try AssistantJobExecutor.validateConfiguration(job, automation: configuration)
        #expect(FollowUpVerificationStore.canPush(job, configuration: configuration))
    }
}
