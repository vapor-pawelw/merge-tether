import AppKit
import MergeTetherRemote
import SwiftUI

struct CommandCenterView: View {
    let monitor: TodoMonitorService
    let updates: UpdateService
    let updater: AppUpdater
    let agentQuestion: AgentQuestionConversation
    @State private var showingInbox = false
    @State private var showingAgentQuestion = false
    @State private var pendingQuestionLink: URL?
    @State private var questionMergeRequest: URL?
    @State private var regenerationOwner: TodoMonitorService?
    @State private var regenerationPresentation: DraftRegenerationPresentation?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var agentQuestionButton: some View {
        Button { showingAgentQuestion = true } label: {
            Image(systemName: "questionmark.bubble.fill")
        }
        .help(Text(.AgentQuestion.agentQuestionTitle))
        .accessibilityLabel(Text(.AgentQuestion.agentQuestionTitle))
    }

    @ViewBuilder private var agentQuestionSheet: some View {
        if let owner = monitor.agentQuestionOwner,
           case .ready(let executable) = monitor.assistantDependencies.statuses[owner.assistant] {
            let configuration = monitor.agentQuestionConfiguration
            AgentQuestionSheet(conversation: agentQuestion, configuration: configuration, submit: { text in
                agentQuestion.submit(text, owner: owner, executable: executable,
                                     configuration: configuration, monitor: monitor)
            }, canOpenLink: { isQuestionMergeRequestLink($0) || AgentQuestionSource.isEvidenceLink($0) },
               openLink: openQuestionLink)
        }
    }

    private func openQuestionLink(_ url: URL) -> OpenURLAction.Result {
        if isQuestionMergeRequestLink(url) {
            pendingQuestionLink = url
            showingAgentQuestion = false
            return .handled
        }
        if AgentQuestionSource.isEvidenceLink(url) { return .systemAction }
        return .discarded
    }

    private func isQuestionMergeRequestLink(_ url: URL) -> Bool {
        let board = monitor.connectedBoard
        return (board.own + board.reviewed + board.otherMergeRequests).contains { $0.displayURL == url }
    }

