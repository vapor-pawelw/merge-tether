import SwiftUI

struct AutomationSettingsOverview: View {
    typealias Page = AutomationSettingsTab.Page

    let settings: SettingsManager
    @Bindable var editor: SettingsPolicyEditor
    @Binding var page: Page
    @State private var showsDefaultHelp = false

    private var enabled: Bool { editor.automationEnabled }
    private var configuration: AutomationSettings { editor.enabledConfiguration }
    private var actions: AutomationDefaultActions { .init(configuration: configuration) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                profiles
                HStack(alignment: .top, spacing: 18) {
                    agentTasks
                    publicActions
                }
                if !configuration.allowAutomaticPublicActions && actions.publication != .manual {
                    Label(.AutomationProfiles.explicitPublicationNote, systemImage: "info.circle")
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
            .frame(maxWidth: 990)
            .padding(.horizontal, 22)
            .padding(.vertical, 18)
            .frame(maxWidth: .infinity)
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Toggle(isOn: $editor.automationEnabled) {
                Text(.AutomationProfiles.automateRequests).font(.title3.weight(.semibold))
            }
            .toggleStyle(.switch)
            Spacer(minLength: 0)
            Button { page = .scope } label: {
                HStack(spacing: 12) {
                    Label(.Settings.settingsAutomationPageScope, systemImage: "scope")
                        .foregroundStyle(.secondary)
                    Divider().frame(height: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(settings.configuredAutomation.scope.mode == .all
                             ? .Settings.settingsAutomationScopeAll : .Settings.settingsAutomationScopeSelected)
                            .fontWeight(.medium)
                        Text(settings.configuredAutomation.scope.pauseDraftsByDefault
                             ? .AutomationProfiles.draftsPaused : .AutomationProfiles.draftsIncluded)
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    chevron
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text(.AutomationProfiles.openScope))
        }
    }

    private var profiles: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(enabled ? .Settings.settingsAutomationPackageTitle : .AutomationProfiles.whenEnabled)
                    .font(.headline)
                Button { showsDefaultHelp.toggle() } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel(Text(.AutomationProfiles.aboutDefaults))
                .popover(isPresented: $showsDefaultHelp) {
                    Text(.AutomationProfiles.defaultActionsHelp)
                        .frame(width: 250, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true).padding(14)
                }
            }
            AutomationSettingsProfilePicker(draft: enabled ? $editor.draft : .constant(configuration),
                lastCustom: $editor.sessionCustom, isPreview: !enabled)
            if configuration.baselinePreset == .checkpoints && configuration.matchingPreset == nil {
                Text(.AutomationProfiles.legacyProfileNote).font(.callout).foregroundStyle(.secondary)
            }
            if settings.automationProfileHistory.failure == .read {
                Text(.AutomationProfiles.historyReadFailed).font(.callout).foregroundStyle(.orange)
            }
        }
    }

    private var agentTasks: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(.AutomationProfiles.agentTasks).font(.headline).frame(minHeight: 24)
            VStack(spacing: 0) {
                task(.reviews, title: .AutomationProfiles.reviewRequestsSection, symbol: "doc.text.magnifyingglass",
                     rule: configuration.reviewRequested, isOn: $editor.draft.reviewRequested.isEnabled)
                rowDivider
                task(.feedback, title: .AutomationProfiles.authorFeedbackSection, symbol: "bubble.left.and.bubble.right",
                     rule: configuration.authorFeedback, isOn: $editor.draft.authorFeedback.isEnabled)
                rowDivider
                task(.pushes, title: .AutomationProfiles.conflicts, symbol: "arrow.triangle.branch",
                     isOn: $editor.draft.conflictTasksEnabled)
                rowDivider
                row(.workflow, title: .AutomationProfiles.eventsAndCI, symbol: "bolt", status: actions.eventLabel)
            }
            .automationGroup()
        }
        .frame(maxWidth: .infinity)
    }

    private var publicActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
                if enabled {
                    AutomationPublicActionsToggle(isOn: $editor.draft.allowAutomaticPublicActions)
                } else {
                    Text(.AutomationProfiles.publicActions).font(.headline)
                }
            }
            .frame(minHeight: 24)
            VStack(spacing: 0) {
                row(.publication, title: .AutomationProfiles.comments, symbol: "text.bubble",
                    status: actions.publicationLabel)
                rowDivider
                row(.pushes, title: .AutomationProfiles.pushChanges, symbol: "arrow.up.circle",
                    status: actions.pushLabel)
                rowDivider
                mode(.approval, title: .AutomationProfiles.approval, symbol: "checkmark.seal",
                     value: actions.approval, selection: $editor.draft.autoApproveMode)
                rowDivider
                mode(.merge, title: .AutomationProfiles.merge, symbol: "arrow.triangle.merge",
                     value: actions.merge, selection: $editor.draft.autoMergeMode)
            }
            .automationGroup()
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func task(_ destination: Page, title: LocalizedStringResource, symbol: String,
                      rule: AutomationRule? = nil, isOn: Binding<Bool>) -> some View {
        if let rule, rule.runner == .shell || (rule.isEnabled && !rule.isConfigured) {
            row(destination, title: title, symbol: symbol, status: .AutomationProfiles.needsSetup, warning: true)
        } else if enabled {
            row(destination, title: title, symbol: symbol) {
                Toggle(isOn: isOn) { Text(title) }
                    .labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
        } else {
            let active = rule?.isEnabled ?? configuration.conflictTasksEnabled
            row(destination, title: title, symbol: symbol,
                status: active ? .Settings.settingsAutomationActionOn : .Settings.settingsAutomationActionOff)
        }
    }

    @ViewBuilder
    private func mode(_ destination: Page, title: LocalizedStringResource, symbol: String,
                      value: AutomaticActionMode, selection: Binding<AutomaticActionMode>) -> some View {
        if enabled && configuration.allowAutomaticPublicActions && settings.automationGloballyEnabled {
            row(destination, title: title, symbol: symbol) {
                Picker(selection: Binding(get: { selection.wrappedValue }, set: { choice in
                    selection.wrappedValue = choice
                    if choice == .prompt { page = destination }
                })) {
                    Text(AutomaticActionMode.off.summaryLabel).tag(AutomaticActionMode.off)
                    Text(AutomaticActionMode.on.summaryLabel).tag(AutomaticActionMode.on)
                    Text(AutomaticActionMode.prompt.summaryLabel).tag(AutomaticActionMode.prompt)
                } label: { Text(title) }
                .labelsHidden().controlSize(.small).fixedSize()
            }
        } else {
            row(destination, title: title, symbol: symbol, status: value.summaryLabel)
        }
    }

    private func row(_ destination: Page, title: LocalizedStringResource, symbol: String,
                     status: LocalizedStringResource, warning: Bool = false) -> some View {
        let content = HStack(spacing: 8) {
            rowLabel(destination, title: title, symbol: symbol)
            Spacer(minLength: 0)
            Text(status).font(.callout).foregroundStyle(warning ? Color.orange : Color.secondary)
                .multilineTextAlignment(.trailing)
            if enabled { chevron }
        }
        .padding(.horizontal, 12).frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)

        return Group {
            if enabled {
                Button { page = destination } label: { content }.buttonStyle(.plain)
            } else {
                content
            }
        }
    }

    private func row<Control: View>(_ destination: Page, title: LocalizedStringResource, symbol: String,
                                    @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 0) {
            Button { page = destination } label: {
                rowLabel(destination, title: title, symbol: symbol)
                    .padding(.leading, 12).padding(.trailing, 6)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            control()
            Button { page = destination } label: {
                chevron.padding(.horizontal, 12).frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityHidden(true).focusable(false)
        }
    }

    private func rowLabel(_ destination: Page, title: LocalizedStringResource, symbol: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).frame(width: 17).foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if destination == .reviews, configuration.reviewRequested.isEnabled,
                   !configuration.startNewReviewsAutomatically {
                    Text(.AutomationProfiles.confirmToStart).font(.caption).foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.leading)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary).accessibilityHidden(true)
    }

    private var rowDivider: some View { Divider().padding(.leading, 38) }
}

private extension View {
    func automationGroup() -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return background(Color(nsColor: .controlBackgroundColor), in: shape)
            .overlay(shape.strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }
}

struct AutomationPublicActionsToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(.AutomationProfiles.publicActions).font(.headline)
        }
        .toggleStyle(.switch).controlSize(.small)
        .help(Text(.AutomationProfiles.privateHelp))
        .accessibilityHint(Text(.AutomationProfiles.privateHelp))
    }
}
