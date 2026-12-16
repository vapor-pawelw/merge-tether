import Observation
import SwiftUI

@MainActor @Observable
final class CodingAgentSettingsEditor {
    var draft: CodingAgentPreferences
    private var saved: CodingAgentPreferences
    private(set) var saveFailed = false

    init(settings: SettingsManager) {
        let preferences = settings.acceptedAutomation.codingAgentPreferences
        draft = preferences
        saved = preferences
    }

    var hasChanges: Bool { draft != saved }
    var invalidOpenCodeModel: Bool {
        draft.selectedAssistant == .opencode && !OpenCodeCLI.validModel(draft.openCodeModel)
    }
    var canApply: Bool { hasChanges && !draft.workerExecutionTimeout.hasInvalidOverrides && !invalidOpenCodeModel }

    func update(from settings: SettingsManager) {
        let preferences = settings.acceptedAutomation.codingAgentPreferences
        guard preferences != saved else { return }
        if !hasChanges { draft = preferences }
        saved = preferences
        if !hasChanges { saveFailed = false }
    }

    func revert() {
        draft = saved
        saveFailed = false
    }

    @discardableResult
    func apply(monitor: TodoMonitorService, navigation: SettingsNavigation = .shared) -> Bool {
        let settings = monitor.settings
        update(from: settings)
        guard hasChanges else { return true }
        guard canApply else { return false }
        let previous = settings.automation
        // A failed Automation save can leave an unaccepted policy in memory.
        guard settings.configuredAutomation == settings.acceptedAutomation else {
            saveFailed = true
            return false
        }
        settings.automation.codingAgentPreferences = draft
        guard monitor.applySettings() else {
            settings.automation = previous
            settings.save()
            saveFailed = true
            return false
        }
        update(from: settings)
        saveFailed = false
        if let assistant = saved.selectedAssistant, assistant != previous.selectedAssistant {
            finishAssistantSetup(assistant, monitor: monitor, navigation: navigation)
        }
        return true
    }

    func finishAssistantSetup(_ assistant: AutomationAssistant, monitor: TodoMonitorService, navigation: SettingsNavigation = .shared) {
        guard monitor.settings.acceptedAutomation.selectedAssistant == assistant,
              monitor.settings.automation.selectedAssistant == assistant else { return }
        if assistant != .opencode, let hold = monitor.cliHealth.hold(for: assistant), hold.issue.kind == .loginRequired {
            _ = monitor.cliHealth.clear(assistant, expectedID: hold.id)
        }
        navigation.codingAgentConfigured()
    }
}

struct CodingAgentSettingsTab: View {
    enum Page: Hashable { case settings, usage }

    let monitor: TodoMonitorService
    @Bindable var editor: CodingAgentSettingsEditor
    @Binding var page: Page
    @State private var showAllModels = false

