import AppKit
import MergeTetherRemote

@MainActor
func confirmMRAction(_ action: MRActionCTA, title: LocalizedStringResource, variant: String? = nil,
                     detail: String? = nil, monitor: TodoMonitorService? = nil) -> Bool {
    if action.requiresCodingAssistant, let monitor, !requireCodingAssistant(monitor) { return false }
    return confirmMRAction(id: action.confirmationID(variant: variant), title: title,
        message: action.confirmationMessage(detail: detail))
}

@MainActor
func confirmCommentReview(_ item: MergeRequestAttentionMonitor.Item) -> Bool {
    confirmMRAction(.finishCommentReview, title: item.commentReviewTitle,
        variant: item.manualReplies == nil ? nil : "manual-replies", detail: item.commentReviewConfirmation)
}

@MainActor
func requireCodingAssistant(_ monitor: TodoMonitorService, for provider: AutomationAssistant? = nil) -> Bool {
    let selected = monitor.settings.automation.selectedAssistant
    if selected != nil, let assistant = provider ?? selected, monitor.availableAssistants.contains(assistant) { return true }
    presentCodingAssistantSetup()
    return false
}

@MainActor
func presentCodingAssistantSetup() {
    let alert = NSAlert()
    alert.messageText = String(localized: .Settings.settingsAssistantRequiredTitle)
    alert.informativeText = String(localized: .Settings.settingsAssistantRequiredBody)
    alert.addButton(withTitle: String(localized: .Settings.settingsAssistantSetupAction))
    alert.addButton(withTitle: String(localized: .Settings.settingsAssistantSetupCancel)).keyEquivalent = "\u{1b}"
    if alert.runModal() == .alertFirstButtonReturn { SettingsNavigation.shared.showCodingAgent() }
}

@MainActor
func hideBoardMergeRequest(_ item: MergeRequestAttentionMonitor.Item, monitor: TodoMonitorService) {
    let active = monitor.hasWorkInterruptedByHide(item)
    if active {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: .Board.boardHideActiveTitle)
        alert.informativeText = String(localized: .Board.boardHideActiveExplanation)
        let hide = alert.addButton(withTitle: String(localized: .Board.boardHideActiveAction))
        hide.hasDestructiveAction = true
        hide.keyEquivalent = ""
        alert.addButton(withTitle: String(localized: .Menu.menuScopeCancel)).keyEquivalent = "\r"
        let revision = monitor.glab.accountRevision
        guard alert.runModal() == .alertFirstButtonReturn, monitor.glab.accountRevision == revision else { return }
    }
    monitor.hideBoardMergeRequest(item, confirmedInterruption: active)
}

@MainActor
func confirmMRAction(id: String, title: LocalizedStringResource, button: LocalizedStringResource? = nil,
                     message: String) -> Bool {
    let preferences = MRActionConfirmationPreferences()
    guard preferences.requiresConfirmation(for: id) else { return true }

    let alert = NSAlert()
    alert.messageText = String(localized: title)
    alert.informativeText = message
    let accept = alert.addButton(withTitle: String(localized: button ?? title))
    let cancel = alert.addButton(withTitle: String(localized: .Menu.menuScopeCancel))
    accept.keyEquivalent = ""
    cancel.keyEquivalent = "\r"
    alert.showsSuppressionButton = true
    alert.suppressionButton?.title = String(localized: .CommandCenter.commandCenterAutomationConfirmDontAskAgain)
    guard alert.runModal() == .alertFirstButtonReturn else { return false }

    preferences.accept(id, remember: alert.suppressionButton?.state == .on)
    return true
}

@MainActor
func confirmDraftPublication(title: LocalizedStringResource, publishesAll: Bool, workers: Set<UUID>, board: Bool = false) -> Bool {
    let confirmation = DraftPublicationConfirmation(workers: workers)
    if confirmation.required {
        // This consent applies once, even if ordinary publication prompts were suppressed.
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: confirmation.title)
        alert.informativeText = String(localized: confirmation.message)
        alert.addButton(withTitle: String(localized: confirmation.accept)).keyEquivalent = ""
        alert.addButton(withTitle: String(localized: .Menu.menuScopeCancel)).keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }
    if board {
        return confirmMRAction(.publishComments, title: title, detail: String(localized: .Menu.menuConfirmPublishHelp))
    }
    return !publishesAll || confirmMRAction(.publishComments, title: title, variant: "selected",
        detail: String(localized: .CommentReview.commentReviewPublishSelectedHelp))
}
