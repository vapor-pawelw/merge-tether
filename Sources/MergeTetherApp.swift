import OSLog
import SwiftUI

@main
enum MergeTetherMain {
    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments == ["--review-mcp"] {
            ReviewToolClient.serve()
            return
        }
        if arguments.first == "--review-cli" {
            var command = Array(arguments.dropFirst())
            if command == ["provider", "save"] {
                var input = Data()
                do {
                    while let chunk = try FileHandle.standardInput.read(upToCount: 24_577 - input.count), !chunk.isEmpty {
                        input.append(chunk)
                        guard input.count <= 24_576 else { exit(1) }
                    }
                } catch { exit(1) }
                guard let json = String(data: input, encoding: .utf8) else { exit(1) }
                command.append(json)
            }
            let reply = ReviewToolClient.call(command)
            let stream = reply.failed ? FileHandle.standardError : .standardOutput
            stream.write(Data((reply.text + "\n").utf8))
            exit(reply.failed ? 1 : 0)
        }
        if ApplicationLaunchMode.resolve(environment: ProcessInfo.processInfo.environment) == .testHost {
            let application = NSApplication.shared
            let delegate = MergeTetherTestHostDelegate()
            application.delegate = delegate
            application.setActivationPolicy(.prohibited)
            // NSApplicationMain would load Tuist's default Main storyboard;
            // this host needs only launch notifications and the XCTest event loop.
            withExtendedLifetime(delegate) { application.run() }
            return
        }
        do {
            guard let lock = try SingleInstanceLock.acquire() else { return }
            withExtendedLifetime(lock) {
                CrashReporting.shared.startIfAllowed()
                do { try InstallationStorage.current.moveAutomationEvidence() }
                catch {
                    Log.monitor.error("Cannot move automation evidence: \(error.localizedDescription, privacy: .private)")
                    let alert = NSAlert(error: error)
                    alert.messageText = String(localized: .AutomationRuntime.runtimeEvidenceMigrationFailed)
                    NSApplication.shared.activate()
                    alert.runModal()
                    return
                }
                MergeTetherApp.main()
            }
        } catch {
            Log.monitor.error("Cannot acquire MergeTether instance lock: \(error.localizedDescription, privacy: .private)")
        }
    }
}

@MainActor
private final class MergeTetherTestHostDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }
}

