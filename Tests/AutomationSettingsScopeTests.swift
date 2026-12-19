import Foundation
import SwiftUI
import Testing
@testable import MergeTether

struct AutomationSettingsScopeTests {
    @MainActor @Test(arguments: [TodoAutomationEvent.reviewRequested, .authorFeedback])
    func restoringTaskInstructionsOnlyChangesThatPromptInTheDraft(_ event: TodoAutomationEvent) throws {
        let domain = "AutomationSettingsScopeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = SettingsManager(defaults: defaults)
        settings.automation.applyPreset(.trusted, for: .codex)
        settings.automation.reviewRequested.promptTemplate = "Review {url}."
        settings.automation.authorFeedback.promptTemplate = "Follow up with {actor}."
        try #require(settings.save())
        let saved = settings.automation
        let editor = SettingsPolicyEditor(settings: settings)
        let key: WritableKeyPath<AutomationSettings, AutomationRule> =
            event == .reviewRequested ? \.reviewRequested : \.authorFeedback
        editor.draft[keyPath: key].titleTemplate = "Custom {repo}"
        editor.draft[keyPath: key].projects = "team/repository"
        editor.draft[keyPath: key].promptTemplate = ""
        #expect(editor.hasIncompleteRule)
        var expected = editor.draft
        expected[keyPath: key].promptTemplate = AutomationSettings()[event].promptTemplate
        let binding = Binding(get: { editor.draft }, set: { editor.draft = $0 })
        let view = AutomationRuleTemplateSettings(automation: binding, rule: key)
        #expect(!view.promptHeader.isDefault)
        view.promptHeader.restoreDefault()
        #expect(view.promptHeader.isDefault)
        #expect(editor.draft == expected)
        #expect(!editor.hasIncompleteRule)
        #expect(settings.automation == saved)
        editor.revert(settings: settings)
        #expect(editor.draft == saved)
    }

    @MainActor @Test func restoringCommentInstructionsRemovesOnlyTheCustomCriteria() {
        var draft = AutomationSettings()
        draft.applyPreset(.trusted, for: .codex)
        let expected = draft
        draft.aiCommentCriteria = "My criteria"
        let binding = Binding(get: { draft }, set: { draft = $0 })
        SettingsPromptHeader.commentAssessment(binding).restoreDefault()
        #expect(draft.aiCommentCriteriaOverride == nil)
        #expect(draft == expected)
    }

    @MainActor @Test func clearingFilterInstructionsLeavesTheFilterAndInboxChoiceAlone() {
        var draft = IncomingReviewFilterSettings(enabled: true, criteria: "Skip drafts", showHiddenReviewsInInbox: false)
        let binding = Binding(get: { draft }, set: { draft = $0 })
        SettingsPromptHeader.reviewFilter(binding).restoreDefault()
        #expect(draft == IncomingReviewFilterSettings(enabled: true, showHiddenReviewsInInbox: false))
        #expect(draft.activeCriteria == nil)
    }

    @MainActor @Test func clearingActionCriteriaKeepsPromptChecksAndOtherDecisionsIntact() {
        var draft = AutomationSettings()
        draft.applyPreset(.full, for: .codex)
        draft.autoApproveMode = .prompt
        draft.autoMergeMode = .prompt
        draft.autoApprovePrompt.criteria = "Only small reviews"
        draft.autoMergePrompt.criteria = "Only release branches"
        let binding = Binding(get: { draft }, set: { draft = $0 })
        SettingsPromptHeader.action(binding.autoApprovePrompt, title: .Settings.settingsAutomationApprovalPrompt).restoreDefault()
        #expect(draft.autoApproveMode == .prompt && draft.autoApprovePrompt.criteria.isEmpty)
        #expect(draft.autoMergeMode == .prompt && draft.autoMergePrompt.criteria == "Only release branches")
        SettingsPromptHeader.action(binding.autoMergePrompt, title: .Settings.settingsAutomationMergePrompt).restoreDefault()
        #expect(draft.autoMergeMode == .prompt && draft.autoMergePrompt.criteria.isEmpty)
    }

    @MainActor @Test func enablingDoesNotPromiseToResumePausedAutomation() throws {
        let domain = "AutomationSettingsScopeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = SettingsManager(defaults: defaults)
        let editor = SettingsPolicyEditor(settings: settings)
        #expect(editor.activationMessage(settings: settings) == nil)

        editor.automationEnabled = true
        #expect(editor.activationMessage(settings: settings) == .AutomationProfiles.enableAfterApply)
        #expect(settings.setAutomationGloballyEnabled(false))
        #expect(editor.activationMessage(settings: settings) == .AutomationProfiles.staysPaused)
        #expect(settings.setAutomationGloballyEnabled(true))
        settings.recordPersistenceFailure("reReviewReceipts")
        #expect(editor.activationMessage(settings: settings) == .AutomationProfiles.staysPaused)
        editor.automationEnabled = false
        #expect(editor.activationMessage(settings: settings) == nil)
    }

