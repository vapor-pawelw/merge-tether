import Foundation
import SwiftUI
import Testing
@testable import MergeTether

@MainActor
struct AutomationProfileHistoryTests {
    @Test(arguments: [false, true])
    func returningToCustomRestoresSharedMergePermissionAndIndependentPublishing(_ enabled: Bool) throws {
        var source = AutomationSettings()
        source.applyPreset(.trusted, for: .codex)
        source.autoMergeWithOtherAssignees = enabled
        source.autoMergeMode = .prompt
        source.allowAutomaticPublicActions = false
        if enabled { source.setAutomaticAIReplies(true) }
        source.startNewReviewsAutomatically = false
        let snapshot = try #require(AutomationProfileSnapshot.custom(from: source))
        let reloaded = try JSONDecoder().decode(AutomationProfileSnapshot.self, from: JSONEncoder().encode(snapshot))

        var target = AutomationSettings()
        target.applyPreset(enabled ? .safe : .full, for: .codex)
        reloaded.apply(to: &target)
        #expect(target.autoMergeWithOtherAssignees == enabled)
        #expect(target.hasGlobalPublicationConsent == enabled)
        #expect(!target.hasAutomaticPublicActionConsent)
        #expect(target.autoMergeMode == .prompt)
        #expect(AutomationProfileSnapshot(target) == snapshot)
    }

    @Test func legacyCustomDoesNotAcquirePublicationOrSharedMergePermissionFromTheSelectedProfile() throws {
        var source = customSettings()
        source.allowAutomaticPublicActions = false
        let snapshot = AutomationProfileSnapshot(source)
        var data = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        data.removeValue(forKey: "mergeWithOtherAssignees")
        data.removeValue(forKey: "independentPublicationRules")
        let legacy = try JSONDecoder().decode(AutomationProfileSnapshot.self, from: JSONSerialization.data(withJSONObject: data))

        var target = AutomationSettings()
        target.applyPreset(.full, for: .codex)
        target.allowAutomaticPublicActions = false
        target.setPublishAllComments(true)
        legacy.apply(to: &target)
        #expect(!target.autoMergeWithOtherAssignees)
        #expect(!target.hasGlobalPublicationConsent)
    }

    @Test(arguments: ["consent", "publicActions", "eventOff", "eventPreview", "eventNotify", "projects", "ready"])
    func infrastructureRetryConfigurationReflectsPrerequisitesWithoutErasingTheSavedChoice(_ missing: String) {
        var configuration = AutomationSettings()
        configuration.applyPreset(.trusted, for: .codex)
        configuration.workflowRules[.pipelineFailure].mode = .assistant
        configuration.workflowRules[.pipelineFailure].projects = "team/repo"
        configuration.workflowRules[.pipelineFailure].retryInfrastructureFailure = true
        switch missing {
        case "consent": configuration.packageDecision = .disabled
        case "publicActions": configuration.allowAutomaticPublicActions = false
        case "eventOff": configuration.workflowRules[.pipelineFailure].mode = .off
        case "eventPreview": configuration.workflowRules[.pipelineFailure].mode = .preview
        case "eventNotify": configuration.workflowRules[.pipelineFailure].mode = .notify
        case "projects": configuration.workflowRules[.pipelineFailure].projects = " , \n "
        default: break
        }
        let before = configuration
        #expect(configuration.canConfigureInfrastructureRetry == (missing == "ready"))
        #expect(configuration == before)
        #expect(configuration.workflowRules[.pipelineFailure].retryInfrastructureFailure)
        #expect(AutomationProfileSnapshot(configuration).infrastructureRetry)
    }

    @Test func appManagedInfrastructureRetryDoesNotRequireWorkerToolPermission() {
        var configuration = AutomationSettings()
        configuration.applyPreset(.trusted, for: .codex)
        configuration.workflowRules[.pipelineFailure].mode = .assistant
        configuration.workflowRules[.pipelineFailure].projects = "team/repo"
        configuration.allowAssistantTools = false
        #expect(configuration.canConfigureInfrastructureRetry)
    }

