import SwiftUI

struct IncomingReviewFilterSettingsSection: View {
    let monitor: TodoMonitorService
    @Environment(\.openSettings) private var openSettings
    @State private var draft: IncomingReviewFilterSettings
    @State private var showsRuleHelp = false
    @State private var saveFailed = false

    init(monitor: TodoMonitorService) {
        self.monitor = monitor
        _draft = State(initialValue: monitor.settings.incomingReviewFilterSettings)
    }

    var body: some View {
        Section {
            HStack(spacing: 6) {
                Toggle(isOn: $draft.enabled) { Text(.ReviewIntake.reviewIntakeToggle) }
                Button { showsRuleHelp.toggle() } label: {
                    Image(systemName: "info.circle")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel(Text(.ReviewIntake.reviewIntakeAboutRules))
                .help(Text(.ReviewIntake.reviewIntakeAboutRules))
                .popover(isPresented: $showsRuleHelp) {
                    Text(.ReviewIntake.reviewIntakeHelp)
                        .frame(width: 300, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(14)
                }
            }
            if draft.enabled {
                VStack(alignment: .leading, spacing: 8) {
                    SettingsPromptHeader.reviewFilter($draft)
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $draft.criteria)
                            .accessibilityLabel(Text(.ReviewIntake.reviewIntakeCriteria))
                            .accessibilityHint(Text(.ReviewIntake.reviewIntakeExample))
                        if draft.criteria.isEmpty {
                            Text(.ReviewIntake.reviewIntakeExample)
                                .foregroundStyle(Color(nsColor: .placeholderTextColor))
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .font(.body)
                    .frame(minHeight: 85)
                }
                Toggle(isOn: $draft.showHiddenReviewsInInbox) {
                    Text(.ReviewIntake.reviewIntakeShowHiddenInInbox)
                }
                .toggleStyle(.checkbox)
                .help(Text(.ReviewIntake.reviewIntakeShowHiddenInInboxHelp))
                agentStatus
            }
            if draft != monitor.settings.incomingReviewFilterSettings {
                let needsCriteria = draft.enabled && draft.activeCriteria == nil
                HStack {
                    if needsCriteria {
                        Text(.ReviewIntake.reviewIntakeCriteriaRequired).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(.ReviewIntake.reviewIntakeSave) {
                        let previous = monitor.settings.incomingReviewFilterSettings
                        let criteriaChanged = draft.activeCriteria != previous.activeCriteria
                            || draft.legacyHideOnly != previous.legacyHideOnly
                        saveFailed = !monitor.settings.saveIncomingReviewFilterSettings(draft)
                        if !saveFailed && criteriaChanged { monitor.incomingReviewFilter.configurationChanged() }
                    }
                    .disabled(needsCriteria)
                }
            }
            if saveFailed { Text(.ReviewIntake.reviewIntakeSaveFailed).foregroundStyle(.red) }
        } header: {
            Text(.ReviewIntake.reviewIntakeTitle)
        } footer: {
            Text(.ReviewIntake.reviewIntakeScope)
        }
    }

    @ViewBuilder private var agentStatus: some View {
        let automation = monitor.settings.automation
        if let assistant = automation.selectedAssistant {
            let model = switch assistant {
            case .codex: automation.codexVerificationModel.name
            case .claude: automation.claudeVerificationModel.name
            case .opencode: automation.openCodeModel
            }
            Text(.ReviewIntake.reviewIntakeVerifier(String(localized: assistant.displayName), model))
                .foregroundStyle(.secondary)
        }
        if !monitor.settings.automationGloballyEnabled {
            Text(.ReviewIntake.reviewIntakePaused).foregroundStyle(.secondary)
        } else if monitor.checkingSelectedAssistant && !monitor.selectedAssistantReady {
            Text(.ReviewIntake.reviewIntakeChecking).foregroundStyle(.secondary)
        } else if !monitor.selectedAssistantReady {
            HStack {
                Text(.ReviewIntake.reviewIntakeUnavailable).foregroundStyle(.orange)
                Spacer()
                Button(.ReviewIntake.reviewIntakeAgentSettings) {
                    SettingsNavigation.shared.showCodingAgent(openSettings: { openSettings() })
                }
            }
        }
    }
}