    @MainActor @Test(arguments: [AutomationPackageDecision.undecided, .disabled, .enabled])
    func previewIsReadOnlyAndMatchesTheNextActivation(_ decision: AutomationPackageDecision) throws {
        let domain = "AutomationSettingsScopeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let settings = SettingsManager(defaults: defaults)
        let editor = SettingsPolicyEditor(settings: settings)
        let saved = settings.automation
        if decision != .undecided {
            editor.draft.applyPreset(.trusted, for: .codex)
            editor.draft.autoMergeMode = .prompt
            editor.draft.authorFeedback.projects = "team/repository"
            editor.draft.packageDecision = decision
        }
        editor.draft.scope.mode = .selected
        let draft = editor.draft
        let custom = editor.sessionCustom
        let preview = editor.enabledConfiguration
        #expect(editor.draft == draft)
        #expect(editor.sessionCustom == custom)
        #expect(preview.packageDecision == .enabled && preview.scope.mode == .selected)
        if decision == .undecided {
            #expect(preview.matchingPreset == .safe)
        } else {
            #expect(preview.autoMergeMode == .prompt && preview.authorFeedback.projects == "team/repository")
        }
        editor.automationEnabled = true
        #expect(editor.draft == preview)
        editor.automationEnabled = false
        #expect(editor.enabledConfiguration == preview)
        #expect(settings.automation == saved)
    }

    @Test(arguments: [false, true])
    func publishAllRoundTripDoesNotActivatePausedAccountRulesOrPublicActions(usingReset: Bool) throws {
        var draft = AutomationSettings()
        draft.applyPreset(.safe, for: .codex)
        let account = PublicationIdentity(host: "gitlab.example.test", entityID: 7, label: "@reviewer")
        draft.publicationRestrictions.accountRules = [.init(accountID: 3, identity: account, reviewFindings: .on, replies: .always)]
        let original = draft

        if usingReset { draft.resetPublication(to: .full) }
        else { draft.setPublishAllComments(true) }
        #expect(AutomationDefaultActions(configuration: draft).publication == .all)
        #expect(!draft.allowAutomaticPublicActions)
        draft.publicationExceptions.accountRules.removeAll()
        draft.autoReplyEnabled = false
        draft.setPublishAllComments(false)
        draft.publicationExceptions.requireAI = true
        draft = try JSONDecoder().decode(AutomationSettings.self, from: JSONEncoder().encode(draft))
        #expect(!draft.autoReplyEnabled)
        draft.autoReplyEnabled = true
        #expect(draft.publishesAllComments)
        draft.setPublishAllComments(false)

        #expect(AutomationDefaultActions(configuration: draft).publication == .manual)
        #expect(draft == original)
    }

    @Test func disablingCommentsDoesNotChangeLegacyDraftsOrOtherProfilePermissions() throws {
        var draft = AutomationSettings()
        draft.applyPreset(.safe, for: .codex)
        let legacy = try JSONDecoder().decode(AutomationSettings.self, from: JSONEncoder().encode(draft))
        #expect(legacy.autoReplyEnabled && legacy.showsPublicationExceptions)
        #expect(legacy.publicationMode.rawValue == "manual")
        draft.autoReplyEnabled = false
        #expect(draft.matchingPreset == nil)
        #expect(!draft.hasIndependentPublicationRules)
        #expect(AutomationDefaultActions(configuration: draft).publication == .disabled)
        #expect(!AutomationDefaultActions(configuration: draft).publishesWithOtherPublicActionsOff)
        let snapshot = try #require(AutomationProfileSnapshot.custom(from: draft))
        draft.applyPreset(.trusted, for: .codex)
        snapshot.apply(to: &draft)
        #expect(!draft.autoReplyEnabled && !draft.showsPublicationExceptions)
        #expect(!draft.automaticPublicationPolicy.hasAutomaticPublication)
        #expect(draft.authorFeedback.isEnabled)
        #expect(!draft.allowFollowUpPush)
        draft.autoReplyEnabled = true
        #expect(draft.matchingPreset == .safe)
    }