    @Test(arguments: [false, true])
    func savedCustomProfileRestoresItsExplicitBotPermission(_ bots: Bool) throws {
        try fixture { defaults, settings in
            var configuration = customSettings()
            configuration.publicationRestrictions.allowBotReplies = bots
            let snapshot = try #require(AutomationProfileSnapshot.custom(from: configuration))
            #expect(settings.automationProfileHistory.save(snapshot))
            let reloaded = SettingsManager(defaults: defaults)
            let restored = try #require(reloaded.automationProfileHistory.lastGood)
            var target = AutomationSettings()
            target.applyPreset(.trusted, for: .codex)
            restored.apply(to: &target)
            #expect(target.publicationRestrictions.allowBotReplies == bots)
            #expect(!target.allowFollowUpPush)
            #expect(target.matchingPreset == nil)
        }
    }

    @Test func aLegacyCustomSnapshotDoesNotInheritNewBotPermissionFromItsRestoreTarget() throws {
        try fixture { defaults, _ in
            let snapshot = try #require(AutomationProfileSnapshot.custom(from: customSettings()))
            var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
            fields.removeValue(forKey: "botReplies")
            defaults.set(try JSONSerialization.data(withJSONObject: fields), forKey: AutomationProfileHistoryStore.key)
            let settings = SettingsManager(defaults: defaults)
            let restored = try #require(settings.automationProfileHistory.lastGood)
            var target = AutomationSettings()
            target.applyPreset(.trusted, for: .codex)
            #expect(target.publicationRestrictions.allowBotReplies)
            restored.apply(to: &target)
            #expect(!target.publicationRestrictions.allowBotReplies)
            #expect(!target.allowFollowUpPush && target.matchingPreset == nil)
            #expect(settings.automationProfileHistory.failure == nil)
        }
    }

    private func fixture(faults: Bool = false, _ body: (UserDefaults, SettingsManager) throws -> Void) throws {
        let suite = "AutomationProfileHistoryTests.\(UUID())"
        let defaults: UserDefaults = try #require(faults ? PersistenceFaultDefaults(suiteName: suite) : UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, SettingsManager(defaults: defaults))
    }

    private func customSettings() -> AutomationSettings {
        var configuration = AutomationSettings()
        configuration.applyPreset(.trusted, for: .codex)
        configuration.allowFollowUpPush = false
        return configuration
    }

    @Test func savedCustomSurvivesChoosingAnotherProfileAndRestoresAfterReload() throws {
        try fixture { defaults, settings in
            settings.automation = customSettings()
            let custom = try #require(AutomationProfileSnapshot.custom(from: settings.automation))
            #expect(settings.save())
            #expect(settings.automationProfileHistory.save(custom))
            settings.automation.applyPreset(.full, for: .codex)
            #expect(settings.save())
            let restored = SettingsManager(defaults: defaults)
            #expect(restored.automation.matchingPreset == .full)
            #expect(restored.automationProfileHistory.lastGood == custom)
            var draft = restored.automation
            var history = restored.automationProfileHistory.available(for: draft)
            let selection = AutomationSettingsProfilePicker.selection(for: Binding(get: { draft }, set: { draft = $0 }),
                lastCustom: Binding(get: { history }, set: { history = $0 }))
            selection.wrappedValue = .custom
            #expect(selection.wrappedValue == .custom && !draft.allowFollowUpPush && draft.autoApproveEnabled)
            #expect(draft.baselinePreset == .full && restored.automation.matchingPreset == .full)
            #expect(restored.automationProfileHistory.lastGood == custom)
        }
    }

    @Test func unsavedCustomCanBeRecoveredInTheFormWithoutPersistingOrReplacingLaterParameters() throws {
        try fixture { defaults, settings in
            settings.automation.applyPreset(.manual, for: .codex)
            #expect(settings.save())
            var draft = customSettings()
            let custom = try #require(AutomationProfileSnapshot.custom(from: draft))
            var history: AutomationProfileSnapshot?
            let selection = AutomationSettingsProfilePicker.selection(for: Binding(get: { draft }, set: { draft = $0 }),
                lastCustom: Binding(get: { history }, set: { history = $0 }))
            selection.wrappedValue = .preset(.full)
            #expect(history == custom && selection.wrappedValue == .preset(.full))
            draft.codexReviewModel = .terra
            draft.authorFeedback.promptTemplate = "Later custom instructions"
            draft.scope.mode = .selected
            draft.publicationRestrictions.repositories = [.init(host: "gitlab.example.test", entityID: 7, label: "Later repository")]
            draft.workflowRules[.pipelineFailure].projects = "later/pipeline"
            draft.workerExecutionTimeout = .init(defaultLimit: .init(minutes: 90), projectOverrides: [
                .init(host: "gitlab.example.test", projectID: 7, limit: .init(minutes: 120))
            ])
            selection.wrappedValue = .custom
            #expect(!draft.allowFollowUpPush && draft.autoApproveEnabled)
            #expect(draft.codexReviewModel == .terra && draft.authorFeedback.promptTemplate == "Later custom instructions")
            #expect(draft.scope.mode == .selected && draft.publicationRestrictions.repositories.first?.entityID == 7)
            #expect(draft.workflowRules[.pipelineFailure].projects == "later/pipeline")
            #expect(draft.workerExecutionTimeout.defaultLimit.minutes == 90)
            #expect(draft.workerExecutionTimeout.limit(host: "gitlab.example.test", projectID: 7).minutes == 120)
            #expect(defaults.object(forKey: AutomationProfileHistoryStore.key) == nil)
            let reopened = SettingsManager(defaults: defaults)
            #expect(reopened.automation.matchingPreset == .manual)
            #expect(reopened.automationProfileHistory.available(for: reopened.automation) == nil)
        }
    }

