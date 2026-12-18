import SwiftUI

extension AutomationPreset {
    var title: LocalizedStringResource {
        switch self {
        case .full: .AutomationProfiles.maxTitle
        case .checkpoints: .Settings.settingsAutomationPackageRecommended
        case .manual: .AutomationProfiles.manualTitle
        case .safe: .AutomationProfiles.safeTitle
        case .trusted: .AutomationProfiles.trustedTitle
        }
    }
    var explanation: LocalizedStringResource {
        switch self {
        case .full: .AutomationProfiles.maxHelp
        case .checkpoints: .Settings.settingsAutomationPackageCheckpointsHelp
        case .manual: .AutomationProfiles.manualHelp
        case .safe: .AutomationProfiles.safeHelp
        case .trusted: .AutomationProfiles.trustedHelp
        }
    }
}

struct AutomationPresetDescription: View {
    let preset: AutomationPreset

    enum KeyActionDefault: Hashable {
        case merge(Bool)
        case approve(Bool)
        case publish(AutomationPublicationMode, allowsBotReplies: Bool)

        var title: LocalizedStringResource {
            switch self {
            case .merge: .AutomationProfiles.presetAutoMerge
            case .approve: .AutomationProfiles.presetAutoApprove
            case .publish: .AutomationProfiles.presetAutoPublish
            }
        }

        var isEnabled: Bool {
            switch self {
            case .merge(let enabled), .approve(let enabled): enabled
            case .publish(let mode, _): mode != .manual
            }
        }

        var status: LocalizedStringResource {
            switch self {
            case .publish(.aiReplies, let allowsBotReplies):
                allowsBotReplies ? .AutomationProfiles.presetPublishAiAndBotReplies : .AutomationProfiles.presetPublishAiReplies
            case .publish(.all, _): .AutomationProfiles.presetPublishAll
            default: isEnabled ? .AutomationProfiles.presetOnByDefault : .AutomationProfiles.presetOffByDefault
            }
        }
    }

