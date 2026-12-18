import SwiftUI

struct MergeWorkflowSettingsSection: View {
    @Binding var settings: AutomationSettings
    let writeBlock: SettingsPolicyEditor.AutomaticWriteBlock?

    var body: some View {
        Section {
            ForEach(MergeWorkflowTrigger.allCases) { trigger in
                event(trigger, rule: $settings.workflowRules[trigger])
            }
        } footer: {
            Text(.AutomationProfiles.eventModesHelp).help(Text(.Settings.settingsAutomationWorkflowModesHelp))
        }
    }

    private func event(_ trigger: MergeWorkflowTrigger, rule: Binding<MergeWorkflowRule>) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                if trigger == .reviewWaiting {
                    Stepper(value: rule.waitHours, in: 1...720) {
                        Text(.Settings.settingsAutomationWorkflowWaitHours(rule.wrappedValue.waitHours))
                    }
                    Text(.Settings.settingsAutomationWorkflowReviewWaitingHelp)
                        .font(.caption).foregroundStyle(.secondary)
                }
                TextField(text: rule.projects) { Text(.PublicationPolicy.publicationRepositories) }
                    .autocorrectionDisabled()
                    .help(Text(.Settings.settingsAutomationWorkflowProjectsHelp))
                TextField(text: rule.targetBranches) { Text(.AutomationProfiles.targetBranches) }
                    .autocorrectionDisabled()
                TextField(text: rule.requiredLabel) { Text(.AutomationProfiles.requiredLabel) }
                    .autocorrectionDisabled()
                Text(.AutomationProfiles.eventFiltersHelp).font(.caption).foregroundStyle(.secondary)
                if trigger == .pipelineFailure {
                    Divider()
                    pipelineActions
                }
            }
            .padding(.vertical, 8)
        } label: {
            HStack(spacing: 10) {
                Text(trigger.displayLabel)
                if trigger == .reviewWaiting {
                    Text(.AutomationProfiles.afterHours(rule.wrappedValue.waitHours))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if rule.wrappedValue.hasEventFilters {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text(.AutomationProfiles.eventFiltersSet))
                        .help(Text(.AutomationProfiles.eventFiltersSet))
                }
            }
        }
        .disclosureGroupStyle(SettingsDisclosureStyle {
            Picker(selection: rule.mode) {
                ForEach(trigger.allowedModes, id: \.self) { mode in
                    Text(mode.displayLabel).tag(mode)
                }
            } label: { Text(trigger.displayLabel) }
            .labelsHidden().pickerStyle(.menu).fixedSize()
            .disabled(!settings.hasAutomaticActionConsent)
        })
    }

    @ViewBuilder
    private var pipelineActions: some View {
        HStack {
            Toggle(isOn: $settings.autoClaimPipelineFailures) {
                Text(.Settings.settingsAutomationPipelineOwnership)
            }
            .toggleStyle(.checkbox)
            .help(Text(.Settings.settingsAutomationPipelineOwnershipHelp))
            Spacer()
            AutomationDefaultsResetButton(preset: settings.baselinePreset) {
                settings.resetCheckpoint(.pipelineOwnership, to: $0)
            }
        }
        .disabled(!settings.hasAutomaticActionConsent)
        Toggle(isOn: $settings.workflowRules[.pipelineFailure].retryInfrastructureFailure) {
            Text(.Settings.settingsAutomationWorkflowRetry)
        }
        .toggleStyle(.checkbox)
        .disabled(!settings.canConfigureInfrastructureRetry)
        Group {
            if let writeBlock {
                Text(writeBlock.message)
            } else if settings.workflowRules[.pipelineFailure].mode != .assistant {
                Text(.AutomationProfiles.pipelineRetryNeedsAgent)
            } else if !settings.canConfigureInfrastructureRetry {
                Text(.AutomationProfiles.pipelineRetryNeedsProjects)
            }
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}

private extension MergeWorkflowRule {
    var hasEventFilters: Bool {
        !Self.projectPaths(projects).isEmpty || !Self.projectPaths(targetBranches).isEmpty
            || !requiredLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

extension MergeWorkflowTrigger {
    var displayLabel: LocalizedStringResource {
        switch self {
        case .pipelineFailure: .Settings.settingsAutomationWorkflowPipelineFailure
        case .reviewUpdate: .Settings.settingsAutomationWorkflowReviewUpdate
        case .newDiscussion: .Settings.settingsAutomationWorkflowNewDiscussion
        case .blockerChange: .Settings.settingsAutomationWorkflowBlockerChange
        case .stackDependencyMerged: .Settings.settingsAutomationWorkflowStackDependencyMerged
        case .reviewWaiting: .Settings.settingsAutomationWorkflowReviewWaiting
        }
    }
}

private extension MergeWorkflowMode {
    var displayLabel: LocalizedStringResource {
        switch self {
        case .off: .Settings.settingsAutomationWorkflowModeOff
        case .preview: .Settings.settingsAutomationWorkflowModePreview
        case .notify: .Settings.settingsAutomationWorkflowModeNotify
        case .assistant: .Settings.settingsAutomationWorkflowModeAssistant
        }
    }
}
