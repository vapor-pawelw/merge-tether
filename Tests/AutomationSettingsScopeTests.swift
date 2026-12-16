import Foundation
import Testing
@testable import MergeTether

struct AutomationSettingsScopeTests {
    @Test func overviewShowsDefaultsForEachPreset() {
        var configuration = AutomationSettings()
        configuration.applyPreset(.safe, for: .codex)
        var summary = AutomationDefaultActions(configuration: configuration)
        #expect(summary.publication == .manual)
        #expect(summary.approval == .off && summary.merge == .off)
        #expect(!summary.followUpPush && !summary.conflictPush)

        configuration.applyPreset(.trusted, for: .codex)
        summary = AutomationDefaultActions(configuration: configuration)
        #expect(summary.publication == .aiReplies)
        #expect(summary.approval == .on && summary.merge == .off)
        #expect(summary.followUpPush && summary.conflictPush)

        configuration.applyPreset(.full, for: .codex)
        summary = AutomationDefaultActions(configuration: configuration)
        #expect(summary.publication == .all && summary.merge == .on)
    }

    @Test func overviewHonorsIndependentPublicationAndPublicActionConsent() {
        var configuration = AutomationSettings()
        configuration.applyPreset(.trusted, for: .codex)
        configuration.allowAutomaticPublicActions = false
        #expect(AutomationDefaultActions(configuration: configuration).publication == .manual)

        configuration.setPublishAllComments(true)
        let summary = AutomationDefaultActions(configuration: configuration)
        #expect(summary.publication == .all)
        #expect(summary.approval == .off && summary.merge == .off)
        #expect(!summary.followUpPush && !summary.conflictPush)

        configuration.publicationMode = .filtered
        configuration.publicationRestrictions = .init()
        #expect(AutomationDefaultActions(configuration: configuration).publication == .manual)
    }

    @Test func overviewShowsConfiguredDefaultsDuringGlobalPause() {
        var configuration = AutomationSettings()
        configuration.applyPreset(.full, for: .codex)
        configuration.autoMergeMode = .prompt
        configuration.conflictTasksEnabled = false
        configuration.isGloballySuspended = true
        let summary = AutomationDefaultActions(configuration: configuration)
        #expect(summary.merge == .prompt)
        #expect(summary.followUpPush && !summary.conflictPush)
    }

    @Test func savingAgentSettingsPreservesNewerScopeEdits() {
        var current = AutomationSettings()
        let mr = MRAutomationScope.Target(host: "gitlab.example.org", username: "me", projectID: 1, iid: 42)
        var draft = current
        draft.codexReviewThinking = .low
        current.scope.mode = .selected
        current.scope[mr] = .active
        let merged = draft.preservingScope(from: current)
        #expect(merged.codexReviewThinking == .low)
        #expect(merged.scope.resolve(mr).active && merged.scope.mode == .selected)
    }
}
