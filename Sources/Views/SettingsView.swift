import AppKit
import Observation
import SwiftUI

@MainActor @Observable
final class SettingsNavigation {
    enum Tab: CaseIterable, Hashable {
        case general, codingAgent, automation, integration, mergeRequests, notifications

        var title: LocalizedStringResource {
            switch self {
            case .general: .Settings.settingsGeneralTab
            case .integration: .Settings.settingsIntegrationTab
            case .mergeRequests: .Settings.settingsMergeRequestsTab
            case .notifications: .Settings.settingsNotificationsTab
            case .codingAgent: .Settings.settingsCodingAgentTab
            case .automation: .Settings.settingsAutomationTab
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .integration: "link"
            case .mergeRequests: "arrow.triangle.pull"
            case .notifications: "bell"
            case .codingAgent: "sparkles"
            case .automation: "play.fill"
            }
        }
    }
    static let shared = SettingsNavigation()
    var selection: Tab = .general
    var agentPage: CodingAgentSettingsTab.Page = .settings
    @ObservationIgnored var openSettingsWindow: (() -> Void)?
    @ObservationIgnored private var onCodingAgentConfigured: (() -> Void)?

    func showCodingAgent(openSettings: (() -> Void)? = nil, onConfigured: (() -> Void)? = nil) {
        selection = .codingAgent
        agentPage = .settings
        onCodingAgentConfigured = onConfigured
        (openSettings ?? openSettingsWindow)?()
    }

    func codingAgentConfigured() {
        let resume = onCodingAgentConfigured
        onCodingAgentConfigured = nil
        resume?()
    }

    func showIntegration(openSettings: () -> Void) {
        selection = .integration
        openSettings()
    }

    func perform(_ action: MREffectivePolicyPresentation.SettingsAction, openSettings: () -> Void) {
        switch action {
        case .chooseAutomationSettings: selection = .automation
        case .chooseCodingAgent:
            selection = .codingAgent
            agentPage = .settings
        }
        openSettings()
    }
}

struct SettingsView: View {
    @Bindable var monitor: TodoMonitorService
    let updates: UpdateService
    let updater: AppUpdater
    let agentEditor: CodingAgentSettingsEditor
    @State private var editor: SettingsPolicyEditor
    @State private var lookupService: CodeHost?
    @Bindable private var navigation = SettingsNavigation.shared

    init(monitor: TodoMonitorService, updates: UpdateService, updater: AppUpdater, agentEditor: CodingAgentSettingsEditor) {
        self.monitor = monitor
        self.updates = updates
        self.updater = updater
        self.agentEditor = agentEditor
        _editor = State(initialValue: SettingsPolicyEditor(settings: monitor.settings))
    }

    var body: some View {
        TabView(selection: $navigation.selection) {
            ForEach(SettingsNavigation.Tab.allCases, id: \.self) { tab in
                VStack(spacing: 0) { page(tab) }
                    .tabItem { Label { Text(tab.title) } icon: { tabIcon(tab) } }
                    .tag(tab)
            }
        }
        .disclosureGroupStyle(SettingsDisclosureStyle())
        .frame(minWidth: 680, idealWidth: 760, minHeight: 560, idealHeight: 680)
        .background(SettingsWindowCloseObserver {
            if !agentEditor.apply(monitor: monitor) {
                navigation.selection = .codingAgent
                navigation.agentPage = .settings
            }
        })
        .onChange(of: monitor.settings.automation.scope) { editor.updateScope(from: monitor.settings) }
        .onChange(of: monitor.settings.acceptedAutomation.codingAgentPreferences, initial: true) {
            agentEditor.update(from: monitor.settings)
            editor.updateAgentPreferences(from: monitor.settings)
        }
    }

    private func tabIcon(_ tab: SettingsNavigation.Tab) -> Image {
        guard tab == .codingAgent, let asset = monitor.settings.automation.selectedAssistant?.glyph.assetName,
              let glyph = NSImage(named: .init(asset)) else {
            return Image(systemName: tab.symbol)
        }
        // The native toolbar scales custom images to its icon slot.
        let image = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { bounds in
            glyph.draw(in: bounds.insetBy(dx: 6, dy: 6))
            return true
        }
        image.isTemplate = true
        return Image(nsImage: image)
    }

    @ViewBuilder
    private func page(_ tab: SettingsNavigation.Tab) -> some View {
        let owner = monitor.enabledServices.first { $0.provider == lookupService } ?? monitor.enabledServices.first ?? monitor
        if monitor.enabledServices.count > 1, [.mergeRequests, .codingAgent, .automation].contains(tab) {
            HStack {
                Picker(selection: Binding(get: { owner.provider }, set: { lookupService = $0 })) {
                    ForEach(monitor.enabledServices, id: \.provider) { service in
                        Text(verbatim: service.provider.name).tag(service.provider)
                    }
                } label: { Text(.Settings.settingsServicesLookup) }
                .pickerStyle(.segmented).fixedSize()
                .help(Text(.Settings.settingsServicesLookupHint))
                Spacer()
            }.padding(.horizontal, 22).padding(.top, 12)
        }
        switch tab {
        case .general: GeneralSettingsTab(monitor: monitor, updates: updates, updater: updater)
        case .integration: IntegrationSettingsTab(monitor: monitor)
        case .mergeRequests: MergeRequestSettingsTab(monitor: owner)
        case .notifications: NotificationsSettingsTab(monitor: monitor)
        case .codingAgent: CodingAgentSettingsTab(monitor: owner, editor: agentEditor, page: $navigation.agentPage)
        case .automation: AutomationSettingsTab(monitor: owner, editor: editor)
        }
    }
}

struct SettingsDisclosureStyle<Trailing: View>: DisclosureGroupStyle {
    @ViewBuilder var trailing: () -> Trailing

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                MRDetailDisclosureButton(isExpanded: configuration.$isExpanded) {
                    configuration.label.padding(.vertical, 4)
                }
                trailing()
            }
            if configuration.isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    configuration.content
                }
            }
        }
    }
}

extension SettingsDisclosureStyle where Trailing == EmptyView {
    init() { self.init { EmptyView() } }
}

struct SettingsWindowCloseObserver: NSViewRepresentable {
    let onClose: () -> Void

    func makeNSView(context: Context) -> ObserverView { ObserverView() }
    func updateNSView(_ view: ObserverView, context: Context) { view.onClose = onClose }

    final class ObserverView: NSView {
        var onClose: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            center.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
        }

        @objc private func windowWillClose(_ notification: Notification) {
            // End editing so a timeout entered in a focused field is included in the save.
            (notification.object as? NSWindow)?.makeFirstResponder(nil)
            onClose?()
        }
    }
}