    @Test func accountDefaultsDescribeInheritedBehaviorWithoutTheRowOverrides() {
        let identity = PublicationIdentity(host: "gitlab.example.test", entityID: 7, label: "@reviewer")
        var draft = AutomationSettings()
        draft.applyPreset(.trusted, for: .codex)
        draft.publicationRestrictions.accountRules = [.init(accountID: 3, identity: identity, reviewFindings: .on, replies: .always)]
        func defaults(bot: Bool = false, alwaysAsk: Bool = false) -> PublicationAccountDefaults {
            draft.publicationDefaults(for: identity, isBot: bot, alwaysAsk: alwaysAsk)
        }
        #expect(defaults().findings == .draft)
        #expect(defaults().replies == .aiLooking)
        #expect(defaults(alwaysAsk: true).replies == .draft)
        #expect(defaults(bot: true).replies == .publish)
        draft.setAutomaticAIReplies(false)
        #expect(defaults().replies == .draft)
        #expect(defaults(bot: true).replies == .publish)
        draft.publicationRestrictions.allowBotReplies = false
        draft.publicationRestrictions.mergeRequestAuthors = [identity]
        draft.publicationRestrictions.publishWithinFilters = true
        draft.publicationFiltersChanged()
        #expect(defaults().findings == .publish)
        #expect(defaults().replies == .publish)
        draft.reviewRequested.isEnabled = false
        #expect(defaults().findings == .disabled)
        draft.publicationRestrictions.sourceCommentAuthors = [.init(host: identity.host, entityID: 8, label: "@other")]
        #expect(defaults().replies == .draft)
        draft.autoReplyEnabled = false
        draft.autoReplyEnabled = true
        #expect(draft.publicationRestrictions.accountRules.first?.replies == .always)
    }

    @Test(arguments: [AutomationPublicationMode.manual, .aiReplies, .filtered, .all])
    func autoReplyRestoresTheEnabledPolicyAcrossRestartAndProfileChanges(_ mode: AutomationPublicationMode) throws {
        var draft = AutomationSettings()
        draft.applyPreset(.trusted, for: .codex)
        draft.publicationMode = mode
        draft.publicationRestrictions.repositories = [
            .init(host: "gitlab.example.test", entityID: 1, label: "team/project")
        ]
        let original = draft
        #expect(draft.autoReplyEnabled)
        #expect(draft.showsPublicationExceptions == (mode != .all))
        draft.autoReplyEnabled = false
        #expect(!draft.autoReplyEnabled && !draft.showsPublicationExceptions)
        #expect(draft.publicationMode == .disabled)
        #expect(!draft.automaticPublicationPolicy.hasAutomaticPublication)

        let data = try JSONEncoder().encode(draft)
        draft = try JSONDecoder().decode(AutomationSettings.self, from: data)
        let snapshot = try #require(AutomationProfileSnapshot.custom(from: draft))
        draft.applyPreset(.safe, for: .codex)
        snapshot.apply(to: &draft)
        #expect(!draft.autoReplyEnabled && draft.authorFeedback.isEnabled)
        draft.autoReplyEnabled = true
        #expect(draft.publicationMode == original.publicationMode)
        #expect(draft.publicationRestrictions == original.publicationRestrictions)
        #expect(draft.hasIndependentPublicationRules == original.hasIndependentPublicationRules)
    }