    var body: some View {
        VStack(spacing: 0) {
            Picker(selection: $page) {
                Text(.Settings.settingsCodingAgentPreferences).tag(Page.settings)
                Text(.AssistantUsage.assistantUsageDashboardTitle).tag(Page.usage)
            } label: { Text(.Settings.settingsCodingAgentTab) }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.vertical, 10)

            if editor.hasChanges {
                pendingChanges
                    .padding(.horizontal, 22)
                    .padding(.bottom, 8)
            }

            if page == .settings {
                Form {
                    provider
                    if editor.draft.selectedAssistant == .opencode {
                        Section {
                            OpenCodeModelPicker(model: $editor.draft.openCodeModel,
                                status: monitor.assistantDependencies.statuses[.opencode])
                        }
                    } else if let assistant = editor.draft.selectedAssistant {
                        assistantModelFields(assistant)
                        Section {
                            Toggle(isOn: $showAllModels) { Text(.Settings.settingsCodingAgentShowNonRecommendedModels) }
                                .toggleStyle(.checkbox)
                        }
                    }
                    powerSettings
                    WorkerExecutionTimeoutSettingsView(policy: $editor.draft.workerExecutionTimeout, repositories: timeoutRepositories)
                    conversationDestination
                }
                .formStyle(.grouped)
            } else {
                Form {
                    Section { AssistantUsageSettingsContent() }
                }
                .formStyle(.grouped)
            }
        }
    }

    private var provider: some View {
        Section {
            AutomationAssistantPicker(
                assistant: $editor.draft.selectedAssistant,
                available: monitor.availableAssistants,
                onRefresh: monitor.refreshAvailableAssistants,
                statuses: monitor.assistantDependencies.statuses,
                showsSelectionFirst: true,
                onSetupReady: { editor.finishAssistantSetup($0, monitor: monitor) }
            )

            if let warning = selectedAgentWarning {
                AssistantSetupWarning(message: warning)
            }

            PersistenceDegradedBanner(settings: monitor.settings)
        } footer: {
            Text(.Settings.settingsAssistantUseHelp)
        }
    }

    private var selectedAgentWarning: LocalizedStringResource? {
        guard let assistant = editor.draft.selectedAssistant else { return nil }
        if let status = monitor.assistantDependencies.statuses[assistant], !status.isReady {
            return status.message(for: assistant)
        }
        guard let hold = monitor.cliHealth.hold(for: assistant) else { return nil }
        let name = String(localized: assistant.displayName)
        switch hold.issue.kind {
        case .loginRequired: return .Settings.settingsAssistantStatusLogin(name)
        case .rateLimited: return .CLIHealth.cliHealthLimitTitle(name)
        }
    }

    private var pendingChanges: some View {
        let invalid = editor.draft.workerExecutionTimeout.hasInvalidOverrides
        let hasError = editor.saveFailed || invalid || editor.invalidOpenCodeModel
        let message: LocalizedStringResource
        if invalid {
            message = .WorkerTimeout.invalidOverrides
        } else if editor.invalidOpenCodeModel {
            message = .Settings.settingsOpenCodeModelRequired
        } else if editor.saveFailed {
            message = .Settings.settingsAssistantSaveFailed
        } else {
            message = .Settings.settingsAssistantApplyNotice
        }
        return HStack(alignment: .center, spacing: 12) {
            Label {
                Text(message)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: hasError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                    .foregroundStyle(hasError ? Color.orange : Color.accentColor)
                    .accessibilityHidden(true)
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { editor.revert() } label: { Text(.AutomationProfiles.revert) }
            Button { editor.apply(monitor: monitor) } label: { Text(.Settings.settingsAssistantApplyNow) }
                .disabled(!editor.canApply)
        }
        .padding(10)
        .background((hasError ? Color.orange : Color.accentColor).opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private var conversationDestination: some View {
        Section {
            Picker(selection: Binding(
                get: { monitor.settings.conversationDestination },
                set: { monitor.settings.conversationDestination = $0; monitor.settings.save() }
            )) {
                ForEach(AssistantContextLauncher.Destination.allCases) { destination in
                    Text(destination.label).tag(destination)
                }
            } label: { Text(.AssistantContext.assistantContextDefault) }
        } header: {
            Text(.AssistantContext.assistantContextSettingsTitle)
        } footer: {
            Text(.AssistantContext.assistantContextSettingsHelp)
        }
    }

    private var powerSettings: some View {
        Section {
            Toggle(isOn: Binding(
                get: { monitor.settings.keepMacAwakeDuringAgentTasks },
                set: { monitor.setKeepMacAwakeDuringAgentTasks($0) }
            )) {
                Text(.Settings.settingsAutomationKeepMacAwake)
            }
        } footer: {
            Text(.Settings.settingsAutomationKeepMacAwakeHelp)
        }
    }

    @ViewBuilder
    private func assistantModelFields(_ assistant: AutomationAssistant) -> some View {
        Section {
            if assistant == .codex {
                modelPicker(.Settings.settingsAutomationReviewModel, selection: $editor.draft.codexReviewModel,
                            recommended: CodexReviewModel.recommendedForCoding)
                Picker(selection: $editor.draft.codexReviewThinking) {
                    ForEach(CodexReviewThinking.allCases, id: \.self) { effort in
                        Text(effort.name).tag(effort)
                    }
                } label: {
                    Text(.Settings.settingsAutomationReviewThinking)
                }
            } else {
                modelPicker(.Settings.settingsAutomationReviewModel, selection: $editor.draft.claudeCodingModel,
                            recommended: ClaudeModel.recommendedForCoding)
                Picker(selection: $editor.draft.claudeCodingThinking) {
                    ForEach(CodexReviewThinking.allCases, id: \.self) { effort in
                        Text(effort.name).tag(effort)
                    }
                } label: {
                    Text(.Settings.settingsAutomationReviewThinking)
                }
            }
            Text(.Settings.settingsAutomationReviewModelHelp)
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text(.Settings.settingsAutomationReviewModel)
        }

        Section {
            Text(.Settings.settingsVerificationModelHelp).font(.caption).foregroundStyle(.secondary)
            if assistant == .codex {
                modelPicker(.Settings.settingsVerificationModel, selection: $editor.draft.codexVerificationModel,
                            recommended: CodexReviewModel.recommendedForVerification)
            } else {
                modelPicker(.Settings.settingsVerificationModel, selection: $editor.draft.claudeVerificationModel,
                            recommended: ClaudeModel.recommendedForVerification)
            }
            Picker(selection: $editor.draft.verificationThinking) {
                ForEach(VerificationThinking.allCases, id: \.self) { thinking in
                    Text(thinking.name).tag(thinking)
                }
            } label: { Text(.Settings.settingsVerificationThinking) }
        } header: { Text(.Settings.settingsVerificationTitle) }
    }

    private func modelPicker<Model: AgentModel>(_ title: LocalizedStringResource, selection: Binding<Model>,
                                                recommended: [Model]) -> some View {
        Picker(selection: selection) {
            ForEach(selection.wrappedValue.pickerOptions(recommended: recommended, showAll: showAllModels), id: \.self) { model in
                Text(verbatim: model.name).tag(model)
            }
        } label: { Text(title) }
    }

    private var timeoutRepositories: [PublicationIdentity] {
        var repositories: [String: PublicationIdentity] = [:]
        func remember(host: String, projectID: Int, path: String) {
            guard projectID > 0, !path.isEmpty else { return }
            let identity = PublicationIdentity(host: host, entityID: projectID, label: path)
            repositories[identity.id] = identity
        }
        for item in monitor.attention.currentOpenItems {
            if let repository = WorkerExecutionTimeoutSettingsView.repositoryChoice(projectID: item.id.projectID, url: item.url) {
                repositories[repository.id] = repository
            }
        }
        for status in monitor.authoredMergeRequests.requests {
            if let repository = WorkerExecutionTimeoutSettingsView.repositoryChoice(projectID: status.request.projectID, url: status.request.webURL) {
                repositories[repository.id] = repository
            }
        }
        if let host = monitor.glab.resolvedHost, let username = monitor.glab.currentUsername {
            let scope = monitor.settings.configuredAutomation.scope
            for target in scope.repositoryOverrides(host: host, username: username) + scope.individualTargets(host: host, username: username) {
                if let path = scope.repositoryLabel(for: target) {
                    remember(host: host, projectID: target.projectID, path: path)
                }
            }
        }
        return repositories.values.sorted { ($0.label, $0.host, $0.entityID) < ($1.label, $1.host, $1.entityID) }
    }
}


struct OpenCodeModelPicker: View {
    @Binding var model: String
    let status: AssistantDependencyStatus?
    @State private var catalog: OpenCodeCLI.ModelCatalog?
    @State private var loadFailed = false
    @State private var showAll = false
    @State private var enterManually = false
    @State private var refresh = 0

    private struct Request: Equatable {
        let executable: URL?
        let refresh: Int
    }

    private var executable: URL? {
        guard case .ready(let url) = status else { return nil }
        return url
    }

    var body: some View {
        let request = Request(executable: executable, refresh: refresh)
        VStack(alignment: .leading, spacing: 8) {
            if let catalog {
                catalogPicker(catalog)
                DisclosureGroup(isExpanded: $enterManually) {
                    manualField
                } label: { Text(.Settings.settingsOpenCodeModelManual) }
            } else if executable != nil && !loadFailed {
                ProgressView {
                    Text(.Settings.settingsOpenCodeModelLoading)
                }
                .controlSize(.small)
            } else {
                if loadFailed {
                    Text(.Settings.settingsOpenCodeModelLoadFailed)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                manualField
            }
            if executable != nil && (catalog != nil || loadFailed) {
                Button {
                    refresh += 1
                } label: { Text(.Settings.settingsOpenCodeModelRefresh) }
            }
        }
        .task(id: request) {
            catalog = nil
            loadFailed = false
            guard let executable = request.executable else { return }
            let result = try? await OpenCodeCLI.modelCatalog(executable: executable)
            guard !Task.isCancelled else { return }
            catalog = result
            loadFailed = result == nil
            if result?.hasNonFreeModels == false { showAll = false }
        }
    }

    @ViewBuilder
    private func catalogPicker(_ catalog: OpenCodeCLI.ModelCatalog) -> some View {
        let options = catalog.options(showAll: showAll)
        Picker(selection: $model) {
            if model.isEmpty {
                Text(.Settings.settingsOpenCodeModelChoose).tag("").disabled(true)
            } else if !options.nonFree.contains(model) && !options.free.contains(model) {
                Text(verbatim: model).tag(model)
            }
            if !options.nonFree.isEmpty {
                if showAll {
                    Section {
                        modelOptions(options.nonFree)
                    } header: { Text(.Settings.settingsOpenCodeModelNonFree) }
                } else {
                    modelOptions(options.nonFree)
                }
            }
            if !options.free.isEmpty {
                Section {
                    modelOptions(options.free)
                } header: { Text(.Settings.settingsOpenCodeModelFree) }
            }
        } label: { Text(.Settings.settingsOpenCodeModel) }
        .pickerStyle(.menu)
        if catalog.hasNonFreeModels {
            Toggle(isOn: $showAll) { Text(.Settings.settingsCodingAgentShowNonRecommendedModels) }
                .toggleStyle(.checkbox)
        }
        if options.nonFree.isEmpty && options.free.isEmpty {
            Text(catalog.hasNonFreeModels
                ? .Settings.settingsOpenCodeModelNoRecommended : .Settings.settingsOpenCodeModelEmpty)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func modelOptions(_ references: [String]) -> some View {
        ForEach(references, id: \.self) { reference in
            Text(verbatim: reference).tag(reference)
        }
    }

    @ViewBuilder
    private var manualField: some View {
        TextField(.Settings.settingsOpenCodeModel, text: $model, prompt: Text(verbatim: "provider/model"))
            .autocorrectionDisabled()
        Text(.Settings.settingsOpenCodeModelHelp)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
