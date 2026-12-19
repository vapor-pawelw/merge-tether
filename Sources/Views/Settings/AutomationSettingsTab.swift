import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class SettingsPolicyEditor {
    var draft: AutomationSettings {
        didSet {
            if let custom = AutomationProfileSnapshot.custom(from: draft) { sessionCustom = custom }
        }
    }
    var sessionCustom: AutomationProfileSnapshot?
    var accountEdits = PublicationAccountEdits()
    private(set) var saveState: AutomationSettingsSaveState

    init(settings: SettingsManager) {
        let accepted = settings.acceptedAutomation
        draft = accepted
        sessionCustom = settings.automationProfileHistory.available(for: accepted)
        saveState = .init(accepted: accepted, runtimeSavePending: accepted != settings.automation.ignoringGlobalSuspension)
    }

    var automationEnabled: Bool {
        get { draft.packageDecision == .enabled }
        set {
            guard newValue != automationEnabled else { return }
            if newValue { draft = enabledConfiguration }
            else { draft.packageDecision = .disabled }
        }
    }

    /// Also used for the read-only preview. Turning automation back on must match what was shown.
    var enabledConfiguration: AutomationSettings {
        guard !automationEnabled else { return draft }
        var updated = draft
        updated.packageDecision = .enabled
        let usedManualDefaults = updated.baselinePreset == .manual
            && !updated.hasEnabledAutomation && !updated.allowAutomaticPublicActions
        if draft.packageDecision == .undecided || usedManualDefaults {
            updated.applyPreset(.safe, for: updated.selectedAssistant)
        }
        return updated
    }

    var hasIncompleteRule: Bool {
        automationEnabled && [draft.reviewRequested, draft.authorFeedback].contains { $0.isEnabled && !$0.isConfigured }
    }

    func canApply(in settings: SettingsManager) -> Bool {
        settings.configurationSaveBlock == nil && !hasIncompleteRule
    }

    func activationMessage(settings: SettingsManager) -> LocalizedStringResource? {
        guard automationEnabled != (saveState.accepted.packageDecision == .enabled) else { return nil }
        guard automationEnabled else { return .AutomationProfiles.disableAfterApply }
        guard settings.automationGloballyEnabled, settings.automaticActionsAllowed else {
            return .AutomationProfiles.staysPaused
        }
        return .AutomationProfiles.enableAfterApply
    }

    enum AutomaticWriteBlock: Equatable {
        case savedDataUnavailable, globalPause, automationDisabled, privateMode

        var message: LocalizedStringResource {
            switch self {
            case .savedDataUnavailable: .AutomationProfiles.writesBlockedBySavedData
            case .globalPause: .AutomationProfiles.writesBlockedByGlobalPause
            case .automationDisabled: .AutomationProfiles.writesBlockedByProfile
            case .privateMode: .AutomationProfiles.writesBlockedByPrivateMode
            }
        }
    }

    func automaticWriteBlock(settings: SettingsManager) -> AutomaticWriteBlock? {
        if !settings.automaticActionsAllowed { return .savedDataUnavailable }
        if !settings.automationGloballyEnabled { return .globalPause }
        if !draft.hasAutomaticActionConsent { return .automationDisabled }
        if !draft.hasAutomaticPublicActionConsent { return .privateMode }
        return nil
    }

    func updateScope(from settings: SettingsManager) {
        draft = draft.preservingScope(from: settings.configuredAutomation)
        saveState.updateSavedScope(settings.acceptedAutomation.scope)
    }

    func updateAgentPreferences(from settings: SettingsManager) {
        let accepted = settings.acceptedAutomation
        guard accepted.codingAgentPreferences != saveState.accepted.codingAgentPreferences ||
                accepted.assistant != saveState.accepted.assistant else { return }
        var updated = draft
        updated.assistant = accepted.assistant
        updated.codingAgentPreferences = accepted.codingAgentPreferences
        draft = updated
        saveState.updateSavedAgentPreferences(from: accepted)
    }

    func revert(settings: SettingsManager) {
        draft = saveState.revert()
        accountEdits = .init()
        sessionCustom = settings.automationProfileHistory.available(for: draft)
    }

    func assistantRequiringSetup(comparedTo current: AutomationSettings) -> AutomationAssistant? {
        var policy = draft
        policy.assistant = current.assistant
        policy.codingAgentPreferences = current.codingAgentPreferences
        return policy.requiresAssistantSetup(comparedTo: current) ? current.selectedAssistant : nil
    }

    func apply(monitor: TodoMonitorService) {
        let settings = monitor.settings
        guard canApply(in: settings) else { return }
        updateAgentPreferences(from: settings)
        if draft.aiCommentCriteriaOverride == nil { draft.aiCommentCriteria = AICommentOriginAssessor.criteriaInstructions }
        let custom = AutomationProfileSnapshot.custom(from: draft) ?? sessionCustom
        saveState.begin()
        settings.automation = draft.preservingScope(from: settings.automation)
        let saved = monitor.applySettings()
        saveState.runtimeSaved(settings.automation.ignoringGlobalSuspension, succeeded: saved)
        guard saved else { return }
        if !accountEdits.isEmpty {
            guard settings.removeImportedPublicationAccounts(accountEdits.removed, unmarkingBots: accountEdits.unmarkedBots) else {
                saveState.historySaved(succeeded: false)
                return
            }
            let hosts = Set(accountEdits.removed.union(accountEdits.unmarkedBots).map(\.host))
            accountEdits = .init()
            for service in monitor.enabledServices where service.glab.resolvedHost.map(hosts.contains) == true {
                service.synchronizeLocalAutomationAuthors()
                service.attention.invalidateCommentOriginPublication()
            }
        }
        if let custom {
            let historySaved = settings.automationProfileHistory.save(custom)
            saveState.historySaved(succeeded: historySaved)
            if historySaved { sessionCustom = custom }
        } else { saveState.historySaved(succeeded: true) }
    }
}

