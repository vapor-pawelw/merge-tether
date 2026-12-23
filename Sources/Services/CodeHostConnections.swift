import Foundation
import Observation

/// One settings store and scheduler, one isolated account session per connected service.
/// The service picker changes presentation. Board sources also constrain background work.
@MainActor
@Observable
final class CodeHostConnections {
    let settings: SettingsManager
    let gitLab: TodoMonitorService
    let gitHub: TodoMonitorService
    private(set) var setupRevision: UInt64 = 0

    init(settings: SettingsManager = SettingsManager(),
         gitLab: CodeHostService = .init(provider: .gitLab),
         gitHub: CodeHostService = .init(provider: .gitHub),
         notifications: NotificationService = NotificationService(),
         start: Bool = true) {
        self.settings = settings
        self.gitLab = TodoMonitorService(settings: settings, glab: gitLab, notifications: notifications, managed: true)
        self.gitHub = TodoMonitorService(settings: settings, glab: gitHub, notifications: notifications, managed: true)
        self.gitLab.connections = self
        self.gitHub.connections = self
        settings.onAutomationChanged = { [weak self] previous in
            self?.enabled.forEach { $0.automationConfigurationChanged(previous: previous) }
        }
        AssistantAutomationRunner.onJobFinished = { [weak self] handoff in
            guard let self else { return }
            let owner = self.monitor(host: handoff.key.work.host)
            (owner ?? self.primary).jobFinished(handoff, refresh: owner != nil)
        }
        if start {
            AssistantAutomationRunner.synchronizeInterruptedRuns(settings: settings)
            for session in enabled { Task { await session.bootstrap() } }
        }
    }

    var all: [TodoMonitorService] { [gitLab, gitHub] }
    var enabled: [TodoMonitorService] { all.filter { settings.isEnabled($0.provider) } }
    var boardServices: [TodoMonitorService] { enabled.filter { !$0.glab.boardFilter.isEmpty } }
    var visible: [TodoMonitorService] {
        let active = boardServices
        guard active.count > 1, let filter = settings.codeHostFilter else { return active }
        return active.filter { $0.provider == filter }
    }
    var primary: TodoMonitorService { enabled.first ?? gitLab }
    var hasActiveWorkForUpdate: Bool { all.contains(where: \.hasActiveWorkForUpdate) }

    func monitor(_ provider: CodeHost) -> TodoMonitorService { provider == .gitLab ? gitLab : gitHub }

    func monitor(host: String) -> TodoMonitorService? {
        let matches = enabled.filter { $0.glab.resolvedHost?.lowercased() == host.lowercased() }
        return matches.count == 1 ? matches.first : nil
    }

    func monitor(for url: URL) -> TodoMonitorService? {
        let matches = boardServices.filter { session in
            guard let host = session.glab.resolvedHost else { return false }
            return url.belongsToCodeHost(host) && session.provider == url.requestProvider && session.glab.boardFilter.includes(url)
        }
        return matches.count == 1 ? matches.first : nil
    }

    func filter(_ provider: CodeHost?) {
        guard provider.map({ boardServices.map(\.provider).contains($0) }) != false else { return }
        settings.codeHostFilter = provider
        settings.save()
    }

    /// Settings stages changes across services. Validate every account before
    /// applying any of them, including after a CLI account or domain switch.
    @discardableResult
    func applyBoardSources(_ changes: [BoardSourceAccount: BoardSources]) -> Bool {
        guard changes.keys.allSatisfy({ settings.isEnabled($0.provider) && monitor($0.provider).glab.boardAccount == $0 })
        else { return false }
        let changed = changes.filter { settings.boardSources(for: $0.key) != $0.value }
        guard !changed.isEmpty else { return true }
        let previous = settings.boardSourcesByAccount
        let filter = settings.codeHostFilter
        for (account, sources) in changed { settings.boardSourcesByAccount[account.id] = sources }
        if let filter, !boardServices.contains(where: { $0.provider == filter }) { settings.codeHostFilter = nil }
        guard settings.save() else {
            settings.boardSourcesByAccount = previous
            settings.codeHostFilter = filter
            settings.save()
            return false
        }
        for account in changed.keys { monitor(account.provider).boardSourcesDidChange() }
        return true
    }

    func setEnabled(_ enabled: Bool, for provider: CodeHost, hostname: String? = nil) async {
        let session = monitor(provider)
        let wasEnabled = settings.isEnabled(provider)
        if provider == .gitHub {
            let input = hostname ?? settings.gitHubHost
            guard let host = enabled ? settings.validGitHubHost(input) : CodeHost.gitHubHostname(input) else { return }
            if wasEnabled && (!enabled || host != settings.gitHubHost) { session.disconnect() }
            settings.gitHubHost = host
            settings.gitHubEnabled = enabled
        } else {
            if wasEnabled && !enabled { session.disconnect() }
            settings.gitLabEnabled = enabled
        }
        settings.codeHostFilter = nil
        settings.save()
        if enabled {
            session.glab.resolvedHost = settings.host(for: provider)
            session.glab.executableURL = settings.executable(for: provider)
            await session.bootstrap()
        }
    }

