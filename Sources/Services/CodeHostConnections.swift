import Foundation
import Observation

/// One settings store and scheduler, one isolated account session per connected service.
/// A board filter is presentation state only. It never grants or revokes permission to run a job.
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
         start: Bool = true) {
        self.settings = settings
        let notifications = NotificationService()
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
    var visible: [TodoMonitorService] {
        let active = enabled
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
        let matches = enabled.filter { session in
            guard let host = session.glab.resolvedHost else { return false }
            return url.belongsToCodeHost(host) && session.provider == url.requestProvider
        }
        return matches.count == 1 ? matches.first : nil
    }

    func filter(_ provider: CodeHost?) {
        guard provider.map(settings.isEnabled) != false else { return }
        settings.codeHostFilter = provider
        settings.save()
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

    func recheckPendingSignIns() async {
        await withTaskGroup(of: Void.self) { group in
            for session in enabled where session.awaitingSignIn {
                group.addTask { await session.checkConnection(onlyIfPending: true) }
            }
        }
    }
}

extension TodoMonitorService {
    var provider: CodeHost { glab.provider }
    var enabledServices: [TodoMonitorService] { connections?.enabled ?? [self] }
    var visibleServices: [TodoMonitorService] { connections?.visible ?? [self] }
    var sessionEnabled: Bool { connections == nil || settings.isEnabled(provider) }
    var signedIn: Bool { glab.executableURL != nil && glab.currentUsername != nil && glab.authStatus == .authenticated }
    var awaitingSignIn: Bool {
        sessionEnabled && !signedIn && !isCheckingConnection && (glab.authStatus != .unknown || lastError != nil)
    }
    var needsServiceSetup: Bool {
        let sessions = enabledServices
        return sessions.isEmpty || sessions.allSatisfy {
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