struct SettingsPolicyFooter: View {
    let monitor: TodoMonitorService
    let editor: SettingsPolicyEditor
    @Binding var page: AutomationSettingsTab.Page
    @State private var assistantToVerify: AutomationAssistant?

    var body: some View {
        let canApply = editor.canApply(in: monitor.settings)
        Divider()
        HStack(alignment: .center, spacing: 16) {
            if page == .overview && editor.automationEnabled {
                Button {
                    page = .advanced
                } label: {
                    Label(.Settings.settingsAutomationPageAdvanced, systemImage: "slider.horizontal.3")
                }
                .fixedSize()
            }
            if editor.hasIncompleteRule {
                Button {
                    let review = editor.draft.reviewRequested
                    page = review.isEnabled && !review.isConfigured ? .reviews : .feedback
                } label: {
                    Label(.AutomationProfiles.completeRule, systemImage: "exclamationmark.triangle")
                }
                .buttonStyle(.link)
                .help(Text(.Settings.settingsAutomationIncomplete))
            } else if canApply && editor.saveState.failed {
                Text(.AutomationProfiles.saveFailed).foregroundStyle(.red).font(.caption)
            } else if canApply, let message = editor.activationMessage(settings: monitor.settings) {
                Text(message).font(.caption).foregroundStyle(.secondary)
            } else if hasUnappliedChanges {
                Text(.AutomationProfiles.unsavedChanges).font(.caption).foregroundStyle(.secondary)
            } else if !editor.automationEnabled {
                Text(.AutomationProfiles.aboutEditing).font(.callout).foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            Button {
                editor.revert(settings: monitor.settings)
            } label: { Text(.AutomationProfiles.revert) }
            .disabled(editor.draft == editor.saveState.accepted
                && editor.sessionCustom == monitor.settings.automationProfileHistory.available(for: editor.saveState.accepted)
                && editor.accountEdits.isEmpty
                && !editor.saveState.failed)

            if canApply {
                Button {
                    if let assistant = editor.assistantRequiringSetup(comparedTo: monitor.settings.acceptedAutomation) {
                        assistantToVerify = assistant
                    } else { editor.apply(monitor: monitor) }
                } label: { Text(.Settings.settingsAutomationApply) }
                .buttonStyle(.borderedProminent)
                .disabled(!hasUnappliedChanges)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
        .sheet(item: $assistantToVerify) { assistant in
            AssistantSetupView(assistant: assistant) {
                guard editor.assistantRequiringSetup(comparedTo: monitor.settings.acceptedAutomation) == assistant else { return }
                editor.apply(monitor: monitor)
            }
        }
    }

    private var hasUnappliedChanges: Bool {
        !editor.accountEdits.isEmpty || editor.saveState.canApply(draft: editor.draft, custom: editor.sessionCustom,
            savedCustom: monitor.settings.automationProfileHistory.lastGood)
    }
}

struct AutomationSettingsTab: View {
    let monitor: TodoMonitorService
    private var settings: SettingsManager { monitor.settings }

    @Bindable private var editor: SettingsPolicyEditor
    @State private var page: Page
    @State private var isChoosingWorkspace = false
    @State private var needsVerificationSetup = false

    init(monitor: TodoMonitorService, initialPage: Page = .overview, editor: SettingsPolicyEditor? = nil) {
        self.monitor = monitor
        _page = State(initialValue: initialPage)
        self.editor = editor ?? SettingsPolicyEditor(settings: monitor.settings)
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsPersistenceNotice(settings: settings)
            if automationPaused && (editor.automationEnabled || settings.acceptedAutomation.packageDecision == .enabled) {
                Label(.AutomationProfiles.globallyPaused, systemImage: "pause.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.1))
            }
            if page == .overview {
                AutomationSettingsOverview(settings: settings, editor: editor, page: $page)
            } else {
                detailHeader
                Divider()
                if page == .scope {
                    AutomationScopeSettingsView(monitor: monitor)
                        .disabled(settings.configurationSaveBlock != nil)
                } else {
                    Form { detailFields }
                        .formStyle(.grouped)
                        .textFieldStyle(.roundedBorder)
                        .id(page)
                }
            }
            if page != .scope {
                SettingsPolicyFooter(monitor: monitor, editor: editor, page: $page)
            }
        }
        .onChange(of: editor.automationEnabled) { _, enabled in
            if !enabled && page != .scope { page = .overview }
        }
        .sheet(isPresented: $needsVerificationSetup) {
            let assistant = editor.draft.assistant
            AssistantSetupView(assistant: assistant) {
                guard editor.draft.selectedAssistant == assistant else { return }
                editor.draft.autoVerifyReReview = true
            }
        }
    }

    private var detailHeader: some View {
        HStack(spacing: 12) {
            Button {
                page = .overview
            } label: {
                Label(.Settings.settingsAutomationTab, systemImage: "chevron.backward")
            }
            .keyboardShortcut("[", modifiers: .command)
            Divider().frame(height: 17)
            Text(page.title).font(.headline)
            Spacer()
            if page.showsPublicPermission {
                AutomationPublicActionsToggle(isOn: $editor.draft.allowAutomaticPublicActions)
            } else if page == .scope {
                Text(settings.configurationSaveBlock == nil ? .Settings.settingsAutomationScopeImmediate : .Settings.settingsPersistenceReadOnly)
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 22).padding(.vertical, 14)
    }

    @ViewBuilder
    private var detailFields: some View {
        switch page {
        case .reviews: reviewFields
        case .feedback: feedbackFields
        case .workflow:
            MergeWorkflowSettingsSection(settings: $editor.draft, writeBlock: automaticWriteBlock)
        case .pushes: pushFields
        case .publication: publicationFields
        case .approval: approvalFields
        case .merge: mergeFields
        case .advanced: advancedFields
        case .overview, .scope: EmptyView()
        }
    }

    private var automaticWriteBlock: SettingsPolicyEditor.AutomaticWriteBlock? {
        editor.automaticWriteBlock(settings: settings)
    }

    @ViewBuilder
    private var reviewFields: some View {
        Section {
            effectToggle($editor.draft.reviewRequested.isEnabled, .AutomationProfiles.handleReviewRequests,
                         effect: editor.draft.reviewRequested.runner == .assistant ? .agent : nil)
                .disabled(!editor.draft.hasAutomaticActionConsent || editor.draft.reviewRequested.runner == .shell)
            checkpointToggle($editor.draft.startNewReviewsAutomatically, .AutomationProfiles.startReviews,
                             help: .Settings.settingsAutomationStartNewReviewsHelp, reset: .startNewReviews, effect: .agent)
                .disabled(!editor.draft.hasAutomaticActionConsent || !editor.draft.reviewRequested.isEnabled
                    || editor.draft.reviewRequested.runner != .assistant)
            AutomationRuleTemplateSettings(automation: $editor.draft, rule: \.reviewRequested)
        }

        Section {
            checkpointToggle($editor.draft.autoResolveOwnReviewThreads, .AutomationProfiles.resolveOwnThreads,
                             help: .Settings.settingsAutomationResolveOwnReviewThreadsHelp, reset: .ownThreadResolution)
            if settings.automaticActionsAllowed, editor.draft.permitsOwnThreadResolution(manual: true),
               automaticWriteBlock != nil {
                Text(.AutomationProfiles.manualJobsCanResolveThreads).font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text(.AutomationProfiles.reviewerActionsSection) }
        footer: { automaticWriteNote }
    }

    private var approvalFields: some View {
        Section {
            Group {
                HStack {
                    automaticActionPicker($editor.draft.autoApproveMode, .Settings.settingsAutomationCheckpointAutoApprove)
                        .help(Text(automationPaused ? .CommentAuthorship.commentAuthorshipAutomationPaused
                            : .Settings.settingsAutomationCheckpointAutoApproveHelp))
                    AutomationDefaultsResetButton(preset: editor.draft.baselinePreset) {
                        editor.draft.resetCheckpoint(.approval, to: $0)
                    }
                }
                if editor.draft.autoApproveMode == .prompt {
                    actionPromptEditor($editor.draft.autoApprovePrompt, .Settings.settingsAutomationApprovalPrompt)
                }
            }
            .disabled(automationPaused || !editor.draft.hasAutomaticActionConsent)
            .help(Text(automationPaused ? .CommentAuthorship.commentAuthorshipAutomationPaused
                : .Settings.settingsAutomationCheckpointAutoApproveHelp))
            Picker(selection: $editor.draft.autoApprovalThreshold) {
                Text(.Settings.settingsAutomationApprovalNoMajorIssues).tag(AutoApprovalThreshold.noMajorIssues)
                Text(.Settings.settingsAutomationApprovalNoCodeIssues).tag(AutoApprovalThreshold.noCodeIssues)
                Text(.Settings.settingsAutomationApprovalNoIssues).tag(AutoApprovalThreshold.noIssues)
            } label: {
                Text(.Settings.settingsAutomationApprovalThreshold)
            }
            .help(Text(automationPaused ? .CommentAuthorship.commentAuthorshipAutomationPaused
                : .Settings.settingsAutomationApprovalThresholdHelp))
            .disabled(automationPaused || !editor.draft.hasAutomaticActionConsent)
        } footer: {
            if automaticWriteBlock != nil { automaticWriteNote }
            else { Text(.Settings.settingsAutomationApprovalThresholdHelp) }
        }
    }

    @ViewBuilder
    private var feedbackFields: some View {
        Section {
            effectToggle($editor.draft.authorFeedback.isEnabled, .AutomationProfiles.handleAuthorFeedback,
                         effect: editor.draft.authorFeedback.runner == .assistant ? .agent : nil)
                .disabled(!editor.draft.hasAutomaticActionConsent || editor.draft.authorFeedback.runner == .shell)
            AutomationRuleTemplateSettings(automation: $editor.draft, rule: \.authorFeedback)
        }

        Section {
            Group {
                effectToggle(Binding(get: { editor.draft.autoVerifyReReview }, set: { enabled in
                    if enabled, let assistant = editor.draft.selectedAssistant,
                       assistant == settings.acceptedAutomation.selectedAssistant { needsVerificationSetup = true }
                    else { editor.draft.autoVerifyReReview = enabled }
                }), .AutomationProfiles.checkFeedback, effect: .aiCheck, detail: .Settings.settingsVerificationHelp)
                Toggle(isOn: $editor.draft.autoReReviewEnabled) {
                    Text(.AutomationProfiles.requestFollowUp)
                }
                .toggleStyle(.checkbox)
                checkpointToggle($editor.draft.autoResolveAcceptedFeedback, .AutomationProfiles.resolveAccepted,
                                 help: .AuthorFeedback.authorFeedbackSettingHelp, reset: .acceptedFeedbackResolution)
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(.Settings.settingsVerificationHelp)
                        Text(.Settings.settingsAutomationAutoReReviewHelp)
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.top, 8)
                } label: { Text(.AutomationProfiles.reReviewHelp) }
            }
            .disabled(!editor.draft.hasAutomaticActionConsent)
        } header: { Text(.AutomationProfiles.authorReviewCompletionSection) }
        footer: { automaticWriteNote }
    }

    @ViewBuilder
    private var automaticWriteNote: some View {
        if let automaticWriteBlock {
            Text(automaticWriteBlock.message).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var publicationFields: some View {
        let exceptions = PublicationRestrictionsSettingsView(automation: $editor.draft, globallyPaused: automationPaused,
            accountEdits: $editor.accountEdits, glab: monitor.glab, settings: monitor.settings)
        return Group {
            Section {
                Toggle(isOn: $editor.draft.autoReplyEnabled) {
                    Text(.AutomationProfiles.enableAutoReply)
                    if editor.draft.autoReplyEnabled { Text(.AutomationProfiles.autoReplyHelp) }
                }
                .toggleStyle(.switch)
                .accessibilityLabel(Text(.AutomationProfiles.enableAutoReply))
                .accessibilityHint(Text(editor.draft.autoReplyEnabled
                    ? .AutomationProfiles.autoReplyHelp : .PublicationPolicy.publicationDisabledHelp))
                if editor.draft.autoReplyEnabled {
                    otherReviewThreads
                } else {
                    Label {
                        Text(.PublicationPolicy.publicationDisabledHelp)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            if editor.draft.autoReplyEnabled {
                Section {
                    publishAll
                    if editor.draft.publicationRulesPaused {
                        HStack {
                            Text(.PublicationPolicy.publicationSavedRulesInactive)
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            Button { editor.draft.enableSavedPublicationRules() } label: {
                                Text(.AutomationProfiles.enableSavedRules)
                            }
                        }
                    }
                    if editor.draft.showsPublicationExceptions {
                        exceptions.replyDefaults.disabled(editor.draft.publicationRulesPaused)
                    }
                } footer: {
                    publicationNotes
                }
                if editor.draft.showsPublicationExceptions { exceptions }
            }
        }
        .disabled(automationPaused || !editor.draft.hasAutomaticActionConsent)
    }

    private var otherReviewThreads: some View {
        HStack {
            Toggle(isOn: $editor.draft.publishOtherReviewThreadReplies) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(.PublicationPolicy.publicationOtherReviewThreadReplies)
                    Text(.PublicationPolicy.publicationOtherReviewThreadRepliesHelp)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            AutomationDefaultsResetButton(preset: editor.draft.baselinePreset) {
                editor.draft.publishOtherReviewThreadReplies = $0.defaultPublishOtherReviewThreadReplies
            }
        }
    }

    private var publishAll: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(.PublicationPolicy.publicationPublishAll)
                Text(editor.draft.publishesAllComments ? .AutomationProfiles.allCommentsHelp : .AutomationProfiles.chooseACondition)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            AutomationDefaultsResetButton(preset: editor.draft.baselinePreset) { editor.draft.resetPublication(to: $0) }
            Toggle(isOn: Binding(get: { editor.draft.publishesAllComments }, set: { editor.draft.setPublishAllComments($0) })) {
                Text(.PublicationPolicy.publicationPublishAll)
            }
            .labelsHidden()
            .toggleStyle(.switch)
        }
    }

    @ViewBuilder
    private var publicationNotes: some View {
        if let automaticWriteBlock, automaticWriteBlock != .privateMode {
            automaticWriteNote
        } else {
            VStack(alignment: .leading, spacing: 4) {
                if editor.draft.showsPublicationExceptions && editor.draft.automaticAIReplies
                    && !editor.draft.publicationRestrictions.allowBotReplies {
                    Text(.AutomationProfiles.botsQualifyAsAI)
                }
                if !editor.draft.allowAutomaticPublicActions {
                    Text(AutomationDefaultActions(configuration: editor.draft).publishesWithOtherPublicActionsOff
                         ? .AutomationProfiles.explicitPublicationNote : .AutomationProfiles.independentPublicationHelp)
                }
                Text(.PublicationPolicy.publicationAutomaticAllHelp)
            }
        }
    }

    private var automationPaused: Bool { !settings.automationGloballyEnabled }

    @ViewBuilder
    private var pushFields: some View {
        Section {
            checkpointToggle($editor.draft.allowFollowUpPush, .AutomationProfiles.pushVerifiedFixes,
                             help: .Settings.settingsAutomationFollowUpPushHelp, reset: .followUpPush)
        } header: { Text(.AutomationProfiles.authorFeedbackSection) }
        footer: {
            if settings.automaticActionsAllowed, editor.draft.permitsFollowUpPush(manual: true), automaticWriteBlock != nil {
                Text(.AutomationProfiles.manualJobsCanPush)
            } else if !editor.draft.allowFollowUpPush {
                Text(.AutomationProfiles.fixesStayInSummary)
            }
        }

        Section {
            effectToggle($editor.draft.conflictTasksEnabled, .AutomationProfiles.prepareConflictFixes, effect: .agent)
                .disabled(!editor.draft.hasAutomaticActionConsent)
            Toggle(isOn: $editor.draft.allowConflictPush) {
                Text(.AutomationProfiles.pushConflictFixes)
            }
            .toggleStyle(.checkbox)
            .disabled(!editor.draft.allowAssistantTools)
            if !editor.draft.allowAssistantTools {
                Text(.AutomationProfiles.conflictPushNeedsProjectPermission).font(.caption).foregroundStyle(.secondary)
            } else if settings.automaticActionsAllowed && editor.draft.allowConflictPush
                && editor.draft.packageDecision != .undecided
                && (automaticWriteBlock != nil || !editor.draft.conflictTasksEnabled) {
                Text(.AutomationProfiles.manualConflictJobsCanPush).font(.caption).foregroundStyle(.secondary)
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: $editor.draft.allowAssistantTools) {
                        Text(.Settings.settingsAutomationAssistantTools)
                    }
                    .toggleStyle(.checkbox)
                    .help(Text(.Settings.settingsAutomationAssistantToolsHelp))
                    if editor.draft.allowAssistantTools || !editor.draft.assistantToolProjects.isEmpty {
                        TextField(text: $editor.draft.assistantToolProjects) {
                            Text(.AutomationProfiles.permissionRepositories)
                        }
                        .autocorrectionDisabled()
                        .disabled(!editor.draft.allowAssistantTools)
                    }
                    if editor.draft.allowConflictPush || !editor.draft.conflictPushProjects.isEmpty {
                        TextField(text: $editor.draft.conflictPushProjects) {
                            Text(.AutomationProfiles.pushRepositories)
                        }
                        .autocorrectionDisabled()
                        .disabled(!editor.draft.allowAssistantTools || !editor.draft.allowConflictPush)
                    }
                    Text(.AutomationProfiles.pushFiltersHelp).font(.caption).foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            } label: {
                HStack {
                    Text(.AutomationProfiles.projectPermissions)
                    Spacer()
                    if !editor.draft.allowAssistantTools {
                        Text(.Settings.settingsAutomationActionOff).foregroundStyle(.secondary)
                    } else if !MergeWorkflowRule.projectPaths(editor.draft.assistantToolProjects).isEmpty
                        || !MergeWorkflowRule.projectPaths(editor.draft.conflictPushProjects).isEmpty {
                        Text(.AutomationProfiles.eventFiltersSet).foregroundStyle(.secondary)
                    }
                }
            }
        } header: { Text(.AutomationProfiles.conflictSection) }
        footer: { automaticWriteNote }
    }

    private var mergeFields: some View {
        Section {
            automaticActionPicker($editor.draft.autoMergeMode, .Settings.settingsAutomationAutoMergeToggle)

            if editor.draft.autoMergeMode == .prompt {
                actionPromptEditor($editor.draft.autoMergePrompt, .Settings.settingsAutomationMergePrompt)
            }
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(isOn: $editor.draft.autoMergeAuthorOnly) {
                        Text(.Settings.settingsAutomationMergeAuthorOnly)
                    }
                    .toggleStyle(.checkbox)
                    .help(Text(.Settings.settingsAutomationMergeAuthorOnlyHelp))
                    if editor.draft.autoMergeEnabled {
                        Toggle(isOn: $editor.draft.autoMergeWithOtherAssignees) {
                            Text(.Settings.settingsAutomationAutoMergeWithOtherAssignees)
                        }
                        .toggleStyle(.checkbox)
                        TextField(text: $editor.draft.autoMergeProjects) {
                            Text(.Settings.settingsAutomationAutoMergeProjects)
                        }
                        .autocorrectionDisabled()
                        Text(.Settings.settingsAutomationAuthoredMergeRequestsProjectsHelp)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(.Settings.settingsAutomationAutoMergeHelp)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.top, 8)
            } label: {
                Text(.AutomationProfiles.mergeConditions)
            }
        } header: { Text(.AutomationProfiles.mergeSection) }
        footer: {
            if automaticWriteBlock != nil {
                automaticWriteNote
            } else if editor.draft.autoMergeEnabled {
                Text(.AutomationProfiles.mergeReadinessSummary)
            }
        }
        .disabled(automationPaused || !editor.draft.hasAutomaticActionConsent)
        .help(Text(automationPaused ? .CommentAuthorship.commentAuthorshipAutomationPaused : .Settings.settingsAutomationAutoMergeHelp))
    }

    private func automaticActionPicker(_ mode: Binding<AutomaticActionMode>, _ title: LocalizedStringResource) -> some View {
        Picker(selection: mode) {
            Text(.Settings.settingsAutomationActionOff).tag(AutomaticActionMode.off)
            Text(.Settings.settingsAutomationActionOn).tag(AutomaticActionMode.on)
            Text(.Settings.settingsAutomationActionByPrompt).tag(AutomaticActionMode.prompt)
        } label: { Text(title) }
        .labelsHidden()
        .pickerStyle(.segmented)
    }

    private func actionPromptEditor(_ prompt: Binding<AutomaticActionPrompt>, _ title: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsPromptHeader.action(prompt, title: title)
            TextField(text: prompt.criteria, axis: .vertical) { Text(title) }
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .lineLimit(3...8)
            Text(.AutomationProfiles.actionCriteriaHelp).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func effectToggle(_ isOn: Binding<Bool>, _ title: LocalizedStringResource,
                              effect: MRActionEffect?, detail: LocalizedStringResource? = nil) -> some View {
        let help = [effect?.actionDescription, detail].compactMap { $0 }
            .map { String(localized: $0) }.joined(separator: "\n")
        return Toggle(isOn: isOn) {
            HStack(spacing: 4) {
                Text(title)
                if effect == .agent || effect == .aiCheck {
                    CodingProviderIcon().foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.checkbox)
        .help(help)
        .accessibilityHint(help)
    }

    private func checkpointToggle(
        _ isOn: Binding<Bool>, _ title: LocalizedStringResource, help: LocalizedStringResource,
        reset: AutomationCheckpoint? = nil, effect: MRActionEffect? = nil
    ) -> some View {
        HStack {
            effectToggle(isOn, title, effect: effect, detail: help)
            if let reset {
                Spacer()
                AutomationDefaultsResetButton(preset: editor.draft.baselinePreset) {
                    editor.draft.resetCheckpoint(reset, to: $0)
                }
            }
        }
    }

    @ViewBuilder
    private var advancedFields: some View {
        Section {
            Toggle(isOn: $editor.draft.requiresAssignmentClaim) {
                Text(.Settings.settingsAutomationRequireAssignmentClaim)
            }
            .toggleStyle(.checkbox)
            .help(Text(.Settings.settingsAutomationRequireAssignmentClaimHelp))
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 10) {
                    SettingsPromptHeader.commentAssessment($editor.draft)
                    TextEditor(text: $editor.draft.aiCommentCriteria)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 210)
                        .accessibilityLabel(Text(.PublicationPolicy.publicationAiCommentCriteria))
                }
                .padding(.vertical, 8)
            } label: {
                HStack {
                    Text(.PublicationPolicy.publicationAiCommentCriteria)
                    Spacer()
                    if editor.draft.aiCommentCriteriaOverride != nil {
                        Text(.AutomationProfiles.customizedTitle).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                TextField(text: $editor.draft.assistantWorkspace) {
                    Text(.AutomationProfiles.shortWorkspace)
                }
                .autocorrectionDisabled()
                Button {
                    isChoosingWorkspace = true
                } label: {
                    Text(.Settings.settingsAutomationWorkspaceChoose)
                }
            }
            .help(Text(.Settings.settingsAutomationWorkspaceHelp))
            .fileImporter(isPresented: $isChoosingWorkspace, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { editor.draft.assistantWorkspace = url.path }
            }
        } header: {
            Text(.AutomationProfiles.afterApplying)
        }
        Section {
            Toggle(isOn: Binding(
                get: { settings.confirmGlobalAutomationChanges },
                set: { enabled in
                    settings.confirmGlobalAutomationChanges = enabled
                    settings.save()
                }
            )) {
                Text(.CommandCenter.commandCenterAutomationConfirmPreference)
            }
            .toggleStyle(.checkbox)
            ReviewParticipationSettingsSection(monitor: monitor)
        } header: {
            Text(settings.persistenceStore.synchronizationFailed ? .Settings.settingsPersistenceReadOnly : .AutomationProfiles.immediateChanges)
        }
        .disabled(settings.persistenceStore.synchronizationFailed)
    }

    enum Page: Hashable {
        case overview, scope, reviews, feedback, workflow, pushes, publication, approval, merge, advanced

        var showsPublicPermission: Bool {
            switch self {
            case .approval, .pushes, .merge: true
            default: false
            }
        }

        var title: LocalizedStringResource {
            switch self {
            case .overview: .Settings.settingsAutomationTab
            case .scope: .Settings.settingsAutomationPageScope
            case .reviews: .AutomationProfiles.reviewRequestsSection
            case .feedback: .AutomationProfiles.authorFeedbackSection
            case .workflow: .AutomationProfiles.eventsAndCI
            case .pushes: .AutomationProfiles.pushesAndConflicts
            case .publication: .AutomationProfiles.comments
            case .approval: .AutomationProfiles.approveRequests
            case .merge: .AutomationProfiles.mergeRequests
            case .advanced: .Settings.settingsAutomationPageAdvanced
            }
        }
    }

}

/// Global defaults before per-request overrides and runtime readiness checks.
struct AutomationDefaultActions {
    private let policy: AutomationSettings

    init(configuration: AutomationSettings) {
        policy = configuration.ignoringGlobalSuspension
    }

    var eventLabel: LocalizedStringResource {
        let enabled = policy.workflowRules.enabled
        let total = MergeWorkflowTrigger.allCases.count
        let agentCount = enabled.count { policy.workflowRules[$0].mode == .assistant }
        if agentCount > 0 { return .AutomationProfiles.activeEvents(agentCount, total) }
        if !enabled.isEmpty { return .AutomationProfiles.passiveEvents(enabled.count, total) }
        return .Settings.settingsAutomationActionOff
    }

    var publication: AutomationPublicationMode {
        if policy.publicationMode == .disabled { return .disabled }
        return policy.hasGlobalPublicationConsent && policy.automaticPublicationPolicy.hasAutomaticPublication
            ? policy.publicationMode : .manual
    }

    var publishesWithOtherPublicActionsOff: Bool {
        !policy.allowAutomaticPublicActions && publication != .disabled && publication != .manual
    }

    var publicationLabel: LocalizedStringResource {
        switch publication {
        case .disabled: .PublicationPolicy.publicationDisabled
        case .manual: .AutomationProfiles.actionPrivateDrafts
        case .all: .PublicationPolicy.publicationPublishAll
        case .aiReplies, .filtered:
            if policy.publicationRestrictions.accountRules.contains(where: \.canPublish) { .PublicationPolicy.publicationAccounts }
            else if policy.publicationRestrictions.hasIdentityConditions { .AutomationProfiles.byFilter }
            else if policy.automaticAIReplies {
                policy.publicationRestrictions.allowBotReplies ? .AutomationProfiles.aiAndBotReplies : .AutomationProfiles.repliesToAI
            } else if policy.publicationRestrictions.allowBotReplies {
                .PublicationPolicy.publicationBotRepliesShort
            } else { .AutomationProfiles.byFilter }
        }
    }

    var approval: AutomaticActionMode { policy.hasAutomaticPublicActionConsent ? policy.autoApproveMode : .off }
    var merge: AutomaticActionMode { policy.hasAutomaticPublicActionConsent ? policy.autoMergeMode : .off }
    var followUpPush: Bool { policy.permitsFollowUpPush(manual: false) }
    var conflictPush: Bool {
        policy.hasAutomaticPublicActionConsent && policy.conflictTasksEnabled && policy.allowAssistantTools && policy.allowConflictPush
    }

    var pushLabel: LocalizedStringResource {
        switch (followUpPush, conflictPush) {
        case (false, false): .AutomationProfiles.actionManual
        case (true, false): .AutomationProfiles.afterFeedback
        case (false, true): .AutomationProfiles.afterConflicts
        case (true, true): .AutomationProfiles.bothPushes
        }
    }
}

extension AutomaticActionMode {
    var summaryLabel: LocalizedStringResource {
        switch self {
        case .off: .AutomationProfiles.actionManual
        case .on: .AutomationProfiles.actionAutomatic
        case .prompt: .Settings.settingsAutomationActionByPrompt
        }
    }
}

@MainActor
func confirmGlobalAutomationChange(enabling: Bool) -> TodoMonitorService.GlobalAutomationConfirmation {
    let alert = NSAlert()
    alert.alertStyle = enabling ? .informational : .warning
    alert.messageText = String(localized: enabling ? .CommandCenter.commandCenterAutomationConfirmResumeTitle
        : .CommandCenter.commandCenterAutomationConfirmPauseTitle)
    alert.informativeText = String(localized: enabling ? .CommandCenter.commandCenterAutomationConfirmResumeMessage
        : .CommandCenter.commandCenterAutomationConfirmPauseMessage)
    alert.showsSuppressionButton = true
    alert.suppressionButton?.title = String(localized: .CommandCenter.commandCenterAutomationConfirmDontAskAgain)
    let cancel = alert.addButton(withTitle: String(localized: .Menu.menuScopeCancel))
    cancel.keyEquivalent = "\r"
    alert.addButton(withTitle: String(localized: enabling ? .CommandCenter.commandCenterAutomationSuspendedResume
        : .CommandCenter.commandCenterAutomationConfirmPauseAction))
    guard alert.runModal() == .alertSecondButtonReturn else { return .cancel }
    return alert.suppressionButton?.state == .on ? .confirmAndSkipFuturePrompts : .confirm
}

struct AutomationRuleTemplateSettings: View {
    @Binding var rule: AutomationRule
    private let defaultPrompt: String
    @State private var showsTemplate = false

    init(automation: Binding<AutomationSettings>, rule: WritableKeyPath<AutomationSettings, AutomationRule>) {
        _rule = automation[dynamicMember: rule]
        defaultPrompt = AutomationSettings()[keyPath: rule].promptTemplate
    }

    private var needsTemplate: Bool { rule.isEnabled && !rule.isConfigured }

    var promptHeader: SettingsPromptHeader {
        SettingsPromptHeader(title: Text(.Settings.settingsAutomationPrompt),
                             text: $rule.promptTemplate, defaultText: defaultPrompt)
    }

    var body: some View {
        if rule.runner == .shell {
            Picker(selection: $rule.runner) {
                Text(.Settings.settingsAutomationRunnerAssistant).tag(AutomationRunner.assistant)
                Text(.Settings.settingsAutomationRunnerShell).tag(AutomationRunner.shell)
            } label: { Text(.Settings.settingsAutomationRunner) }
            Text(.Settings.settingsAutomationRunnerLegacyHelp).font(.caption).foregroundStyle(.orange)
        }
        DisclosureGroup(isExpanded: $showsTemplate) {
            if needsTemplate && rule.runner == .assistant {
                Text(.AutomationProfiles.taskTemplateNeeded).foregroundStyle(.orange).font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
            }
            TextField(text: $rule.projects) { Text(.Settings.settingsAutomationTodoProjects) }
                .autocorrectionDisabled()
                .padding(.top, 8)
            Text(.Settings.settingsAutomationTodoProjectsHelp).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider().padding(.vertical, 5)
            TextField(text: $rule.titleTemplate) { Text(.Settings.settingsAutomationTitle) }
                .autocorrectionDisabled()
            if rule.runner == .shell {
                Text(rule.isEnabled ? .EffectivePolicy.settingsLegacyEnabled : .EffectivePolicy.settingsLegacyDisabled)
                    .font(.caption).foregroundStyle(.orange)
                Text(.Settings.settingsAutomationCommand).font(.caption.weight(.semibold))
                Text(verbatim: rule.command)
                    .font(.body.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    promptHeader
                    TextField(text: $rule.promptTemplate, axis: .vertical) { Text(.Settings.settingsAutomationPrompt) }
                        .labelsHidden()
                        .lineLimit(5...8)
                }
                .padding(.top, 8)
            }
            Text(.Settings.settingsAutomationTemplateHelp).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        } label: {
            HStack {
                Text(.AutomationProfiles.ruleDetails)
                Spacer()
                if needsTemplate {
                    Text(.AutomationProfiles.needsSetup).foregroundStyle(.orange)
                } else if !MergeWorkflowRule.projectPaths(rule.projects).isEmpty {
                    Text(.AutomationProfiles.eventFiltersSet).foregroundStyle(.secondary)
                }
            }
        }
        .onChange(of: needsTemplate, initial: true) { _, incomplete in
            if incomplete { showsTemplate = true }
        }
    }
}
