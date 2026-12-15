import SwiftUI

struct ServiceSignInStep: View {
    let monitor: TodoMonitorService

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(.Settings.settingsServicesAuth(monitor.provider.executable))
                .font(.title3.weight(.semibold))
            if monitor.glab.executableURL == nil && !monitor.isCheckingConnection {
                Text(.Settings.settingsServicesMissing(monitor.provider.executable)).foregroundStyle(.orange)
                CommandBox(command: "brew install \(monitor.provider.executable)")
            }
            ServiceAuthentication(monitor: monitor, layout: .signIn)
        }
    }
}

/// Both setup steps and Settings share the same login and re-check actions.
struct ServiceAuthentication: View {
    enum Layout { case selection, signIn, settings }

    let monitor: TodoMonitorService
    let layout: Layout

    @State private var opening = false
    @State private var failedLogin: CodeHostLogin?

    private var login: CodeHostLogin? { monitor.pendingLoginCommand }

    var body: some View {
        if layout == .selection {
            HStack {
                status
                Spacer()
                actions
            }
        } else {
            if monitor.glab.executableURL != nil, let host = monitor.glab.resolvedHost,
               layout == .signIn || monitor.provider == .gitLab {
                LabeledContent { Text(verbatim: host).textSelection(.enabled) }
                    label: { Text(.Settings.settingsIntegrationHostRow) }
            }
            status
            actions
        }
        if let login, !monitor.isCheckingConnection {
            if failedLogin == login {
                Text(.Settings.settingsServicesLoginFailed).font(.callout).foregroundStyle(.orange)
            } else if layout != .selection {
                Text(.Settings.settingsServicesLoginHelp(monitor.provider.name, monitor.provider.executable))
                    .font(.callout).foregroundStyle(.secondary)
            }
            if layout != .selection || failedLogin == login {
                CommandBox(command: login.command)
            }
        }
    }

    @ViewBuilder private var status: some View {
        if monitor.glab.executableURL != nil && (!monitor.isCheckingConnection || monitor.signedIn) {
            authentication
        }
    }

    private var actions: some View {
        HStack {
            if let login {
                Button {
                    open(login)
                } label: {
                    Label(.Settings.settingsServicesLoginTerminal, systemImage: "terminal")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("service.login.\(monitor.provider.rawValue)")
            }
            Button(.Settings.settingsIntegrationRecheck) {
                Task { await monitor.checkConnection() }
            }
            .accessibilityIdentifier("service.recheck.\(monitor.provider.rawValue)")
            if monitor.isCheckingConnection || opening {
                ProgressView().controlSize(.small)
            }
        }
        .disabled(monitor.isCheckingConnection || opening)
    }

    private func open(_ command: CodeHostLogin) {
        opening = true
        failedLogin = nil
        Task {
            defer { opening = false }
            guard login == command, !monitor.isCheckingConnection else { return }
            do { try await command.openInTerminal() }
            catch { failedLogin = command }
        }
    }

    @ViewBuilder private var authentication: some View {
        switch monitor.glab.authStatus {
        case .authenticated:
            Label {
                Text(.Settings.settingsIntegrationAuthAuthenticated(monitor.glab.currentUsername ?? ""))
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        case .notAuthenticated:
            Label {
                Text(.Settings.settingsIntegrationAuthNotAuthenticated)
            } icon: {
                Image(systemName: "person.crop.circle.badge.exclamationmark").foregroundStyle(.orange)
            }
        case .unknown:
            Text(.Settings.settingsIntegrationAuthUnverified).foregroundStyle(.secondary)
        case .wrongDefaultHost(let hosts):
            Text(.Settings.settingsIntegrationAuthWrongHost(hosts.map(\.host).joined(separator: ", ")))
                .foregroundStyle(.orange)
            if layout != .selection, let primary = hosts.first {
                Text(.Onboarding.onboardingAuthWrongHostInstruction).foregroundStyle(.secondary)
                CommandBox(command: "glab config set host \(primary.host) --global")
            }
        }
    }
}
