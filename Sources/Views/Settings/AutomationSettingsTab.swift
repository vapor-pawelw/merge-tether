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
            var updated = draft
            updated.packageDecision = newValue ? .enabled : .disabled
            let usedManualDefaults = updated.baselinePreset == .manual
                && !updated.hasEnabledAutomation && !updated.allowAutomaticPublicActions
            if newValue && (draft.packageDecision == .undecided || usedManualDefaults) {
                updated.applyPreset(.safe, for: updated.selectedAssistant)
            }
            draft = updated
        }
    }

    var hasIncompleteRule: Bool {
        automationEnabled && [draft.reviewRequested, draft.authorFeedback].contains { $0.isEnabled && !$0.isConfigured }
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
        updateAgentPreferences(from: settings)
        if draft.aiCommentCriteriaOverride == nil { draft.aiCommentCriteria = AICommentOriginAssessor.criteriaInstructions }
        let custom = AutomationProfileSnapshot.custom(from: draft) ?? sessionCustom
        saveState.begin()
        settings.automation = draft.preservingScope(from: settings.automation)
        let saved = monitor.applySettings()
        saveState.runtimeSaved(settings.automation.ignoringGlobalSuspension, succeeded: saved)
        guard saved else { return }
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
    @State private var assistantToVerify: AutomationAssistant?

    var body: some View {
        Divider()
        HStack(alignment: .center, spacing: 16) {
            if editor.saveState.failed {
                Text(.AutomationProfiles.saveFailed).foregroundStyle(.red).font(.caption)
            } else if editor.hasIncompleteRule {
                Text(.Settings.settingsAutomationIncomplete).foregroundStyle(.red).font(.caption)
            } else if hasUnappliedChanges {
                Text(.AutomationProfiles.unsavedChanges).font(.caption).foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            Button {
                editor.revert(settings: monitor.settings)
            } label: { Text(.AutomationProfiles.revert) }
            .disabled(editor.draft == editor.saveState.accepted
                && editor.sessionCustom == monitor.settings.automationProfileHistory.available(for: editor.saveState.accepted)
                && !editor.saveState.failed)

            Button {
                if let assistant = editor.assistantRequiringSetup(comparedTo: monitor.settings.acceptedAutomation) {
                    assistantToVerify = assistant
                } else { editor.apply(monitor: monitor) }
            } label: { Text(.Settings.settingsAutomationApply) }
            .disabled(!hasUnappliedChanges || editor.hasIncompleteRule)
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
        editor.saveState.canApply(draft: editor.draft, custom: editor.sessionCustom,
            savedCustom: monitor.settings.automationProfileHistory.lastGood)
    }
}

struct AutomationSettingsTab: View {
    let monitor: TodoMonitorService
    private var settings: SettingsManager { monitor.settings }

    @Bindable private var editor: SettingsPolicyEditor
    @State private var page: Page
    @State private var showsRulePages: Bool
    @State private var isChoosingWorkspace = false
    @State private var needsVerificationSetup = false

    init(monitor: TodoMonitorService, initialPage: Page = .overview, editor: SettingsPolicyEditor? = nil) {
        self.monitor = monitor
        _page = State(initialValue: initialPage)
        _showsRulePages = State(initialValue: initialPage.isRulePage)
        self.editor = editor ?? SettingsPolicyEditor(settings: monitor.settings)
    }

    var body: some View {
        VStack(spacing: 0) {
            automationToggle
            PersistenceDegradedBanner(settings: settings)
            if automationPaused && (editor.automationEnabled || settings.acceptedAutomation.packageDecision == .enabled) {
                Label(.AutomationProfiles.globallyPaused, systemImage: "pause.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(Color.orange.opacity(0.1))
            }
            Divider()
            HStack(spacing: 0) {
                sidebar
                Divider()
                pageContent
            }
            SettingsPolicyFooter(monitor: monitor, editor: editor)
        }
        .onChange(of: editor.automationEnabled) { _, enabled in
            if !enabled && page.isRulePage { page = .overview }
        }
        .onChange(of: showsRulePages) { _, expanded in
            if !expanded && page.isRulePage { page = .overview }
        }
        .sheet(isPresented: $needsVerificationSetup) {
            let assistant = editor.draft.assistant
            AssistantSetupView(assistant: assistant) {
                guard editor.draft.selectedAssistant == assistant else { return }
                editor.draft.autoVerifyReReview = true
            }
        }
    }

    private var sidebar: some View {
        List(selection: $page) {
            sidebarRow(.overview)
            sidebarRow(.scope)
            if editor.automationEnabled {
                Section {
                    MRDetailDisclosureButton(isExpanded: $showsRulePages) {
                        Text(.AutomationProfiles.detailedRules)
                    }
                    if showsRulePages {
                        ForEach(Page.rulePages, id: \.self) { destination in
                            sidebarRow(destination, indentation: 14)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .frame(width: 190)
    }

    private func sidebarRow(_ destination: Page, indentation: CGFloat = 0) -> some View {
        Label { Text(destination.title) } icon: { Image(systemName: destination.symbol) }
            .padding(.leading, indentation)
            .tag(destination)
    }

    private var automationToggle: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $editor.automationEnabled) {
                Text(.AutomationProfiles.automationEnabled).font(.headline)
            }
            .toggleStyle(.switch)
            if editor.automationEnabled != (settings.acceptedAutomation.packageDecision == .enabled) {
                Text(editor.automationEnabled ? .AutomationProfiles.enableAfterApply : .AutomationProfiles.disableAfterApply)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private var pageContent: some View {
        if page == .scope {
            AutomationScopeSettingsView(monitor: monitor)
        } else {
            Form {
                switch page {
                case .overview:
                    overviewFields
                case .todos:
                    reviewFields
                    feedbackFields
                case .workflow:
                    MergeWorkflowSettingsSection(settings: $editor.draft, writeBlock: automaticWriteBlock)
                    conflictFields
                case .publication:
                    publicationFields
                    mergeFields
                case .advanced:
                    advancedFields
                case .scope:
                    EmptyView()
                }
            }
            .formStyle(.grouped)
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
            checkpointToggle($editor.draft.startNewReviewsAutomatically, .Settings.settingsAutomationStartNewReviews,
                             help: .Settings.settingsAutomationStartNewReviewsHelp, reset: .startNewReviews, effect: .agent)
                .disabled(!editor.draft.hasAutomaticActionConsent || !editor.draft.reviewRequested.isEnabled
                    || editor.draft.reviewRequested.runner != .assistant)
            AutomationRuleTemplateSettings(rule: $editor.draft.reviewRequested)
        } header: { Text(.AutomationProfiles.reviewRequestsSection) }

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
                if !automationPaused && editor.draft.autoApproveMode == .prompt {
                    actionPromptEditor($editor.draft.autoApprovePrompt.criteria, .Settings.settingsAutomationApprovalPrompt)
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
            checkpointToggle($editor.draft.autoResolveOwnReviewThreads, .Settings.settingsAutomationResolveOwnReviewThreads,
                             help: .Settings.settingsAutomationResolveOwnReviewThreadsHelp, reset: .ownThreadResolution)
            if settings.automaticActionsAllowed, editor.draft.permitsOwnThreadResolution(manual: true),
               automaticWriteBlock != nil {
                Text(.AutomationProfiles.manualJobsCanResolveThreads).font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text(.AutomationProfiles.reviewerActionsSection) }
        footer: { automaticWriteNote }
    }

    @ViewBuilder
    private var feedbackFields: some View {
        Section {
            effectToggle($editor.draft.authorFeedback.isEnabled, .AutomationProfiles.handleAuthorFeedback,
                         effect: editor.draft.authorFeedback.runner == .assistant ? .agent : nil)
                .disabled(!editor.draft.hasAutomaticActionConsent || editor.draft.authorFeedback.runner == .shell)
            AutomationRuleTemplateSettings(rule: $editor.draft.authorFeedback)
            checkpointToggle($editor.draft.allowFollowUpPush, .Settings.settingsAutomationFollowUpPush,
                             help: .Settings.settingsAutomationFollowUpPushHelp, reset: .followUpPush)
            if settings.automaticActionsAllowed, editor.draft.permitsFollowUpPush(manual: true), automaticWriteBlock != nil {
                Text(.AutomationProfiles.manualJobsCanPush).font(.caption).foregroundStyle(.secondary)
            } else {
                Text(.Settings.settingsAutomationFollowUpPushHelp).font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text(.AutomationProfiles.authorFeedbackSection) }
        footer: { automaticWriteNote }

        Section {
            Group {
                effectToggle(Binding(get: { editor.draft.autoVerifyReReview }, set: { enabled in
                    if enabled, let assistant = editor.draft.selectedAssistant,
                       assistant == settings.acceptedAutomation.selectedAssistant { needsVerificationSetup = true }
                    else { editor.draft.autoVerifyReReview = enabled }
                }), .Settings.settingsVerificationEnabled, effect: .aiCheck, detail: .Settings.settingsVerificationHelp)
                Toggle(isOn: $editor.draft.autoReReviewEnabled) {
                    Text(.Settings.settingsAutomationAutoReReviewToggle)
                }
                .toggleStyle(.checkbox)
                checkpointToggle($editor.draft.autoResolveAcceptedFeedback, .AuthorFeedback.authorFeedbackSetting,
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
        Group {
            Section {
                HStack {
                    Toggle(isOn: Binding(get: { !automationPaused && editor.draft.publishesAllComments },
                        set: { editor.draft.setPublishAllComments($0) })) {
                        Text(.PublicationPolicy.publicationPublishAll)
                    }
                    .toggleStyle(.checkbox)
                    Spacer()
                    AutomationDefaultsResetButton(preset: editor.draft.baselinePreset) { editor.draft.resetPublication(to: $0) }
                }
                Text(.PublicationPolicy.publicationAutomaticAllHelp).font(.caption).foregroundStyle(.secondary)
                if editor.draft.canConfigureOtherReviewThreadPublication {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Toggle(isOn: Binding(get: { !automationPaused && editor.draft.publishOtherReviewThreadReplies },
                                set: { editor.draft.publishOtherReviewThreadReplies = $0 })) {
                                Text(.PublicationPolicy.publicationOtherReviewThreadReplies)
                            }
                            .toggleStyle(.checkbox)
                            Spacer()
                            AutomationDefaultsResetButton(preset: editor.draft.baselinePreset) {
                                editor.draft.publishOtherReviewThreadReplies = $0.defaultPublishOtherReviewThreadReplies
                            }
                        }
                        Text(.PublicationPolicy.publicationOtherReviewThreadRepliesHelp)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text(.PublicationPolicy.publicationDefaultSettings) }
            footer: {
                if automaticWriteBlock != .privateMode { automaticWriteNote }
                else if !editor.draft.hasIndependentPublicationRules && editor.draft.publicationMode != .manual {
                    Text(.PublicationPolicy.publicationSavedRulesInactive).font(.caption).foregroundStyle(.secondary)
                }
            }
            PublicationRestrictionsSettingsView(automation: $editor.draft, globallyPaused: automationPaused,
                glab: monitor.glab, settings: monitor.settings)
        }
        .disabled(automationPaused || !editor.draft.hasAutomaticActionConsent)
        .help(Text(automationPaused ? .CommentAuthorship.commentAuthorshipAutomationPaused
            : .PublicationPolicy.publicationAutomaticAllHelp))
    }

    private var automationPaused: Bool { !settings.automationGloballyEnabled }

    private var conflictFields: some View {
        Section {
            effectToggle($editor.draft.conflictTasksEnabled, .Settings.settingsAutomationConflictsToggle, effect: .agent)
                .disabled(!editor.draft.hasAutomaticActionConsent)
            Toggle(isOn: $editor.draft.allowConflictPush) {
                Text(.Settings.settingsAutomationConflictsAllowPush)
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
            if editor.draft.allowConflictPush || !editor.draft.conflictPushProjects.isEmpty {
                TextField(text: $editor.draft.conflictPushProjects) {
                    Text(.Settings.settingsAutomationConflictsPushProjects)
                }
                .autocorrectionDisabled()
                .disabled(!editor.draft.allowAssistantTools || !editor.draft.allowConflictPush)
            }
            Divider()
            Toggle(isOn: $editor.draft.allowAssistantTools) {
                Text(.Settings.settingsAutomationAssistantTools)
            }
            .toggleStyle(.checkbox)

            if editor.draft.allowAssistantTools || !editor.draft.assistantToolProjects.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                TextField(text: $editor.draft.assistantToolProjects) {
                    Text(.Settings.settingsAutomationToolProjects)
                }
                .autocorrectionDisabled()
                .disabled(!editor.draft.allowAssistantTools)
            }
            Text(.Settings.settingsAutomationAssistantToolsHelp).font(.caption).foregroundStyle(.secondary)
            Text(.Settings.settingsAutomationAuthoredMergeRequestsProjectsHelp).font(.caption).foregroundStyle(.secondary)
        } header: { Text(.AutomationProfiles.conflictSection) }
        footer: { automaticWriteNote }
    }

    private var mergeFields: some View {
        Section {
            automaticActionPicker($editor.draft.autoMergeMode, .Settings.settingsAutomationAutoMergeToggle)

            if !automationPaused && editor.draft.autoMergeMode == .prompt {
                actionPromptEditor($editor.draft.autoMergePrompt.criteria, .Settings.settingsAutomationMergePrompt)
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
        Picker(selection: Binding(get: { automationPaused ? .off : mode.wrappedValue }, set: {
            if !automationPaused { mode.wrappedValue = $0 }
        })) {
            Text(.Settings.settingsAutomationActionOff).tag(AutomaticActionMode.off)
            Text(.Settings.settingsAutomationActionOn).tag(AutomaticActionMode.on)
            Text(.Settings.settingsAutomationActionByPrompt).tag(AutomaticActionMode.prompt)
        } label: { Text(title) }
        .pickerStyle(.segmented)
    }

    private func actionPromptEditor(_ criteria: Binding<String>, _ title: LocalizedStringResource) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            TextField(text: criteria, axis: .vertical) { Text(title) }
                .lineLimit(3...8)
            Text(.Settings.settingsAutomationActionPromptHelp).font(.caption).foregroundStyle(.secondary)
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
    private var overviewFields: some View {
        if editor.automationEnabled {
            Section {
                AutomationSettingsProfilePicker(draft: $editor.draft, lastCustom: $editor.sessionCustom)
                Toggle(isOn: Binding(get: { !editor.draft.allowAutomaticPublicActions },
                                     set: { editor.draft.allowAutomaticPublicActions = !$0 })) {
                    Text(.AutomationProfiles.privateToggle)
                }
                .toggleStyle(.checkbox)
                .help(Text(.AutomationProfiles.privateHelp))
                .accessibilityHint(Text(.AutomationProfiles.privateHelp))
                scopeRow
            } footer: {
                profileNotes
            }

            defaultActions
        } else {
            Section {
                Text(.AutomationProfiles.automationOffOverview).foregroundStyle(.secondary)
                scopeRow
            }
        }
    }

    private var scopeRow: some View {
        HStack(spacing: 12) {
            Text(.Settings.settingsAutomationPageScope)
            Spacer(minLength: 0)
            Text(settings.configuredAutomation.scope.mode == .all
                ? .Settings.settingsAutomationScopeAll : .Settings.settingsAutomationScopeSelected)
                .foregroundStyle(.secondary)
            Button {
                page = .scope
            } label: { Text(.AutomationProfiles.openScope) }
            .fixedSize()
        }
    }

    @ViewBuilder
    private var profileNotes: some View {
        if let preset = editor.draft.matchingPreset {
            Text(preset.explanation)
        } else if editor.draft.baselinePreset == .checkpoints {
            Text(.AutomationProfiles.legacyProfileNote)
        }
        if settings.automationProfileHistory.failure == .read {
            Text(.AutomationProfiles.historyReadFailed)
        }
    }

    private var defaultActions: some View {
        let summary = AutomationDefaultActions(configuration: editor.draft)
        return Section {
            VStack(spacing: 8) {
                actionSummaryRow(.AutomationProfiles.publishComments, summary.publicationLabel)
                actionSummaryRow(.AutomationProfiles.approveRequests, summary.approval.summaryLabel)
                actionSummaryRow(.AutomationProfiles.pushFollowUpFixes,
                    summary.followUpPush ? .AutomationProfiles.actionAutomatic : .AutomationProfiles.actionManual)
                actionSummaryRow(.AutomationProfiles.pushConflictFixes,
                    summary.conflictPush ? .AutomationProfiles.actionAutomatic : .AutomationProfiles.actionManual)
                actionSummaryRow(.AutomationProfiles.mergeRequests, summary.merge.summaryLabel)
            }
        } header: {
            Text(editor.draft == editor.saveState.accepted
                ? .AutomationProfiles.defaultRepositoryActions : .AutomationProfiles.defaultActionsAfterApply)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !editor.draft.allowAutomaticPublicActions && summary.publication != .manual {
                    Text(.AutomationProfiles.explicitPublicationNote)
                }
                Text(.AutomationProfiles.defaultActionsHelp)
            }
        }
    }

    private func actionSummaryRow(_ title: LocalizedStringResource, _ status: LocalizedStringResource) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
            Spacer(minLength: 0)
            Text(status)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(status))
    }

    @ViewBuilder
    private var advancedFields: some View {
        Section {
            Toggle(isOn: $editor.draft.requiresAssignmentClaim) {
                Text(.Settings.settingsAutomationRequireAssignmentClaim)
            }
            .toggleStyle(.checkbox)
        } footer: {
            Text(.Settings.settingsAutomationRequireAssignmentClaimHelp)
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
        } header: {
            Text(.CommandCenter.commandCenterAutomationToggle)
        } footer: {
            Text(.AutomationProfiles.savesImmediately)
        }
        ReviewParticipationSettingsSection(monitor: monitor)
        Section {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Text(.PublicationPolicy.publicationAiCommentCriteriaHelp)
                        .font(.caption).foregroundStyle(.secondary)
                    TextEditor(text: $editor.draft.aiCommentCriteria)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 210)
                        .accessibilityLabel(Text(.PublicationPolicy.publicationAiCommentCriteria))
                    Button {
                        editor.draft.aiCommentCriteria = AICommentOriginAssessor.criteriaInstructions
                    } label: {
                        Text(.PublicationPolicy.publicationRestoreAICommentCriteria)
                    }
                    .disabled(editor.draft.aiCommentCriteria == AICommentOriginAssessor.criteriaInstructions)
                }
            } label: {
                Text(.PublicationPolicy.publicationAiCommentCriteria)
            }
        }
        Section {
            HStack {
                TextField(text: $editor.draft.assistantWorkspace) {
                    Text(.Settings.settingsAutomationWorkspace)
                }
                .autocorrectionDisabled()
                Button {
                    isChoosingWorkspace = true
                } label: {
                    Text(.Settings.settingsAutomationWorkspaceChoose)
                }
            }
            .fileImporter(isPresented: $isChoosingWorkspace, allowedContentTypes: [.folder]) { result in
                if case .success(let url) = result { editor.draft.assistantWorkspace = url.path }
            }
        } footer: {
            Text(.Settings.settingsAutomationWorkspaceHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    enum Page: Hashable {
        case overview, scope, todos, workflow, publication, advanced

        static let rulePages: [Self] = [.todos, .workflow, .publication, .advanced]
        var isRulePage: Bool { Self.rulePages.contains(self) }

        var symbol: String {
            switch self {
            case .overview: "list.bullet.rectangle"
            case .scope: "scope"
            case .todos: "tray"
            case .workflow: "play.fill"
            case .publication: "arrow.up.forward"
            case .advanced: "slider.horizontal.3"
            }
        }

        var title: LocalizedStringResource {
            switch self {
            case .overview: .AutomationProfiles.overview
            case .scope: .Settings.settingsAutomationPageScope
            case .workflow: .Settings.settingsAutomationPageWorkflow
            case .publication: .AutomationProfiles.publicationPage
            case .todos: .EffectivePolicy.settingsPreparationRules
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

    var publication: AutomationPublicationMode {
        policy.hasGlobalPublicationConsent && policy.automaticPublicationPolicy.hasAutomaticPublication
            ? policy.publicationMode : .manual
    }

    var publicationLabel: LocalizedStringResource {
        switch publication {
        case .manual: .AutomationProfiles.actionPrivateDrafts
        case .aiReplies:
            policy.publicationRestrictions.allowBotReplies
                ? .Settings.settingsAutomationPublicationAiReplies : .AutomationProfiles.repliesToAI
        case .all, .filtered: publication.title
        }
    }

    var approval: AutomaticActionMode { policy.hasAutomaticPublicActionConsent ? policy.autoApproveMode : .off }
    var merge: AutomaticActionMode { policy.hasAutomaticPublicActionConsent ? policy.autoMergeMode : .off }
    var followUpPush: Bool { policy.permitsFollowUpPush(manual: false) }
    var conflictPush: Bool {
        policy.hasAutomaticPublicActionConsent && policy.conflictTasksEnabled && policy.allowAssistantTools && policy.allowConflictPush
    }
}

private extension AutomaticActionMode {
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

    var body: some View {
        if rule.runner == .shell {
            Picker(selection: $rule.runner) {
                Text(.Settings.settingsAutomationRunnerAssistant).tag(AutomationRunner.assistant)
                Text(.Settings.settingsAutomationRunnerShell).tag(AutomationRunner.shell)
            } label: { Text(.Settings.settingsAutomationRunner) }
            Text(.Settings.settingsAutomationRunnerLegacyHelp).font(.caption).foregroundStyle(.orange)
        }
        DisclosureGroup {
            TextField(text: $rule.projects) { Text(.Settings.settingsAutomationTodoProjects) }
                .autocorrectionDisabled()
            Text(.Settings.settingsAutomationTodoProjectsHelp).font(.caption).foregroundStyle(.secondary)
            Divider()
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
                TextField(text: $rule.promptTemplate, axis: .vertical) { Text(.Settings.settingsAutomationPrompt) }
                    .lineLimit(5...8)
            }
            Text(.Settings.settingsAutomationTemplateHelp).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        } label: {
            Text(.AutomationProfiles.ruleDetails)
        }
    }
}
