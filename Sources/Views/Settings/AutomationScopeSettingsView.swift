import SwiftUI

struct AutomationScopeSettingsView: View {
    let monitor: TodoMonitorService
    @State private var confirmingDraftAutomation = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Picker(selection: Binding(
                    get: { monitor.settings.automation.scope.mode },
                    set: { mode in
                        monitor.settings.automation.scope.mode = mode
                        monitor.settings.save()
                    }
                )) {
                    Text(.Settings.settingsAutomationScopeAll).tag(MRAutomationScope.Mode.all)
                    Text(.Settings.settingsAutomationScopeSelected).tag(MRAutomationScope.Mode.selected)
                } label: { Text(.Settings.settingsAutomationScopeTitle) }
                .pickerStyle(.segmented)
                .labelsHidden()
                .help(Text(.Settings.settingsAutomationScopeHelp))
                Toggle(isOn: Binding(
                    get: { monitor.settings.automation.scope.pauseDraftsByDefault },
                    set: { paused in
                        if paused {
                            monitor.settings.automation.scope.pauseDraftsByDefault = true
                            monitor.settings.save()
                        } else {
                            confirmingDraftAutomation = true
                            Task {
                                defer { confirmingDraftAutomation = false }
                                guard confirmDraftAutomation(message: .Menu.menuScopeDraftConfirmationGlobalMessage) else { return }
                                monitor.settings.automation.scope.pauseDraftsByDefault = false
                                monitor.settings.save()
                            }
                        }
                    }
                )) { Text(.AutomationProfiles.pauseDrafts) }
                .toggleStyle(.checkbox)
                .disabled(confirmingDraftAutomation)
                .help(Text(.Menu.menuScopePauseDraftsHelp))
                if monitor.settings.configuredAutomation.hasEnabledAutomation,
                   monitor.settings.boardOrderingMethod == .automatic {
                    Picker(selection: Binding(
                        get: { monitor.settings.boardGrouping },
                        set: { grouping in
                            monitor.settings.boardGrouping = grouping
                            monitor.settings.save()
                        }
                    )) {
                        Text(.BoardActivity.withoutAutomationChoice).tag(MRBoardGrouping.withoutAutomation)
                        Text(.BoardActivity.draftsChoice).tag(MRBoardGrouping.drafts)
                    } label: { Text(.BoardActivity.groupingTitle) }
                    .help(Text(.BoardActivity.groupingHelp))
                }
                Text(.AutomationProfiles.scopePrecedence).font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22).padding(.vertical, 16)
            Divider()
            ManagedMergeRequestsView(monitor: monitor)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .onAppear {
            monitor.authoredMergeRequests.setVisible(true)
            Task { await monitor.refreshNow() }
        }
        .onDisappear { monitor.authoredMergeRequests.setVisible(false) }
    }
}