    /// On first setup, Skip at the selection step opts out of all services.
    /// Skipping the subsequent login step retains successfully connected accounts.
    func skipSetup(keepAuthenticated: Bool) {
        guard !settings.onboardingCompleted else { return }
        setupRevision &+= 1
        for owner in enabled where !keepAuthenticated || !owner.signedIn {
            owner.disconnect()
            if owner.provider == .gitLab { settings.gitLabEnabled = false }
            else { settings.gitHubEnabled = false }
        }
        settings.codeHostFilter = nil
        settings.save()
    }

    func refresh() async {
        await withTaskGroup(of: Void.self) { group in
            for monitor in enabled {
                group.addTask { await monitor.refreshManually() }
            }
        }
    }

    func recheckAccessOnActivation() async {
        await withTaskGroup(of: Void.self) { group in
            for session in enabled where session.awaitingSignIn {
                group.addTask { await session.checkConnection(onlyIfPending: true) }
            }
            if gitHub.signedIn, gitHub.glab.gitHubOrganizationAccessBlock != nil {
                group.addTask { await self.gitHub.recheckGitHubOrganizationAccess() }
            }
        }
    }
}

extension TodoMonitorService {
    var provider: CodeHost { glab.provider }
    var enabledServices: [TodoMonitorService] { connections?.enabled ?? [self] }
    var boardServices: [TodoMonitorService] { connections?.boardServices ?? [self] }
    var showsRepositoryService: Bool { boardServices.count > 1 }
    var visibleServices: [TodoMonitorService] { connections?.visible ?? [self] }
    var sessionEnabled: Bool { connections == nil || settings.isEnabled(provider) }
    var signedIn: Bool {
        glab.executableURL != nil && glab.currentUsername != nil && glab.authStatus == .authenticated
            && (!glab.usesBoardSources || glab.boardAccount != nil)
    }
    var needsBoardSources: Bool { boardServices.isEmpty && enabledServices.contains(where: \.signedIn) }
    var awaitingSignIn: Bool {
        sessionEnabled && !signedIn && !isCheckingConnection && (glab.authStatus != .unknown || lastError != nil)
    }
    var needsServiceSetup: Bool {
        let sessions = enabledServices
        return needsBoardSources || sessions.isEmpty || sessions.allSatisfy {
            $0.lastRefresh == nil && !$0.signedIn && ($0.lastError == .cliNotInstalled || $0.lastError == .notAuthenticated
                || $0.glab.authStatus == .notAuthenticated)
        }
    }

    func session(for url: URL) -> TodoMonitorService? {
        if let connections { return connections.monitor(for: url) }
        guard let host = glab.resolvedHost, url.belongsToCodeHost(host), provider == url.requestProvider else { return nil }
        return self
    }

    func refreshConnectedServices() async {
        if let connections { await connections.refresh() }
        else { await refreshManually() }
    }
}


extension SettingsManager {
    func codeHost(for host: String) -> CodeHost {
        gitHubEnabled && host == gitHubHost ? .gitHub : .gitLab
    }

    /// Retry and headless workers have no UI session. Bind them to the host saved with the
    /// job, even when the board currently shows only a different service.
    func workerService(host: String, requestURL: URL?, supplied: CodeHostService? = nil) throws -> CodeHostService {
        let provider = supplied?.provider ?? requestURL?.requestProvider ?? codeHost(for: host)
        if let requestURL {
            guard requestURL.requestProvider == provider, requestURL.belongsToCodeHost(host) else {
                throw AssistantJobExecutor.ExecutionError.wrongAccount
            }
        }
        if supplied == nil {
            guard isEnabled(provider), provider != .gitHub || host == gitHubHost,
                  provider != .gitLab || !gitHubEnabled || host != gitHubHost else {
                throw AssistantJobExecutor.ExecutionError.wrongAccount
            }
        }
        let session = supplied ?? CodeHostService(provider: provider)
        session.ownershipSettings = self
        if provider == .gitHub {
            guard CodeHost.gitHubHostname(host) == host, session.resolvedHost == nil || session.resolvedHost == host else {
                throw AssistantJobExecutor.ExecutionError.wrongAccount
            }
            session.resolvedHost = host
        }
        return session
    }

    func prepareWorkerService(_ service: CodeHostService) async {
        if let executable = executable(for: service.provider) { service.executableURL = executable }
        else if service.executableURL == nil { service.executableURL = await OnboardingDetector.findExecutable(for: service.provider) }
    }
}
