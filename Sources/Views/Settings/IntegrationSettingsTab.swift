import SwiftUI

struct IntegrationSettingsTab: View {
    let monitor: TodoMonitorService
    @State private var hostname: String

    init(monitor: TodoMonitorService) {
        self.monitor = monitor
        _hostname = State(initialValue: monitor.settings.gitHubHost)
    }

    var body: some View {
        Form {
            Section {
                Text(.Settings.settingsServicesAutomation)
                    .font(.callout).foregroundStyle(.secondary)
            }
            ForEach(monitor.connections?.all ?? [monitor], id: \.provider) { owner in
                Section {
                    CodeHostConfiguration(monitor: owner, hostname: $hostname)
                } header: {
                    Text(verbatim: owner.provider.name)
                } footer: {
                    Text(owner.provider == .gitHub ? .Settings.settingsServicesHostHint : .Settings.settingsIntegrationFooter)
                }
            }

            Section {
                Picker(selection: Binding(
                    get: { monitor.settings.refreshInterval },
                    set: { interval in
                        monitor.settings.refreshInterval = interval
                        monitor.settings.save()
                        monitor.enabledServices.forEach { $0.restartTimer() }
                    }
                )) {
                    ForEach(RefreshInterval.allCases) { interval in
                        Text(interval.displayLabel).tag(interval)
                    }
                } label: { Text(.Settings.settingsGeneralRefreshPicker) }
            } header: { Text(.Settings.settingsGeneralRefreshSection) }
        }
        .formStyle(.grouped)
        .onChange(of: monitor.settings.gitHubHost) { _, host in hostname = host }
    }
}

/// A host change is explicit. Never authenticate a hostname while the user is still editing it.
struct CodeHostConfiguration: View {
    let monitor: TodoMonitorService
    @Binding var hostname: String
    var installOnly = false
    @State private var checking = false

    private var service: CodeHost { monitor.provider }
    private var enabled: Bool { monitor.settings.isEnabled(service) }
    private var normalized: String? { CodeHost.gitHubHostname(hostname) }
    private var invalid: Bool {
        guard service == .gitHub else { return false }
        return normalized == nil || (monitor.settings.gitLabEnabled && normalized == monitor.settings.resolvedHost?.lowercased())
    }

    var body: some View {
        if let connections = monitor.connections {
            Toggle(isOn: Binding(get: { enabled }, set: { connect in
                change {
                    await connections.setEnabled(connect, for: service,
                        hostname: service == .gitHub && connect ? normalized : nil)
                }
            })) {
                Text(.Settings.settingsServicesConnect(service.name))
            }
            .disabled(checking || (!enabled && invalid))
            .accessibilityIdentifier("service.connect.\(service.rawValue)")
            if service == .gitHub {
                HStack {
                    TextField(text: $hostname) { Text(.Settings.settingsServicesHost) }
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                        .disabled(checking)
                    if enabled && normalized != monitor.settings.gitHubHost {
                        Button(.Settings.settingsServicesSwitch) {
                            change { await connections.setEnabled(true, for: .gitHub, hostname: normalized) }
                        }.disabled(invalid || checking)
                    }
                }
                if invalid { Text(.Settings.settingsServicesInvalid).font(.caption).foregroundStyle(.orange) }
            }
        }

        if enabled {
            LabeledContent {
                if let path = monitor.glab.executableURL?.path {
                    Text(verbatim: path).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                } else {
                    Text(.Settings.settingsServicesMissing(service.executable)).foregroundStyle(.orange)
                }
            } label: { Text(.Settings.settingsServicesPath(service.executable)) }
            if monitor.glab.executableURL == nil {
                CommandBox(command: "brew install \(service.executable)")
                if let url = URL(string: service == .gitHub ? "https://cli.github.com/" : "https://gitlab.com/gitlab-org/cli/-/releases") {
                    Link(destination: url) { Text(.Settings.settingsServicesDownload(service.executable)) }
                }
            } else if !installOnly {
                if let host = monitor.glab.resolvedHost {
                    LabeledContent { Text(verbatim: host).textSelection(.enabled) }
                        label: { Text(.Settings.settingsIntegrationHostRow) }
                }
                LabeledContent { authentication } label: { Text(.Settings.settingsIntegrationAuthRow) }
                if monitor.glab.authStatus != .authenticated {
                    CommandBox(command: monitor.signInCommand)
                }
            }
            HStack {
                Button(.Settings.settingsIntegrationRecheck) {
                    change {
                        if let url = await OnboardingDetector.findExecutable(for: service), monitor.sessionEnabled {
                            monitor.glab.executableURL = url
                        }
                        if await monitor.recheckIntegration() == nil, monitor.settings.onboardingCompleted {
                            await monitor.refreshManually()
                        }
                    }
                }
                .disabled(checking)
                if checking { ProgressView().controlSize(.small) }
            }
        }
    }

    private func change(_ update: @escaping @MainActor () async -> Void) {
        let revision = monitor.connections?.setupRevision
        checking = true
        Task {
            defer { checking = false }
            guard monitor.connections?.setupRevision == revision else { return }
            await update()
        }
    }

    @ViewBuilder private var authentication: some View {
        switch monitor.glab.authStatus {
        case .authenticated:
            Text(.Settings.settingsIntegrationAuthAuthenticated(monitor.glab.currentUsername ?? ""))
        case .wrongDefaultHost(let hosts):
            Text(.Settings.settingsIntegrationAuthWrongHost(hosts.map(\.host).joined(separator: ", "))).foregroundStyle(.orange)
        case .notAuthenticated:
            Text(.Settings.settingsIntegrationAuthNotAuthenticated).foregroundStyle(.red)
        case .unknown:
            Text(.Settings.settingsIntegrationAuthUnverified).foregroundStyle(.secondary)
        }
    }
}

extension TodoMonitorService {
    var signInCommand: String {
        switch provider {
        case .gitLab: "glab auth login"
        case .gitHub: "gh auth login --hostname \(CodeHost.gitHubHostname(settings.gitHubHost) ?? "github.com")"
        }
    }
}
