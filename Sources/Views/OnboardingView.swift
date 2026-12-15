import SwiftUI

struct OnboardingView: View {
    let monitor: TodoMonitorService
    let crashReporting: CrashReporting

    @Environment(\.dismissWindow) private var dismissWindow
    @State private var availableSteps: [Step]
    @State private var skippedLogin = false
    @State private var step: Step = .services
    @State private var gitHub: GitHubHostSelection
    @State private var sources = BoardSourcesDraft()
    @State private var automationEnabled = false
    @State private var automationChoice = AutomationPreset.safe
    @State private var assistant: AutomationAssistant?
    @State private var openCodeModel: String
    @State private var assistantSetup: AutomationAssistant?

    init(monitor: TodoMonitorService, crashReporting: CrashReporting) {
        self.monitor = monitor
        _gitHub = State(initialValue: GitHubHostSelection(savedHost: monitor.settings.gitHubHost))
        self.crashReporting = crashReporting
        _availableSteps = State(initialValue: Step.allCases.filter { $0 != .crashReporting || crashReporting.needsConsent })
        let automation = monitor.settings.automation
        _assistant = State(initialValue: automation.selectedAssistant)
        _openCodeModel = State(initialValue: automation.openCodeModel)
        _step = State(initialValue: Self.startingStep(hasCompletedSetup: monitor.settings.onboardingCompleted,
            cliAvailable: !monitor.enabledServices.isEmpty && monitor.enabledServices.allSatisfy { $0.glab.executableURL != nil }))
    }

    static func startingStep(hasCompletedSetup: Bool, cliAvailable: Bool) -> Step {
        hasCompletedSetup && cliAvailable ? .signIn : .services
    }

    enum Step: Int, CaseIterable {
        case services
        case signIn
        case sources
        case notifications
        case launchAtLogin
        case crashReporting
        case automation
        case commentAuthorship
        case done

        var isSkippable: Bool {
            switch self {
            case .services, .signIn, .notifications, .launchAtLogin, .crashReporting: true
            default: false
            }
        }
    }

    private var steps: [Step] {
        availableSteps.filter { $0 != .signIn || !skippedLogin || step == .signIn }
    }

    var body: some View {
        OnboardingShell(
            step: step,
            index: (steps.firstIndex(of: step) ?? 0) + 1,
            total: steps.count - 1,
            onBack: goBack,
            onSkip: skip,
            onContinue: goNext,
            continueEnabled: canContinue
        ) {
            switch step {
            case .services:
                ServiceSelectionStep(monitor: monitor, gitHub: $gitHub)
            case .signIn:
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        Text(.Settings.settingsServicesSkipLogin)
                            .foregroundStyle(.secondary)
                        ForEach(monitor.enabledServices, id: \.provider) { owner in
                            ServiceSignInStep(monitor: owner)
                        }
                    }
                }
            case .sources:
                BoardSourcesStep(monitor: monitor, draft: $sources)
            case .notifications:
                NotificationsStep(monitor: monitor)
            case .launchAtLogin:
                LaunchAtLoginStep(monitor: monitor)
            case .crashReporting:
                CrashReportingExplanation()
            case .automation:
                AutomationPackageStep(
                    monitor: monitor, enabled: $automationEnabled, assistant: $assistant,
                    openCodeModel: $openCodeModel, selection: $automationChoice
                )
            case .commentAuthorship:
                CommentAuthorshipStep()
            case .done:
                OnboardingDoneStep(needsConnection: monitor.needsServiceSetup)
            }
        }
        .frame(width: 590, height: 515)
        .onAppear { monitor.refreshRuntimeAssistantAvailability() }
        .onChange(of: monitor.settings.gitHubHost) { _, host in gitHub = GitHubHostSelection(savedHost: host) }
        .onChange(of: monitor.enabledServices.isEmpty) { _, empty in
            if empty, step == .signIn || step == .sources { step = .services }
        }
        .onChange(of: monitor.enabledServices.allSatisfy(\.signedIn)) { _, signedIn in
            if !signedIn {
                skippedLogin = false
                if step == .sources { step = .signIn }
            }
        }
        .sheet(item: $assistantSetup) { candidate in
            AssistantSetupView(assistant: candidate, onReady: advance)
        }
    }

    private var canContinue: Bool {
        switch step {
        case .services: Self.canContinueSetup(monitor: monitor, hostname: gitHub.hostname)
        case .signIn: !monitor.enabledServices.isEmpty && monitor.enabledServices.allSatisfy(\.signedIn)
        case .sources: sources.hasSelection(in: monitor)
        case .automation:
            monitor.settings.automation.packageDecision != .undecided || !automationEnabled
                || (assistant.map(monitor.availableAssistants.contains) == true
                    && (assistant != .opencode || OpenCodeCLI.validModel(openCodeModel)))
        case .notifications, .launchAtLogin, .crashReporting, .commentAuthorship, .done: true
        }
    }

    static func canContinueSetup(monitor: TodoMonitorService, hostname: String?) -> Bool {
        let sessions = monitor.enabledServices
        guard !sessions.isEmpty, sessions.allSatisfy({ $0.glab.executableURL != nil }) else { return false }
        let settings = monitor.settings
        guard settings.gitHubEnabled else { return true }
        return hostname.flatMap(settings.validGitHubHost) == settings.gitHubHost
    }

    private func goBack() {
        guard let index = steps.firstIndex(of: step), index > 0 else { return }
        let previous = steps[index - 1]
        if previous == .sources {
            step = Self.afterLogin(in: monitor, goingBack: true)
        } else {
            step = previous == .signIn && monitor.enabledServices.isEmpty ? .services : previous
        }
    }

    static func afterLogin(in monitor: TodoMonitorService, goingBack: Bool = false) -> Step {
        let services = monitor.enabledServices
        guard !services.isEmpty else { return goingBack ? .services : .notifications }
        return services.allSatisfy(\.signedIn) ? .sources : .signIn
    }

    private func advance() {
        guard let index = steps.firstIndex(of: step), index + 1 < steps.count else { return }
        step = steps[index + 1]
    }

    private func skip() {
        if step == .services || step == .signIn {
            if monitor.settings.onboardingCompleted {
                step = .notifications
                return
            }
            monitor.connections?.skipSetup(keepAuthenticated: step == .signIn)
            step = Self.afterLogin(in: monitor)
            return
        }
        if step == .crashReporting { crashReporting.setEnabled(false) }
        advance()
    }

    private func goNext() {
        guard canContinue else { return }
        switch step {
        case .done:
            finish()
        case .services:
            // Connecting an already authenticated CLI can finish on the first screen.
            let next = Self.afterLogin(in: monitor)
            skippedLogin = next == .sources
            step = next
        case .sources:
            if sources.apply(to: monitor) { advance() }
        case .crashReporting:
            crashReporting.setEnabled(true)
            advance()
        case .automation where monitor.settings.automation.packageDecision == .undecided && automationEnabled:
            assistantSetup = assistant
        default:
            advance()
        }
    }

    private func finish() {
        var updated = monitor.settings.automation
        updated.completeOnboardingAutomation(with: automationEnabled ? automationChoice : nil, assistant: assistant)
        if updated.selectedAssistant == .opencode { updated.openCodeModel = openCodeModel }
        monitor.settings.automation = updated
        monitor.settings.onboardingCompleted = true
        monitor.applySettings()
        monitor.boardServices.forEach { $0.start() }
        dismissWindow(id: "onboarding")
    }
}