    @Test func aPublicMatchWinsOverCustomHistoryAndChangingHistoryDoesNotNotifyRuntimePolicy() throws {
        try fixture { _, settings in
            settings.automation.applyPreset(.full, for: .codex)
            #expect(settings.save())
            let custom = try #require(AutomationProfileSnapshot.custom(from: customSettings()))
            var policyChanges = 0
            settings.onAutomationChanged = { _ in policyChanges += 1 }
            #expect(settings.automationProfileHistory.save(custom))
            #expect(settings.save())
            #expect(policyChanges == 0 && settings.automation.matchingPreset == .full)
            var draft = customSettings()
            var history: AutomationProfileSnapshot? = custom
            let selection = AutomationSettingsProfilePicker.selection(for: Binding(get: { draft }, set: { draft = $0 }),
                lastCustom: Binding(get: { history }, set: { history = $0 }))
            draft.allowFollowUpPush = true
            #expect(selection.wrappedValue == .preset(.trusted))
            #expect(history == custom)
        }
    }

    @Test func currentSavedCustomIsAnInMemorySeedAndTakesPriorityOverAnOlderSnapshot() throws {
        try fixture { defaults, settings in
            let old = try #require(AutomationProfileSnapshot.custom(from: customSettings()))
            #expect(settings.automationProfileHistory.save(old))
            settings.automation = customSettings()
            settings.automation.autoApproveEnabled = false
            #expect(settings.save())
            let current = try #require(AutomationProfileSnapshot.custom(from: settings.automation))
            let reopened = SettingsManager(defaults: defaults)
            #expect(reopened.automationProfileHistory.lastGood == old)
            #expect(reopened.automationProfileHistory.available(for: reopened.automation) == current)
            #expect(reopened.automationProfileHistory.lastGood == old)
        }
    }

    @Test func corruptOptionalHistoryLeavesLivePermissionsAndTheirJournalUnchanged() throws {
        try fixture { defaults, settings in
            settings.automation.applyPreset(.full, for: .codex)
            #expect(settings.save())
            let before = defaults.data(forKey: "automation")
            defaults.set(Data("corrupt history".utf8), forKey: AutomationProfileHistoryStore.key)
            let restored = SettingsManager(defaults: defaults)
            #expect(restored.automationProfileHistory.lastGood == nil && restored.automationProfileHistory.failure == .read)
            #expect(restored.automation.matchingPreset == .full && restored.automaticPublicWritesAllowed)
            #expect(restored.persistenceDegraded.isEmpty && defaults.data(forKey: "automation") == before)
        }
    }

    @Test func anUnrelatedSafetyHoldDoesNotMisreportASuccessfulConfigurationAndHistorySave() throws {
        try fixture { defaults, initial in
            initial.automation.applyPreset(.safe, for: .codex)
            #expect(initial.save())
            defaults.set(Data("corrupt safety journal".utf8), forKey: "reReviewReceipts")
            let held = SettingsManager(defaults: defaults)
            #expect(held.acceptedAutomation.matchingPreset == .safe)
            held.automation.applyPreset(.trusted, for: .codex)
            #expect(!held.automaticActionsAllowed)
            #expect(held.save())
            #expect(held.acceptedAutomation == held.automation)
            #expect(held.acceptedAutomation.matchingPreset == .trusted)
            let custom = try #require(AutomationProfileSnapshot.custom(from: customSettings()))
            #expect(held.automationProfileHistory.save(custom))
            #expect(held.automationProfileHistory.lastGood == custom)
            #expect(!held.automaticPublicWritesAllowed && held.persistenceDegraded.contains("reReviewReceipts"))
            let restored = SettingsManager(defaults: defaults)
            #expect(restored.automation == held.automation && restored.automationProfileHistory.lastGood == custom)
            #expect(!restored.automaticActionsAllowed)
        }
    }