@MainActor
final class MergeTetherAppDelegate: NSObject, NSApplicationDelegate {
    let connections = CodeHostConnections()
    var monitor: TodoMonitorService { connections.primary }
    let agentQuestion = AgentQuestionConversation()
    let avatarCache = AvatarCache()
    let updates = UpdateService()
    let updater = AppUpdater()
    lazy var remote = RemoteHostController(monitor: monitor)
    lazy var codingAgentEditor = CodingAgentSettingsEditor(settings: connections.settings)
    private var terminating = false
    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = remote
        NSApplication.shared.setActivationPolicy(.regular)
        // The Dock can retain an earlier build's tile after an in-place update.
        if let values = try? Bundle.main.bundleURL.resourceValues(forKeys: [.customIconKey]),
           let icon = Self.dockIcon(in: .main, customIcon: values.customIcon) {
            NSApplication.shared.applicationIconImage = icon
        }
        monitor.notifications.onOpenMainWindow = { MainWindowPresentation.show() }
        updater.start { [weak self] in self?.connections.hasActiveWorkForUpdate ?? false }
    }

    static func dockIcon(in bundle: Bundle, customIcon: NSImage?) -> NSImage? {
        // Leave any icon the user chose in Finder under macOS control.
        guard customIcon == nil, let url = bundle.url(forResource: "AppIcon", withExtension: "icns") else { return nil }
        return NSImage(contentsOf: url)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !terminating else { return }
        Task { await connections.recheckAccessOnActivation() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating else { return .terminateLater }
        terminating = true
        if updater.presentation.phase == .restarting, connections.hasActiveWorkForUpdate {
            Task { @MainActor in
                // Sparkle requests termination asynchronously. Let work admitted in the meantime finish as well.
                while connections.hasActiveWorkForUpdate { try? await Task.sleep(for: .seconds(1)) }
                finishTermination(sender)
            }
        } else {
            finishTermination(sender)
        }
        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication) {
        let question = agentQuestion.prepareForTermination()
        let draftRegenerations = connections.all.compactMap { $0.draftRegeneration.prepareForTermination() }
        connections.all.forEach { $0.prepareForTermination() }
        Task { @MainActor in
            await AssistantAutomationRunner.waitForTermination()
            for task in draftRegenerations { await task.value }
            await question?.value
            sender.reply(toApplicationShouldTerminate: true)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowPresentation.show()
        return false
    }
}

struct MergeTetherApp: App {
    @NSApplicationDelegateAdaptor(MergeTetherAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window(String(localized: .CommandCenter.commandCenterTitle), id: "main") {
            CommandCenterView(monitor: appDelegate.monitor, updates: appDelegate.updates, updater: appDelegate.updater,
                              agentQuestion: appDelegate.agentQuestion)
                .environment(\.avatarCache, appDelegate.avatarCache)
                .environment(\.codingProviderGlyph, appDelegate.monitor.settings.automation.selectedAssistant?.glyph)
                .background(MainWindowFrameReader())
        }
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        .commands {
            #if DEBUG || MERGETETHER_BUILD_TIME
            CommandGroup(replacing: .appInfo) {
                Button(.AppBuildInformation.appBuildInformationAbout) { showAboutPanel() }
            }
            #endif
            CommandGroup(after: .appInfo) {
                if appDelegate.updater.isEnabled {
                    CheckForAppUpdatesButton(updater: appDelegate.updater)
                }
                if appDelegate.updates.allowsWhatsNew {
                    WhatsNewButton(updates: appDelegate.updates)
                }
            }
            CommandGroup(replacing: .newItem) {
                OpenMainWindowButton()
            }
        }

        MenuBarExtra {
            MenuBarStatusMenu(monitor: appDelegate.monitor, updater: appDelegate.updater)
                .environment(\.codingProviderGlyph, appDelegate.monitor.settings.automation.selectedAssistant?.glyph)
        } label: {
            MenuBarStatusLabel(monitor: appDelegate.monitor)
        }
        .menuBarExtraStyle(.menu)

        Window(Text(.Remote.remoteMacPairPhone), id: "remote-access") {
            RemoteAccessView(remote: appDelegate.remote)
        }
        .windowResizability(.contentSize)

        Window(String(localized: .CommandCenter.commandCenterAutomationActivity), id: "automation-activity") {
            let monitor = appDelegate.monitor
            let entries = monitor.visibleServices.flatMap { $0.authoredMergeRequests.workflow.entries }
                .sorted { $0.createdAt > $1.createdAt }
            VSplitView {
                AssistantJobHistoryView(monitor: monitor).frame(minHeight: 250)
                MergeWorkflowActivityView(entries: entries, onHandoff: { id in
                    guard let entry = entries.first(where: { $0.id == id }),
                          let owner = monitor.session(for: entry.event.mergeRequest.webURL),
                          requireCodingAssistant(owner) else { return }
                    owner.authoredMergeRequests.workflow.confirmPipelineHandoff(id)
                })
                    .frame(minHeight: 180)
            }
            .frame(minWidth: 540)
        }
        .defaultSize(width: 780, height: 680)
        .windowResizability(.contentMinSize)

        Settings {
            SettingsView(monitor: appDelegate.monitor, updates: appDelegate.updates, updater: appDelegate.updater,
                         agentEditor: appDelegate.codingAgentEditor)
                .environment(CrashReporting.shared)
                .environment(\.codingProviderGlyph, appDelegate.monitor.settings.automation.selectedAssistant?.glyph)
        }
        .windowResizability(.contentMinSize)

        Window(String(localized: .Onboarding.onboardingWindowTitle), id: "onboarding") {
            OnboardingView(monitor: appDelegate.monitor, crashReporting: .shared)
        }
        .windowResizability(.contentSize)

        Window(String(localized: .Menu.whatsNewTitle), id: "whats-new") {
            WhatsNewView(updates: appDelegate.updates)
        }
        .windowResizability(.contentSize)
        .commandsRemoved()
    }

    #if DEBUG || MERGETETHER_BUILD_TIME
    private func showAboutPanel() {
        guard let builtAt = AppBuildInformation.builtAt else {
            NSApplication.shared.orderFrontStandardAboutPanel(nil)
            return
        }
        let title = String(localized: .AppBuildInformation.appBuildInformationBuiltAt)
        let date = builtAt.formatted(AppBuildInformation.dateFormat)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let credits = NSAttributedString(string: title + "\n" + date, attributes: [.paragraphStyle: style])
        NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
    #endif
}

private struct WhatsNewButton: View {
    let updates: UpdateService
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button {
            updates.loadWhatsNew()
            openWindow(id: "whats-new")
        } label: { Text(.Menu.whatsNewTitle) }
    }
}

private struct OpenMainWindowButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button { openWindow(id: "main") } label: { Text(.CommandCenter.commandCenterTitle) }
            .keyboardShortcut("0", modifiers: .command)
    }
}