    var body: some View {
        windowPresentation(monitor.connectedBoard)
            .task { await prepareWindow() }
            .task {
                while !Task.isCancelled {
                    monitor.enabledServices.forEach { $0.refreshRuntimeAssistantAvailability() }
                    do { try await Task.sleep(for: .seconds(600), tolerance: .seconds(30)) } catch { return }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                monitor.enabledServices.forEach { $0.refreshRuntimeAssistantAvailability() }
            }
            .onAppear {
                MainWindowPresentation.openWindow = { openWindow(id: "main") }
                SettingsNavigation.shared.openSettingsWindow = { openSettings() }
                monitor.boardServices.forEach { $0.authoredMergeRequests.setVisible(true) }
                monitor.markMenuOpened()
            }
            .onChange(of: monitor.boardServices.map(\.provider)) { _, active in
                monitor.connections?.all.forEach { $0.authoredMergeRequests.setVisible(active.contains($0.provider)) }
            }
            .onDisappear { monitor.enabledServices.forEach { $0.authoredMergeRequests.setVisible(false) } }
            .environment(\.showsRepositoryService, monitor.showsRepositoryService)
    }

    private func windowPresentation(_ display: ConnectedBoard) -> some View {
        boardContent(display)
            .frame(minWidth: 640, minHeight: 680)
            .overlay(alignment: .bottomTrailing) { automationNotices }
            .navigationTitle(Text(.Board.boardTitle))
            .toolbar { windowToolbar(inboxCount: display.inbox.items.count, inboxIsCurrent: display.inboxState == .current) }
            .onChange(of: monitor.agentQuestionOwner, initial: true) { _, owner in
                showingAgentQuestion = false
                agentQuestion.activate(owner)
            }
            .onChange(of: monitor.agentQuestionRevisions) { _, _ in
                showingAgentQuestion = false
                pendingQuestionLink = nil
                questionMergeRequest = nil
                regenerationPresentation = nil
                regenerationOwner = nil
            }
            .sheet(isPresented: $showingAgentQuestion, onDismiss: {
                questionMergeRequest = pendingQuestionLink
                pendingQuestionLink = nil
            }) { agentQuestionSheet }
            .sheet(item: $regenerationPresentation) { (regenerationOwner ?? monitor).draftRegenerationSheet($0) }
            .alert(Text(.DraftMR.failed), isPresented: Binding(
                get: { readyFailure?.markMergeRequestReadyError != nil },
                set: { if !$0 { readyFailure?.markMergeRequestReadyError = nil } })) {
                    Button(role: .cancel) { readyFailure?.markMergeRequestReadyError = nil } label: { Text(.DraftMR.ok) }
                } message: {
                    if let error = readyFailure?.markMergeRequestReadyError { Text(verbatim: error) }
                }
    }

    private func boardContent(_ display: ConnectedBoard) -> some View {
        let services = monitor.enabledServices.filter { owner in
            monitor.settings.codeHostFilter.map { $0 == owner.provider } ?? true
        }
        let awaitingCatalog = monitor.settings.onboardingCompleted && services.contains { owner in
            if !owner.glab.boardFilter.isEmpty { return owner.boardRefreshState == .syncing }
            return owner.isCheckingConnection ||
                (owner.glab.authStatus == .unknown && owner.lastError == nil)
        }
        let initialRefresh: BoardRefreshState = awaitingCatalog ? .syncing : display.state
        let refreshing = awaitingCatalog || monitor.showsConnectedRefreshProgress
        return VStack(spacing: 0) {
            if monitor.needsServiceSetup {
                ServiceSetupPlaceholder(needsSources: monitor.needsBoardSources) {
                    SettingsNavigation.shared.showIntegration { openSettings() }
                }
            } else {
                boardRefreshBanner(visible: refreshing)
                statusBanners
                NotificationPermissionView(notifications: monitor.notifications,
                                           enabled: monitor.settings.notificationsEnabled)
                    .padding(.horizontal, 18)
                CommandCenterBoardView(monitor: monitor, board: display, refreshState: initialRefresh,
                                           questionMergeRequest: $questionMergeRequest)
                ForEach(monitor.boardServices, id: \.provider) { owner in
                    ForEach(owner.undoableReviewRemovals, id: \.automatic) { removal in
                        ReviewRemovalBanner(removal: removal, monitor: owner)
                    }
                    if let todo = owner.undoableTodo { undoBanner(todo, monitor: owner) }
                }
                accountFooter
            }
        }
    }

    private func boardRefreshBanner(visible: Bool) -> some View {
        VStack(spacing: 0) {
            if visible {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(.Board.boardRefreshing)
                    Spacer(minLength: 0)
                }
                .font(.caption.weight(.medium))
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.08))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("command-center.board-refresh")
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .clipped()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: visible)
    }

    private var automationNotices: some View {
        VStack(alignment: .trailing, spacing: 10) {
            ForEach(monitor.visibleServices, id: \.provider) { owner in
                if let notice = owner.automationToggleNotices.current {
                    AutomationToggleNoticeView(notice: notice, provider: owner.provider) { owner.automationToggleNotices.dismiss(notice.id) }
                }
                if let event = owner.autoHandledEventBanner {
                    AutoHandledEventBannerView(event: event, provider: owner.provider) { owner.dismissAutoHandledEventBanner(event.id) }
                }
            }
        }
        .padding(18)
    }

    @ToolbarContentBuilder
    private func windowToolbar(inboxCount: Int, inboxIsCurrent: Bool) -> some ToolbarContent {
        if let connections = monitor.connections, connections.boardServices.count > 1 {
            ToolbarItem(placement: .navigation) {
                CodeHostFilterPicker(connections: connections)
            }
        }
        if !monitor.needsServiceSetup, monitor.agentQuestionOwner != nil, monitor.selectedAssistantReady {
            ToolbarItem(placement: .primaryAction) {
                agentQuestionButton
            }
            if #available(macOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .primaryAction)
            }
        }
        if !monitor.needsServiceSetup {
            ToolbarItemGroup(placement: .primaryAction) {
                globalAutomationToggle
                Button { Task { await monitor.refreshConnectedServices() } } label: {
                    Label(.CommandCenter.commandCenterRefresh, systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(monitor.showsConnectedRefreshProgress)
            }
        }
        if AppUpdateControls.showsInToolbar(updater.presentation.phase) {
            ToolbarItem(placement: .primaryAction) {
                AppUpdateControls(updater: updater, inToolbar: true)
            }
        }
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .primaryAction)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            appActionsMenu
            if !monitor.needsServiceSetup {
                inboxButton(count: inboxCount, showsCount: inboxCount > 0 || inboxIsCurrent)
            }
            Button { openSettings() } label: {
                Label { Text(.CommandCenter.commandCenterSettings) } icon: { Image(systemName: "gearshape") }
            }
        }
    }

    private func inboxButton(count: Int, showsCount: Bool) -> some View {
        Button { showingInbox.toggle() } label: {
            Label {
                Text(.Board.boardInboxButton)
            } icon: {
                Image(systemName: "tray")
                    .overlay(alignment: .topTrailing) {
                        if count > 0 {
                            Text(count > 99 ? "99+" : String(count))
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 3)
                                .frame(minWidth: 14, minHeight: 14)
                                .background(.red, in: Capsule())
                                .offset(x: 7, y: -7)
                                .accessibilityHidden(true)
                        }
                    }
            }
        }
        .help(Text(.Board.boardInboxButton))
        .accessibilityLabel(showsCount ? Text(.Board.boardInboxAccessibilityCount(count)) : Text(.Board.boardInboxButton))
        .popover(isPresented: $showingInbox, arrowEdge: .top) {
            CommandCenterInboxView(monitor: monitor)
        }
    }

    private var readyFailure: TodoMonitorService? {
        monitor.enabledServices.first { $0.markMergeRequestReadyError != nil }
    }

    private var appActionsMenu: some View {
        let phases = monitor.visibleServices.compactMap { $0.draftRegeneration.batch?.phase }
        let phase = phases.first(where: { $0 == .ready }) ?? phases.first
        return Menu {
            Button { openWindow(id: "remote-access") } label: {
                Label(.Remote.remoteMacPairPhone, systemImage: "iphone")
            }
            ClearAssistantRunFilesMenuItem(monitor: monitor)
            if let github = monitor.enabledServices.first(where: { $0.provider == .gitHub }) {
                CopyGitHubDiagnosticsButton(monitor: github)
            }
            ForEach(monitor.visibleServices, id: \.provider) { owner in
                let regeneration = owner.draftRegeneration
                Section {
                    if let phase = regeneration.batch?.phase {
                        Button(phase.regenerationTitle) {
                            regenerationOwner = owner
                            regenerationPresentation = .init(scope: nil)
                        }
                        .accessibilityIdentifier("draft-regeneration.resume")
                    } else {
                        Button(.DraftRegeneration.draftRegenerationAllAction) {
                            guard requireCodingAssistant(owner) else { return }
                            regenerationOwner = owner
                            regenerationPresentation = .init(scope: .all)
                        }
                        .disabled(!regeneration.isAvailable || regeneration.count(for: .all) == 0)
                        .accessibilityIdentifier("draft-regeneration.all")
                    }
                } header: {
                    if monitor.enabledServices.count > 1 { Text(verbatim: owner.provider.name) }
                }
            }
        } label: {
            Label { Text(.CommandCenter.commandCenterMoreActions) } icon: {
                Image(systemName: "ellipsis")
                    .overlay(alignment: .topTrailing) {
                        if phase == .ready {
                            Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                                .offset(x: 3, y: -3).accessibilityHidden(true)
                        }
                    }
            }
        }
        .menuIndicator(.hidden)
        .help(Text(.CommandCenter.commandCenterMoreActions))
        .accessibilityLabel(Text(.CommandCenter.commandCenterMoreActions))
        .accessibilityValue(phase.map { Text($0.regenerationTitle) } ?? Text(verbatim: ""))
    }

    /// App-wide killswitch: off overrides presets and per-MR choices without changing them.
    private var globalAutomationToggle: some View {
        let settings = monitor.settings
        let available = settings.configuredAutomationAvailable
        let active = settings.automationGloballyActive
        return Button { monitor.requestGlobalAutomationToggle(confirm: confirmGlobalAutomationChange) } label: {
            Label { Text(.CommandCenter.commandCenterAutomationToggle) } icon: {
                Image(systemName: active ? "play.fill" : "pause.fill")
                    .foregroundStyle(active ? Color.accentColor : Color.secondary)
            }
        }
        .disabled(!available)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(Text(!available ? .CommandCenter.commandCenterAutomationHelpManual
            : active ? .CommandCenter.commandCenterAutomationHelpActive : .CommandCenter.commandCenterAutomationHelpSuspended))
    }

    @ViewBuilder
    private var statusBanners: some View {
        PersistenceDegradedBanner(settings: monitor.settings)
        if monitor.settings.configuredAutomationAvailable, !monitor.settings.automationGloballyEnabled {
            HStack(spacing: 10) {
                Label { Text(.CommandCenter.commandCenterAutomationSuspendedBanner) } icon: {
                    Image(systemName: "pause.fill")
                }
                Spacer()
                Button { monitor.setAutomationGloballyEnabled(true) } label: {
                    Text(.CommandCenter.commandCenterAutomationSuspendedResume)
                }
                .buttonStyle(.link)
            }
            .font(.caption).padding(10).background(.orange.opacity(0.1))
        }
        ForEach(monitor.enabledServices, id: \.provider) { owner in
            connectionStatus(owner)
        }
        if monitor.settings.onboardingCompleted {
            AssistantCLIHealthBanner(monitor: monitor)
        }
    }

    @ViewBuilder private func connectionStatus(_ monitor: TodoMonitorService) -> some View {
        if monitor.draftRecoveryFailed, let directory = monitor.glab.api.draftRecoveryDirectory {
            HStack {
                Label(.Board.boardServicesRecovery, systemImage: "lock.doc")
                Spacer()
                Button(.Board.boardServicesShowBackup) {
                    NSWorkspace.shared.open(directory)
                }
                Button(.Board.boardStaleRetry) { Task { await monitor.refreshManually() } }
            }
            .font(.caption).padding(10).background(.orange.opacity(0.1))
        }
        if let block = monitor.glab.gitHubOrganizationAccessBlock {
            GitHubOrganizationAccessBanner(monitor: monitor, block: block)
                .padding(10).background(.orange.opacity(0.1))
        } else if monitor.provider == .gitHub && (monitor.lastError != nil || monitor.inboxRefreshState == .unavailable
            || monitor.attention.hasError || monitor.authoredMergeRequests.hasError) {
            HStack {
                Image(systemName: "exclamationmark.triangle")
                if monitor.glab.currentUsername == nil || monitor.lastError == .notAuthenticated {
                    Text(.Board.boardServicesGithubSignIn(monitor.settings.gitHubHost))
                } else if monitor.inboxRefreshState == .partial {
                    Text(.Board.boardServicesGithubDraftsFailed)
                } else {
                    Text(.Board.boardServicesGithubFailed)
                }
                Spacer()
                CopyGitHubDiagnosticsButton(monitor: monitor)
                Button(.GitLabConnection.integrationSettings) { SettingsNavigation.shared.showIntegration { openSettings() } }
                Button(.Board.boardStaleRetry) { Task { await monitor.refreshManually() } }
            }
            .font(.caption).padding(10).background(.orange.opacity(0.1))
        } else if let error = monitor.lastError {
            ErrorBannerView(error: error, authStatus: monitor.glab.authStatus,
                isRetrying: monitor.showsGlobalRefreshProgress || monitor.isLoading,
                onRetry: { Task { await monitor.refreshManually() } },
                onOpenSetup: { openWindow(id: "onboarding") },
                onOpenIntegration: { SettingsNavigation.shared.showIntegration { openSettings() } })
        } else if monitor.boardRefreshState == .unavailable {
            HStack {
                Label { Text(.Board.boardInitialSyncFailed) } icon: { Image(systemName: "exclamationmark.triangle") }
                Spacer()
                Button { Task { await monitor.refreshManually() } } label: { Text(.CommandCenter.commandCenterRefresh) }
            }
            .font(.caption).foregroundStyle(.orange).padding(10)
        } else if monitor.attention.hasError || monitor.authoredMergeRequests.hasError {
            HStack(spacing: 10) {
                Label { Text(.Board.boardStale) } icon: { Image(systemName: "exclamationmark.triangle") }
                    .foregroundStyle(.orange)
                Spacer(minLength: 0)
                Button(.Board.boardStaleRetry) { Task { await monitor.refreshManually() } }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(monitor.showsGlobalRefreshProgress)
            }
            .font(.caption).padding(10)
        }
        if let error = monitor.lastInboxActionError {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange).accessibilityHidden(true)
                if monitor.provider == .gitHub {
                    Text(.Board.boardServicesGithubWriteFailed)
                } else {
                    Text(.CommandCenter.commandCenterInboxActionFailed)
                    Text(GlabErrorPresentation(error: error, authStatus: monitor.glab.authStatus).title)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button { monitor.dismissInboxActionFailure() } label: {
                    Image(systemName: "xmark").accessibilityLabel(Text(.CommandCenter.commandCenterClose))
                }
                .buttonStyle(.borderless)
            }
            .font(.caption).padding(10)
        }
        if let error = monitor.assistantJobActionError {
            Text(verbatim: error).font(.caption).foregroundStyle(.orange).padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if let id = monitor.failedAutomationTodoID {
            Text(.Menu.menuErrorAutomation(id)).font(.caption).padding(8).foregroundStyle(.orange)
        }
    }

    private func accountPerson(_ monitor: TodoMonitorService) -> PersonIdentity {
        guard let username = monitor.glab.currentUsername else { return .init(name: nil, username: nil) }
        let own = monitor.authoredMergeRequests.requests.lazy.map(\.request.author)
            .first { $0.username.caseInsensitiveCompare(username) == .orderedSame }
        return own?.person ?? .init(name: nil, username: username)
    }

    private var accountFooter: some View {
        HStack(spacing: 12) {
            ForEach(monitor.enabledServices, id: \.provider) { owner in
                HStack(spacing: 5) {
                    PersonLabel(person: accountPerson(owner), fallback: Text(.CommandCenter.commandCenterAccountUnavailable))
                    if let host = owner.glab.resolvedHost { Text(verbatim: host).foregroundStyle(.secondary) }
                }.lineLimit(1)
            }
            Spacer()
            if monitor.settings.onboardingCompleted {
                Button { SettingsNavigation.shared.showCodingAgent(openSettings: { openSettings() }) } label: {
                    HStack(spacing: 5) {
                        if let assistant = monitor.settings.automation.selectedAssistant {
                            CodingProviderIcon(provider: assistant.glyph)
                            Text(assistant.displayName)
                            Image(systemName: monitor.selectedAssistantReady ? "checkmark.circle" : "exclamationmark.circle")
                        } else {
                            Text(.Settings.settingsAssistantNone)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .font(.caption).padding(.horizontal, 18).padding(.vertical, 10)
        .background(.bar)
    }

    private func undoBanner(_ todo: Todo, monitor: TodoMonitorService) -> some View {
        HStack {
            Text(.Board.boardEventRead(todo.displayTitle)).lineLimit(1)
            Spacer()
            Button { withAnimation { monitor.undoMarkDone() } } label: { Text(.Menu.menuUndoAction) }
                .keyboardShortcut("z", modifiers: .command)
        }
        .font(.caption).padding(12).background(Color.accentColor.opacity(0.08))
    }

    private func prepareWindow() async {
        monitor.enabledServices.forEach { $0.refreshRuntimeAssistantAvailability() }
        if !monitor.settings.onboardingCompleted {
            NSApplication.shared.activate(ignoringOtherApps: true)
            openWindow(id: "onboarding")
        }
        if updates.shouldShowWhatsNew {
            updates.loadWhatsNew()
            if updates.whatsNewEntry != nil { openWindow(id: "whats-new") }
        } else {
            updates.seedIfNeeded()
        }
    }
}

extension TodoMonitorService {
    func draftRegenerationSheet(_ presentation: DraftRegenerationPresentation) -> some View {
        let coordinator = draftRegeneration
        return DraftRegenerationSheet(presentation: presentation, provider: provider, isAvailable: { coordinator.isAvailable },
            batch: { coordinator.batch }, count: { coordinator.count(for: $0) },
            mergeRequestCount: { coordinator.mergeRequestCount },
            start: { scope, guidance in
                let instructions: String? = switch guidance {
                case nil: nil
                case .instructions(let text)?: text
                case .style(let style)?: DraftRegenerationCoordinator.instructions(for: style)
                }
                return requireCodingAssistant(self) && coordinator.start(scope, instructions: instructions)
            },
            apply: { await coordinator.apply($0, batchID: $1) },
            discard: { coordinator.discard($0) })
    }
}

struct CodeHostFilterPicker: View {
    let connections: CodeHostConnections

    var body: some View {
        // Swift 6.3.1 crashes when lowering an isolated method reference as the setter.
        Picker(selection: Binding(get: { connections.settings.codeHostFilter }, set: { connections.filter($0) })) {
            Text(.Board.boardServicesAll).tag(CodeHost?.none)
            ForEach(CodeHost.allCases) { provider in
                Text(verbatim: provider.name).tag(Optional(provider))
            }
        } label: { Text(.Board.boardServicesFilter) }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
        .accessibilityIdentifier("command-center.service-filter")
    }
}

private struct CopyGitHubDiagnosticsButton: View {
    let monitor: TodoMonitorService

    var body: some View {
        Button(.Board.boardServicesGithubCopyDiagnostics) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(monitor.gitHubRefreshReport(), forType: .string)
        }
    }
}

struct GitHubOrganizationAccessBanner: View {
    let monitor: TodoMonitorService
    let block: GitHubOrganizationAccessBlock
    @State private var failedLogin: CodeHostLogin?
    @State private var openingTerminal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(block.reason == .ipAllowList
                    ? .Board.boardServicesGithubNetworkBlocked(block.organization)
                    : .Board.boardServicesGithubSSORequired(block.organization))
                    .fontWeight(.semibold)
            } icon: {
                Image(systemName: "lock.shield").foregroundStyle(.orange)
            }
            Text(block.reason == .ipAllowList ? .Board.boardServicesGithubNetworkHelp : .Board.boardServicesGithubSSOHelp)
            StatusFlowLayout(spacing: 8, centerRows: true) {
                if block.reason == .ipAllowList,
                   let networkSettings = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                    Link(destination: networkSettings) { Text(.Board.boardServicesGithubOpenNetwork) }
                } else if let url = block.signInURL {
                    Link(destination: url) {
                        Text(block.host == CodeHost.defaultGitHubHost || block.host.hasSuffix(".ghe.com")
                            ? .Board.boardServicesGithubOpenSSO : .Board.boardServicesGithubOpenOrganization)
                    }
                    if let login = monitor.loginCommand {
                        Button(.Settings.settingsServicesLoginTerminal) {
                            openingTerminal = true
                            failedLogin = nil
                            Task {
                                defer { openingTerminal = false }
                                guard monitor.glab.gitHubOrganizationAccessBlock == block, monitor.loginCommand == login else { return }
                                do { try await login.openInTerminal() }
                                catch { failedLogin = login }
                            }
                        }
                        .disabled(openingTerminal)
                    }
                }
                Button(.Board.boardServicesGithubCheckAccess) { Task { await monitor.recheckGitHubOrganizationAccess() } }
                    .disabled(monitor.isRecheckingGitHubOrganizationAccess)
                if monitor.isRecheckingGitHubOrganizationAccess { ProgressView().controlSize(.small) }
                CopyGitHubDiagnosticsButton(monitor: monitor)
            }
            if let failedLogin, failedLogin == monitor.loginCommand, block.reason == .sso {
                Text(.Settings.settingsServicesLoginFailed).foregroundStyle(.orange)
                CommandBox(command: failedLogin.command)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ServiceSetupPlaceholder: View {
    let needsSources: Bool
    let openConnections: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label {
                Text(needsSources ? .Settings.settingsSourcesChoose : .Board.boardServicesEmptyTitle)
            } icon: {
                Image(systemName: needsSources ? "square.grid.2x2" : "arrow.triangle.pull")
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color.accentColor)
            }
        } description: {
            Text(needsSources ? .Settings.settingsSourcesEmpty : .Board.boardServicesNone)
                .frame(maxWidth: 360)
                .multilineTextAlignment(.center)
        } actions: {
            Button(.Board.boardServicesConfigure, action: openConnections)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("board.setup.connections")
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
