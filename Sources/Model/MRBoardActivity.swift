import Foundation

enum MRBoardGrouping: String, Codable, CaseIterable {
    case withoutAutomation, drafts

    func effective(for automation: AutomationSettings) -> Self {
        automation.hasEnabledAutomation ? self : .drafts
    }
}

/// Visual grouping only; action admission still requires current GitLab evidence.
struct MRBoardActivity: Hashable {
    enum Group: Int, Codable, Sendable {
        case finished, regular, inactive, drafts

        var isInLowerSection: Bool { self == .inactive || self == .drafts }
    }
    let grouping: MRBoardGrouping
    let group: Group
    var isMuted: Bool { group.isInLowerSection }

    init(automation: AutomationSettings, target: MRAutomationScope.Target?, isDraft: Bool, isFinished: Bool = false,
         grouping: MRBoardGrouping = .withoutAutomation) {
        self.grouping = grouping.effective(for: automation)
        if isFinished { group = .finished }
        else if self.grouping == .drafts { group = isDraft ? .drafts : .regular }
        else if let target, !automation.scope.resolve(target, isDraft: isDraft).active { group = .inactive }
        else { group = .regular }
    }
}