    @Test(arguments: [false, true])
    func failedOptionalHistoryWriteOrSyncRetainsTheLastGoodSnapshotWithoutAPermissionHold(_ syncFailure: Bool) throws {
        try fixture(faults: true) { defaults, settings in
            let faults = try #require(defaults as? PersistenceFaultDefaults)
            settings.automation.applyPreset(.full, for: .codex)
            #expect(settings.save())
            let first = try #require(AutomationProfileSnapshot.custom(from: customSettings()))
            #expect(settings.automationProfileHistory.save(first))
            var nextConfiguration = customSettings()
            nextConfiguration.autoApproveEnabled = false
            let next = try #require(AutomationProfileSnapshot.custom(from: nextConfiguration))
            let previous = defaults.data(forKey: AutomationProfileHistoryStore.key)
            if syncFailure { faults.synchronizationFails = true }
            else { faults.rejectedKey = AutomationProfileHistoryStore.key }
            #expect(!settings.automationProfileHistory.save(next))
            #expect(settings.automationProfileHistory.lastGood == first)
            #expect(defaults.data(forKey: AutomationProfileHistoryStore.key) == previous)
            #expect(settings.automaticPublicWritesAllowed && settings.persistenceDegraded.isEmpty)
            faults.synchronizationFails = false
            faults.rejectedKey = nil
            let restored = SettingsManager(defaults: defaults)
            #expect(restored.automationProfileHistory.lastGood == first && restored.automation.matchingPreset == .full)
            #expect(settings.automationProfileHistory.save(next))
            #expect(settings.automationProfileHistory.lastGood == next)
        }
    }

    @Test func failedRuntimeSaveThenRevertUsesTheLastAcceptedProfileAndKeepsRetryAvailable() throws {
        try fixture(faults: true) { defaults, settings in
            let faults = try #require(defaults as? PersistenceFaultDefaults)
            settings.automation.applyPreset(.safe, for: .codex)
            #expect(settings.save())
            let accepted = settings.acceptedAutomation
            var state = AutomationSettingsSaveState(accepted: accepted)
            var draft = accepted
            draft.applyPreset(.trusted, for: .codex)
            state.begin()
            settings.automation = draft
            faults.synchronizationFails = true
            let saved = settings.save()
            state.runtimeSaved(settings.automation, succeeded: saved)
            #expect(!saved && settings.acceptedAutomation == accepted)
            #expect(settings.automation.matchingPreset == .trusted)
            draft = state.revert()
            #expect(draft.matchingPreset == .safe && state.failed)
            #expect(state.canApply(draft: draft, custom: nil, savedCustom: nil))
            #expect(settings.automationProfileHistory.available(for: settings.acceptedAutomation) == nil)
            #expect(defaults.object(forKey: AutomationProfileHistoryStore.key) == nil)
            let reopenedState = AutomationSettingsSaveState(accepted: settings.acceptedAutomation,
                runtimeSavePending: settings.acceptedAutomation != settings.automation)
            #expect(reopenedState.runtimeSavePending && reopenedState.failed)
            faults.synchronizationFails = false
        }
    }

    @Test func historyFailureAllowsRetryWhenRuntimeIsAlreadySavedAndRevertOnlyDropsPendingHistory() {
        var accepted = AutomationSettings()
        accepted.applyPreset(.full, for: .codex)
        var state = AutomationSettingsSaveState(accepted: accepted)
        state.begin()
        state.runtimeSaved(accepted, succeeded: true)
        state.historySaved(succeeded: false)
        #expect(state.canApply(draft: accepted, custom: nil, savedCustom: nil))
        #expect(!state.runtimeSavePending && state.failed)
        let reverted = state.revert()
        #expect(reverted == accepted && !state.failed)
        #expect(!state.canApply(draft: reverted, custom: nil, savedCustom: nil))
    }
}