    @Test func legacyDisabledWithoutAPreviousModeResumesWithDrafts() throws {
        let data = Data(#"{"packageDecision":"enabled","publicationPolicyMode":"disabled","publicationRestrictions":{"requireAI":true}}"#.utf8)
        var draft = try JSONDecoder().decode(AutomationSettings.self, from: data)
        #expect(!draft.autoReplyEnabled)
        draft.autoReplyEnabled = true
        #expect(draft.publicationMode == .manual && draft.showsPublicationExceptions)
        #expect(draft.publicationRulesPaused)
        #expect(!draft.automaticPublicationPolicy.hasAutomaticPublication)
        draft.enableSavedPublicationRules()
        #expect(draft.automaticAIReplies && !draft.publicationRulesPaused)
    }

    @Test func switchingCommentSettingsPreservesFilterChoicesAndLegacyAIReplies() {
        var draft = AutomationSettings()
        draft.applyPreset(.trusted, for: .codex)
        draft.publicationRestrictions = .init(repositories: [
            .init(host: "gitlab.example.org", entityID: 1, label: "team/repository")
        ], requireAI: false, allowBotReplies: true)
        let original = draft
        #expect(draft.showsPublicationExceptions && draft.publicationExceptions.requireAI)
        #expect(draft == original)
        draft.setPublishAllComments(true)
        #expect(!draft.showsPublicationExceptions)
        #expect(AutomationDefaultActions(configuration: draft).publication == .all)
        draft.autoReplyEnabled = false
        draft.autoReplyEnabled = true
        #expect(draft.publishesAllComments)
        draft.setPublishAllComments(false)
        #expect(draft.publicationMode == .aiReplies && draft.showsPublicationExceptions)
        #expect(draft.automaticAIReplies && draft.publicationRestrictions.allowBotReplies)
        #expect(draft.publicationRestrictions.repositories == original.publicationRestrictions.repositories)
        #expect(!draft.hasIndependentPublicationRules)
        #expect(draft == original)
    }

    @Test(arguments: [AutomationPublicationMode.filtered, .aiReplies, .manual], [false, true])
    func togglingPublishAllTwiceLeavesNoUnsavedChanges(_ mode: AutomationPublicationMode, requireAI: Bool) {
        var draft = AutomationSettings()
        draft.applyPreset(.trusted, for: .codex)
        draft.publicationMode = mode
        draft.publicationRestrictions = .init(requireAI: requireAI)
        let original = draft

        draft.setPublishAllComments(true)
        draft.setPublishAllComments(false)

        #expect(draft == original)
    }

    @Test func editingExceptionsFromDraftsNeverEnablesOtherActions() throws {
        var draft = AutomationSettings()
        draft.applyPreset(.safe, for: .codex)
        #expect(draft.showsPublicationExceptions && !draft.publicationRulesPaused)
        draft.publicationExceptions.allowBotReplies = true
        let saved = try JSONDecoder().decode(AutomationSettings.self, from: JSONEncoder().encode(draft))
        #expect(saved.publicationMode == .filtered && saved.automaticPublicationPolicy.allowsBotReplies)
        #expect(saved.hasGlobalPublicationConsent && !saved.allowAutomaticPublicActions)
        draft.publicationExceptions.allowBotReplies = false
        #expect(draft.showsPublicationExceptions && !draft.automaticPublicationPolicy.hasAutomaticPublication)
        draft.publicationExceptions.requireAI = true
        #expect(draft.automaticAIReplies)
        draft.publicationExceptions.requireAI = false
        #expect(AutomationDefaultActions(configuration: draft).publication == .manual)
        draft.setPublishAllComments(true)
        let actions = AutomationDefaultActions(configuration: draft)
        #expect(actions.publication == .all && actions.publishesWithOtherPublicActionsOff)
        #expect(actions.merge == .off && actions.approval == .off)
        #expect(!actions.followUpPush && !actions.conflictPush)
        draft.setPublishAllComments(false)
        #expect(!draft.automaticPublicationPolicy.hasAutomaticPublication)
    }

    @Test func addingScopeFromDraftsRequiresExplicitPermissionToPublish() {
        var draft = AutomationSettings()
        draft.applyPreset(.safe, for: .codex)
        let identity = PublicationIdentity(host: "gitlab.example.org", entityID: 7, label: "@reviewer")
        draft.publicationExceptions.mergeRequestAuthors = [identity]
        #expect(!draft.publicationRestrictions.publishesWithinFilters)
        #expect(!draft.automaticPublicationPolicy.hasAutomaticPublication)
        draft.publicationExceptions.accountRules = [.init(accountID: 3, identity: identity, reviewFindings: .on)]
        #expect(draft.automaticPublicationPolicy.hasAutomaticPublication)
        #expect(!draft.automaticPublicationPolicy.requiresAI)
        draft.publicationExceptions.accountRules.removeAll()
        #expect(!draft.automaticPublicationPolicy.hasAutomaticPublication)
        draft.publicationExceptions.publishWithinFilters = true
        #expect(draft.automaticPublicationPolicy.hasAutomaticPublication)
    }

    @Test func readingAndTogglingSavedInactiveRulesDoesNotGrantConsent() {
        var draft = AutomationSettings()
        draft.applyPreset(.trusted, for: .codex)
        draft.allowAutomaticPublicActions = false
        let original = draft
        #expect(draft.showsPublicationExceptions && draft.publicationRulesPaused)
        draft.autoReplyEnabled = true
        draft.setPublishAllComments(false)
        draft.publicationExceptions.allowBotReplies = false
        #expect(draft == original && !draft.hasGlobalPublicationConsent)
        #expect(AutomationDefaultActions(configuration: draft).publication == .manual)
        draft.setPublishAllComments(true)
        #expect(draft.publishesAllComments && draft.hasGlobalPublicationConsent)
        draft.setPublishAllComments(false)
        #expect(draft == original)
        draft.enableSavedPublicationRules()
        #expect(draft.hasGlobalPublicationConsent && !draft.allowAutomaticPublicActions)
    }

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