    var keyActionDefaults: [KeyActionDefault] {
        var defaults = AutomationSettings()
        defaults.applyPreset(preset, for: nil)
        return [
            .merge(defaults.autoMergeEnabled),
            .approve(defaults.autoApproveEnabled),
            .publish(defaults.publicationMode, allowsBotReplies: defaults.publicationRestrictions.allowBotReplies)
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(preset.explanation)
            keyActions
            Text(.AutomationProfiles.presetCustomizationHelp)
            if preset == .safe || preset == .trusted {
                Label { Text(preset == .safe ? .AutomationProfiles.safeDoes : .AutomationProfiles.trustedDoes) }
                    icon: { Image(systemName: "checkmark") }
                Label { Text(preset == .safe ? .AutomationProfiles.safeDoesNot : .AutomationProfiles.trustedDoesNot) }
                    icon: { Image(systemName: "hand.raised") }
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var keyActions: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(keyActionDefaults, id: \.self) { action in
                GridRow(alignment: .firstTextBaseline) {
                    Text(action.title)
                        .fontWeight(.semibold)
                        .accessibilityValue(Text(action.status))
                    Label { Text(action.status) } icon: {
                        Image(systemName: action.isEnabled ? "checkmark.circle.fill" : "minus.circle")
                            .foregroundStyle(action.isEnabled ? Color.green : Color.secondary)
                    }
                    .accessibilityHidden(true)
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.primary)
    }
}

struct AutomationCustomProfileDescription: View {
    let configuration: AutomationSettings

    var publicSummary: LocalizedStringResource? {
        guard configuration.hasAutomaticPublicActionConsent else { return nil }
        func status(_ enabled: Bool) -> String {
            String(localized: enabled ? .AutomationProfiles.automatic : .AutomationProfiles.manualAction)
        }
        func status(_ mode: AutomaticActionMode) -> String {
            mode == .prompt ? String(localized: .Settings.settingsAutomationActionByPrompt) : status(mode == .on)
        }
        return .AutomationProfiles.customPublicSummary(status(configuration.autoApproveMode),
            status(configuration.allowFollowUpPush),
            status(configuration.allowConflictPush && configuration.conflictTasksEnabled && configuration.allowAssistantTools),
            status(configuration.autoMergeMode))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !configuration.hasAutomaticActionConsent {
                Text(.AutomationProfiles.manualHelp)
            } else if configuration.publicationMode == .disabled {
                Text(.PublicationPolicy.publicationDisabledHelp)
                if let publicSummary { Text(publicSummary) }
            } else if let publicSummary {
                Text(configuration.publicationMode == .all ? .PublicationPolicy.publicationAutomaticAllHelp
                    : configuration.publicationMode == .filtered && !configuration.publicationRestrictions.hasConditions
                        ? .PublicationPolicy.publicationNoConditions : configuration.publicationMode.explanation)
                Text(publicSummary)
            } else {
                Text(.AutomationProfiles.customPrivateHelp)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension AutomationPublicationMode {
    var title: LocalizedStringResource {
        switch self {
        case .all: .Settings.settingsAutomationPublicationAll
        case .filtered: .PublicationPolicy.publicationFiltered
        case .aiReplies: .Settings.settingsAutomationPublicationAiReplies
        case .manual: .Settings.settingsAutomationPublicationManual
        case .disabled: .PublicationPolicy.publicationDisabled
        }
    }
    var explanation: LocalizedStringResource {
        switch self {
        case .all: .Settings.settingsAutomationPublicationAllHelp
        case .filtered: .PublicationPolicy.publicationFilteredHelp
        case .aiReplies: .Settings.settingsAutomationPublicationAiRepliesHelp
        case .manual: .Settings.settingsAutomationPublicationManualHelp
        case .disabled: .PublicationPolicy.publicationDisabledHelp
        }
    }
}

struct AutomationPackagePicker: View {
    @Binding var selection: AutomationPreset

    var body: some View {
        Picker(selection: $selection) {
            ForEach(AutomationPreset.allCases, id: \.self) { choice in
                Text(choice.title).tag(choice)
            }
        } label: {
            Text(.Settings.settingsAutomationPackageTitle)
        }
    }
}

struct AutomationSettingsProfilePicker: View {
    enum Selection: Hashable { case preset(AutomationPreset), custom }
    @Binding var draft: AutomationSettings
    @Binding var lastCustom: AutomationProfileSnapshot?
    var isPreview = false

    var hasCustomOption: Bool {
        draft.packageDecision == .enabled && (lastCustom != nil || AutomationProfileSnapshot.custom(from: draft) != nil)
    }

    static func selection(for draft: Binding<AutomationSettings>, lastCustom: Binding<AutomationProfileSnapshot?>) -> Binding<Selection?> {
        Binding(get: {
            guard draft.wrappedValue.packageDecision == .enabled else { return nil }
            if let preset = draft.wrappedValue.matchingPreset { return .preset(preset) }
            return AutomationProfileSnapshot.custom(from: draft.wrappedValue) == nil ? nil : .custom
        }, set: { selection in
            guard let selection, draft.wrappedValue.packageDecision == .enabled else { return }
            var updated = draft.wrappedValue
            switch selection {
            case .preset(let preset):
                guard AutomationPreset.allCases.contains(preset) else { return }
                lastCustom.wrappedValue = AutomationProfileSnapshot.custom(from: updated) ?? lastCustom.wrappedValue
                updated.applyPreset(preset, for: updated.selectedAssistant)
            case .custom:
                guard let snapshot = lastCustom.wrappedValue ?? AutomationProfileSnapshot.custom(from: updated) else { return }
                snapshot.apply(to: &updated)
            }
            draft.wrappedValue = updated
        })
    }

    var body: some View {
        let selection = Self.selection(for: $draft, lastCustom: $lastCustom)
        HStack(alignment: .top, spacing: 10) {
            choice(.preset(.safe), title: AutomationPreset.safe.title, detail: .AutomationProfiles.safeSummary, selection: selection)
            choice(.preset(.trusted), title: AutomationPreset.trusted.title, detail: .AutomationProfiles.trustedSummary, selection: selection)
            choice(.preset(.full), title: AutomationPreset.full.title, detail: .AutomationProfiles.maxSummary, selection: selection)
            if hasCustomOption {
                choice(.custom, title: .AutomationProfiles.customizedTitle, detail: .AutomationProfiles.customSummary, selection: selection)
            }
        }
        .disabled(isPreview)
        .opacity(isPreview ? 0.5 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.Settings.settingsAutomationPackageTitle))
    }

    @ViewBuilder
    private func choice(_ option: Selection, title: LocalizedStringResource, detail: LocalizedStringResource,
                        selection: Binding<Selection?>) -> some View {
        let selected = selection.wrappedValue == option
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let label = VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(title).font(.headline)
                Spacer(minLength: 0)
                if selected || !isPreview {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.55))
                        .accessibilityHidden(true)
                }
            }
            Text(detail)
                .font(.callout).foregroundStyle(.secondary)
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.accentColor.opacity(0.09) : Color.clear, in: shape)
        .background(Color(nsColor: .controlBackgroundColor), in: shape)
        .overlay(shape.strokeBorder(selected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: selected ? 1.5 : 0.5))
        .contentShape(shape)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])

