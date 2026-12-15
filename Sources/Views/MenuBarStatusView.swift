import AppKit
import SwiftUI

@MainActor
enum MainWindowPresentation {
    static var openWindow: (@MainActor @Sendable () -> Void)?

    static func show() {
        openWindow?()
        if let window = NSApplication.shared.windows.first(where: { $0.identifier?.rawValue == "main" }) {
            window.makeKeyAndOrderFront(nil)
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
}

private extension GitLabMenuBarStatus {
    func title(attention: Int) -> LocalizedStringResource {
        switch self {
        case .setup: .MenuBar.menuBarSetupRequired
        case .signedOut: .GitLabConnection.signInTitle
        case .hostConfiguration: .GitLabConnection.hostTitle
        case .syncing: .MenuBar.menuBarSyncing
        case .failed: .MenuBar.menuBarSyncFailed
        case .current: (attention > 0) ? .MenuBar.menuBarAttention(attention) : .MenuBar.menuBarClear
        }
    }
}

struct MenuBarStatusLabel: View {
    let monitor: TodoMonitorService
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let attention = monitor.enabledServices.reduce(0) { $0 + $1.userAttention.count }
        let health = monitor.connectedMenuStatus
        let status = health.title(attention: attention)
        Group {
            if health.hasWarning {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            } else {
                Image(nsImage: MenuBarLogo.image(needsAttention: (attention > 0)))
                    .renderingMode((attention > 0) ? .original : .template)
            }
        }
        .accessibilityLabel(Text(.MenuBar.menuBarTitle))
        .accessibilityValue(Text(status))
        .help(Text(status))
        .onAppear { MainWindowPresentation.openWindow = { openWindow(id: "main") } }
    }
}

struct MenuBarStatusMenu: View {
    let monitor: TodoMonitorService
    let updater: AppUpdater
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let attention = monitor.enabledServices.reduce(0) { $0 + $1.userAttention.count }
        let health = monitor.connectedMenuStatus
        Button {
            openWindow(id: "main")
            NSApplication.shared.activate(ignoringOtherApps: true)
        } label: { Text(.MenuBar.menuBarOpen) }
        Divider()
        Text(health.title(attention: attention))
        if health != .current && (attention > 0) {
            Text(.MenuBar.menuBarAttention(attention))
        }
        switch health {
        case .setup, .signedOut:
            if monitor.settings.onboardingCompleted {
                Button(.GitLabConnection.integrationSettings) { SettingsNavigation.shared.showIntegration { openSettings() } }
            } else {
                setupButton(health)
            }
        case .hostConfiguration:
            Button { SettingsNavigation.shared.showIntegration { openSettings() } } label: {
                Text(.GitLabConnection.integrationSettings)
            }
        case .syncing, .failed, .current:
            Button { Task { await monitor.refreshConnectedServices() } } label: {
                Text(.CommandCenter.commandCenterRefresh)
            }
            .disabled(monitor.showsConnectedRefreshProgress)
        }
        SettingsLink { Text(.CommandCenter.commandCenterSettings) }
        if updater.isEnabled { CheckForAppUpdatesButton(updater: updater) }
        Divider()
        Button { NSApplication.shared.terminate(nil) } label: { Text(.MenuBar.menuBarQuit) }
    }

    private func setupButton(_ health: GitLabMenuBarStatus) -> some View {
            Button {
                openWindow(id: "onboarding")
                NSApplication.shared.activate(ignoringOtherApps: true)
            } label: {
                Text(health == .setup ? .GitLabConnection.setup : .GitLabConnection.signIn)
            }
    }
}
