import AppKit
import SwiftUI

struct AssistantContextMenu: View {
    let context: AssistantLaunchContext
    let settings: SettingsManager
    @State private var isOpening = false

    init(context: AssistantLaunchContext, settings: SettingsManager) {
        self.context = context
        self.settings = settings
    }

    init(mergeRequestURL: URL, settings: SettingsManager) {
        self.init(context: .init(url: mergeRequestURL), settings: settings)
    }

    var body: some View {
        Group {
            if #available(macOS 15, *) {
                defaultAction.modifierKeyAlternate(.option) { chooseAction }
            } else {
                defaultAction
            }
        }
        .disabled(isOpening)
        .help(Text(.AssistantContext.assistantContextHelp))
    }

    private var defaultAction: some View {
        Button {
            start(choosingDestination: NSEvent.modifierFlags.contains(.option))
        } label: {
            Label {
                Text(.AssistantContext.assistantContextStartIn(String(localized: settings.conversationDestination.label)))
            } icon: { Image(systemName: "bubble.left.and.bubble.right") }
        }
    }

    private var chooseAction: some View {
        Button {
            start(choosingDestination: true)
        } label: {
            Label { Text(.AssistantContext.assistantContextOpen) } icon: { Image(systemName: "bubble.left.and.bubble.right") }
        }
    }

    private func start(choosingDestination: Bool) {
        isOpening = true
        Task {
            defer { isOpening = false }
            await AssistantConversationPresenter.start(context, settings: settings, choosingDestination: choosingDestination)
        }
    }
}

@MainActor
enum AssistantConversationPresenter {
    static func start(_ context: AssistantLaunchContext, settings: SettingsManager, choosingDestination: Bool) async {
        let destinations = AssistantContextLauncher.availableDestinations()
        let preferred = settings.conversationDestination
        let selected = choosingDestination || !destinations.contains(preferred)
            ? chooseDestination(context, preferred: preferred, available: destinations)
            : preferred
        guard let destination = selected else { return }
        do {
            var message = ""
            if destination.isCLI {
                guard let input = terminalMessage(context) else { return }
                message = input
            }
            try await AssistantContextLauncher.open(destination, context: context,
                workspace: settings.automation.assistantWorkspace, message: message)
        } catch {
            let alert = NSAlert()
            alert.messageText = String(localized: .AssistantContext.assistantContextFailed)
            alert.addButton(withTitle: String(localized: .AssistantContext.assistantContextOk))
            _ = present(alert)
        }
    }

    private static func chooseDestination(_ context: AssistantLaunchContext, preferred: AssistantContextLauncher.Destination,
                                          available: [AssistantContextLauncher.Destination]) -> AssistantContextLauncher.Destination? {
        let alert = NSAlert()
        alert.messageText = String(localized: .AssistantContext.assistantContextOpen)
        alert.informativeText = String(localized: available.isEmpty
            ? .AssistantContext.assistantContextNone : .AssistantContext.assistantContextChooseHelp)
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 280, height: 28), pullsDown: false)
        picker.addItems(withTitles: available.map { String(localized: $0.label) })
        if let index = available.firstIndex(of: preferred) { picker.selectItem(at: index) }
        alert.accessoryView = available.isEmpty ? nil : picker
        alert.addButton(withTitle: String(localized: .AssistantContext.assistantContextChooseOpen)).isEnabled = !available.isEmpty
        alert.addButton(withTitle: String(localized: .AssistantContext.assistantContextCancel))
        alert.addButton(withTitle: String(localized: context.initialMessage == nil
            ? .AssistantContext.assistantContextCopy : .AssistantContext.assistantContextCopyPrompt))
        let response = present(alert)
        if response == .alertFirstButtonReturn, available.indices.contains(picker.indexOfSelectedItem) {
            return available[picker.indexOfSelectedItem]
        }
        if response == .alertThirdButtonReturn { AssistantAutomationRunner.copyPrompt(context.conversationText) }
        return nil
    }

    private static func terminalMessage(_ context: AssistantLaunchContext) -> String? {
        let alert = NSAlert()
        alert.messageText = String(localized: .AssistantContext.assistantContextMessageTitle)
        alert.informativeText = String(localized: .AssistantContext.assistantContextMessageHelp)
            + "\n\n" + context.url.absoluteString
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 360, height: 120)
        guard let input = scroll.documentView as? NSTextView else { return nil }
        input.isRichText = false
        input.font = .systemFont(ofSize: NSFont.systemFontSize)
        input.isAutomaticQuoteSubstitutionEnabled = false
        input.isAutomaticDashSubstitutionEnabled = false
        input.string = context.initialMessage ?? ""
        scroll.documentView = input
        scroll.hasVerticalScroller = true
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = input
        alert.addButton(withTitle: String(localized: .AssistantContext.assistantContextChooseOpen))
        alert.addButton(withTitle: String(localized: .AssistantContext.assistantContextCancel))
        guard present(alert) == .alertFirstButtonReturn,
              !input.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return input.string
    }

    private static func present(_ alert: NSAlert) -> NSApplication.ModalResponse {
        NSApp.activate()
        // Inbox popovers can close with the menu. An app-modal alert owns its window.
        return alert.runModal()
    }
}