        if isPreview {
            label
        } else {
            Button { if !selected { selection.wrappedValue = option } } label: { label }
                .buttonStyle(.plain)
        }
    }
}

struct AutomationAssistantPicker: View {
    @Binding var assistant: AutomationAssistant?
    let available: Set<AutomationAssistant>
    let onRefresh: () -> Void
    var statuses: [AutomationAssistant: AssistantDependencyStatus] = [:]
    var showsSelectionFirst = false
    var onSetupReady: ((AutomationAssistant) -> Void)?
    @State private var lastCheck: Date?
    @State private var setupCandidate: AutomationAssistant?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsSelectionFirst { agentSelection }

            ForEach(AutomationAssistant.allCases, id: \.self) { candidate in
                HStack {
                    CodingProviderIcon(provider: candidate.glyph)
                    Text(candidate.displayName)
                    Spacer()
                    if let status = statuses[candidate], !status.isReady || available.contains(candidate) {
                        Text(status.compactLabel)
                            .foregroundStyle(status.isReady ? Color.green : Color.orange)
                    } else {
                        Text(.Settings.settingsAutomationAssistantUnavailable)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }

            if !showsSelectionFirst { agentSelection }

            HStack {
                Button(action: check) {
                    Text(.Settings.settingsAutomationPackageRecheck)
                }
                if let assistant {
                    Button { setupCandidate = assistant } label: { Text(.Settings.settingsAssistantSetupAction) }
                }
                if let lastCheck {
                    Text(.Settings.settingsAutomationAssistantLastCheck(lastCheck.formatted(date: .omitted, time: .standard)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear(perform: check)
        .sheet(item: $setupCandidate) { candidate in
            AssistantSetupView(assistant: candidate) {
                assistant = candidate
                onSetupReady?(candidate)
                check()
            }
        }
    }

    private var agentSelection: some View {
        Picker(selection: Binding(get: { assistant }, set: { candidate in
            if let candidate, candidate != assistant { setupCandidate = candidate }
            else { assistant = candidate }
        })) {
            Text(.Settings.settingsAssistantNone).tag(nil as AutomationAssistant?)
            ForEach(AutomationAssistant.allCases, id: \.self) { candidate in
                Text(candidate.displayName).tag(candidate as AutomationAssistant?)
            }
        } label: {
            Text(.Settings.settingsAutomationAssistantPicker)
        }
    }

    private func check() {
        onRefresh()
        lastCheck = Date()
    }
}
