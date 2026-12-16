import Foundation
import MergeTetherRemote

/// Resolves the same account-scoped MR that the Mac board presents.
@MainActor struct RemoteCardActionContext {
    let target: MRAutomationScope.Target
    let url: URL
    let item: MergeRequestAttentionMonitor.Item?
    private let request: GitLabMergeRequest?
    private let hiddenReview: HiddenReview?
    let isDraft: Bool
    let isFinished: Bool
    let isReviewed: Bool
    let isOwn: Bool
    let monitor: TodoMonitorService

    init?(card: RemoteCard, board: MergeRequestBoardSnapshot, monitor: TodoMonitorService) {
        if card.id.hasPrefix("hidden-review:") || card.id.hasPrefix("hidden-own:") {
            let candidates = card.id.hasPrefix("hidden-own:") ? monitor.hiddenOwnMergeRequests : monitor.hiddenReviewAssignments
            guard let review = candidates.first(where: {
                card.id == RemoteBoardAdapter.hiddenAssignmentCardID($0) && card.url == $0.url
            }), let context = Self(hiddenReview: review, monitor: monitor) else { return nil }
            self = context
            return
        }
        let row = (board.own + board.reviewed + board.otherMergeRequests).first {
            card.id == "mr:\($0.id.projectID):\($0.id.iid)"
        }
        let proposal = board.proposals.first { card.id == RemoteBoardAdapter.boardOrderCardID($0.target) }
        guard let url = row?.displayURL ?? proposal?.url, card.url == url,
              let projectID = row?.id.projectID ?? proposal?.target.projectID,
              let iid = row?.id.iid ?? proposal?.target.iid,
              let target = monitor.scopeTarget(projectID: projectID, iid: iid, url: url) else { return nil }
        let request = row?.displayRequest ?? proposal?.item?.mergeRequest
        self.target = target
        self.url = url
        self.item = row?.item ?? proposal?.item
        self.request = request
        self.hiddenReview = nil
        self.isDraft = row?.isDraft ?? (request?.isDraft ?? false)
        self.isFinished = request.map { $0.state != .opened } ?? false
        self.isReviewed = board.reviewed.contains { $0.id.projectID == projectID && $0.id.iid == iid }
        self.isOwn = board.own.contains { $0.id.projectID == projectID && $0.id.iid == iid }
        self.monitor = monitor
    }

    init?(hiddenReview: HiddenReview, monitor: TodoMonitorService) {
        guard monitor.isCurrentHiddenReview(hiddenReview) else { return nil }
        let request = monitor.hiddenReviewDisplay(hiddenReview).request
        self.target = hiddenReview.target
        self.url = hiddenReview.url
        self.item = nil
        self.request = request
        self.hiddenReview = hiddenReview
        self.isDraft = request?.isDraft ?? false
        self.isFinished = request.map { !$0.isOpen } ?? false
        self.isOwn = hiddenReview.isOwnMergeRequest == true
        self.isReviewed = !self.isOwn
        self.monitor = monitor
    }

    private var pin: BoardCardPin? {
        .mergeRequest(host: target.host, username: target.username, projectID: target.projectID, iid: target.iid ?? 0)
    }

    // The paired phone presents the target and asks for confirmation before submitting an edit.
    private var editor: MRAutomationScopeEditor {
        .init(monitor: monitor, target: target, projectPath: url.gitLabProjectPath, isDraft: isDraft, confirm: { _ in true })
    }

    func project(_ card: inout RemoteCard, includesOwnHide: Bool = false) {
        if card.id.hasPrefix("mr:"), let item, let contextTarget = monitor.agentContextTarget(for: item) {
            card.hasAgentContext = monitor.settings.agentContextText(for: contextTarget) != nil
        }
        if hiddenReview == nil {
            card.pinned = pin.map { monitor.settings.boardPins.contains($0) }
            if !isFinished, editor.isAvailable { card.automation = automation(editor) }
            if let item = removableItem(includesOwnHide: includesOwnHide) {
                card.canRemoveFromBoard = true
                card.hideInterruptsWork = monitor.hasWorkInterruptedByHide(item)
            }
            card.canAcknowledgeFinished = item.flatMap { monitor.canAcknowledgeFinishedMergeRequest($0) ? true : nil }
        }
        card.canLeaveReview = reviewToLeave == nil ? nil : true
        guard let token = try? actionToken(for: card) else { return }
        card.actions.append(.init(id: RemoteCardChange.actionID, kind: .editCard, token: token))
    }

    private func actionToken(for card: RemoteCard) throws -> String {
        let context = [
            try RemoteDigest.token(target), card.url?.absoluteString ?? "", card.head ?? "",
            card.contextRevision ?? "", String(isDraft), String(isFinished),
            try RemoteDigest.token(card.pinned), try RemoteDigest.token(card.automation),
            try RemoteDigest.token(card.canRemoveFromBoard), try RemoteDigest.token(card.hideInterruptsWork),
            try RemoteDigest.token(card.canLeaveReview),
            try RemoteDigest.token(card.canAcknowledgeFinished)
        ]
        guard let hiddenReview else { return try RemoteDigest.token(context) }
        return try RemoteDigest.token(context + [hiddenReview.hideID?.uuidString ?? "", request?.sha ?? "",
            try RemoteDigest.token(reviewToLeave.flatMap { monitor.selfReviewerRemoval(for: $0) })])
    }

    func execute(_ change: RemoteCardChange, includesOwnHide: Bool = false,
                 confirmedInterruption: Bool = false) async -> RemoteCommandResult.Status {
        if let hiddenReview {
            guard monitor.isCurrentHiddenReview(hiddenReview) else { return .changed }
            switch change {
            case .refresh: return await refreshHiddenReview(hiddenReview)
            case .leaveReview, .openAssistant: break
            default: return .changed
            }
        }
        let settings = monitor.settings
        switch change {
        case .pin(let pinned):
            guard let pin else { return .changed }
            return settings.setBoardPin(pin, pinned: pinned) ? .completed : .failed
        case .refresh:
            guard let iid = target.iid else { return .changed }
            await monitor.refreshFromGitLab(for: .init(projectID: target.projectID, iid: iid))
            guard monitor.scopeTarget(projectID: target.projectID, iid: iid, url: url) == target else { return .changed }
            return monitor.lastError == nil && !monitor.attention.hasError && !monitor.authoredMergeRequests.hasError
                ? .completed : .failed
        case .remove:
            guard let item = removableItem(includesOwnHide: includesOwnHide),
                  confirmedInterruption || !monitor.hasWorkInterruptedByHide(item) else { return .changed }
            return monitor.hideBoardMergeRequest(item, confirmedInterruption: confirmedInterruption) ? .completed : .failed
        case .leaveReview:
            guard let request = reviewToLeave else { return .changed }
            return await monitor.leaveReview(request, accountRevision: monitor.glab.accountRevision)
        case .acknowledge:
            guard let item, monitor.canAcknowledgeFinishedMergeRequest(item) else { return .changed }
            return monitor.acknowledgeFinishedMergeRequest(item) ? .completed : .failed
        case .openAssistant(let destination, let message):
            guard let local = AssistantContextLauncher.Destination(rawValue: destination.rawValue),
                  AssistantContextLauncher.availableDestinations().contains(local) else { return .changed }
            do {
                try await AssistantContextLauncher.open(local, context: .init(url: url),
                    workspace: settings.automation.assistantWorkspace, message: message ?? "")
                return .completed
            } catch { return .failed }
        case .automation, .rule, .repository:
            guard !isFinished, editor.isAvailable, settings.automaticActionsAllowed else { return .changed }
            return await editAutomation(change, editor: editor)
        }
    }

    func executeAIReplyDecision(_ action: RemoteAction, card: RemoteCard) async -> RemoteCommandResult.Status {
        guard let item else { return .changed }
        for remoteDraft in card.drafts {
            guard let decision = remoteDraft.aiReplyDecisions?.first(where: { $0.reply == action || $0.human == action }),
                  let draft = item.drafts.first(where: { $0.id == remoteDraft.id }),
                  let source = item.aiReplyDecisions[remoteDraft.id]?.first(where: { $0.id == decision.id }) else { continue }
            switch await monitor.attention.decideAIReply(decision.reply == action ? .publishAndAllow : .alwaysAsk,
                source: source, draft: draft, displayed: item) {
            case .completed: return .completed
            case .draftStillPrivate: return .partial
            case .changed: return .changed
            case .failed: return .failed
            case .uncertain: return .uncertain
            }
        }
        return .changed
    }

    private func refreshHiddenReview(_ review: HiddenReview) async -> RemoteCommandResult.Status {
        guard let iid = target.iid else { return .changed }
        let glab = monitor.glab
        let revision = glab.accountRevision
        let startedAt = Date()
        do {
            async let requestRead = glab.fetchMergeRequest(projectID: target.projectID, iid: iid, host: target.host)
            async let userRead = glab.fetchAuthenticatedUser(host: target.host, expectedUsername: target.username)
            async let approvalRead = try? glab.fetchMergeRequestApprovalProgress(projectID: target.projectID, iid: iid, host: target.host)
            let (current, user, approvals) = try await (requestRead, userRead, approvalRead)
            guard !Task.isCancelled, revision == glab.accountRevision, monitor.isCurrentHiddenReview(review),
                  current.mergeRequestID == target.mergeRequestID, current.webURL == url,
                  [.opened, .closed, .merged].contains(current.state) else { return .changed }
            monitor.settings.reconcileHiddenReview(target, request: current, reviewerID: user.id, hideID: review.hideID)
            monitor.recordHiddenReviewDisplay(review, request: current, approvals: approvals,
                accountRevision: revision, readStartedAt: startedAt)
            return .completed
        } catch is CancellationError {
            return .changed
        } catch {
            return .failed
        }
    }

    private func removableItem(includesOwnHide: Bool) -> MergeRequestAttentionMonitor.Item? {
        guard !isFinished, isReviewed || (includesOwnHide && isOwn), let item, let request,
              monitor.settings.owns(request, username: target.username) == isOwn else { return nil }
        var displayed = item
        displayed.mergeRequest = request
        displayed.url = url
        return monitor.hideBoardTarget(for: displayed) == target ? displayed : nil
    }

    private var reviewToLeave: GitLabMergeRequest? {
        guard isReviewed, let request, request.webURL == url,
              monitor.scopeTarget(projectID: request.projectID, iid: request.iid, url: request.webURL) == target,
              monitor.selfReviewerRemoval(for: request) != nil else { return nil }
        return request
    }

    private func automation(_ editor: MRAutomationScopeEditor) -> RemoteCardAutomation {
        let summary = editor.summary
        let rules = editor.applicableActions.compactMap { action -> RemoteCardAutomation.Rule? in
            guard let id = RemoteCardAutomation.Rule.Kind(rawValue: action.rawValue),
                  let preference = RemoteCardAutomation.Preference(rawValue: editor.displayedPreference(for: action).rawValue)
            else { return nil }
            return .init(id: id, preference: preference, editable: editor.canChoose(action))
        }
        return .init(active: summary.active, source: String(localized: MRAutomationControl.sourceLabel(summary.source)),
            globallySuspended: editor.globallySuspended,
            preference: RemoteCardAutomation.Preference(rawValue: editor.choice.rawValue) ?? .default,
            customized: editor.choice != .default || editor.hasActionExceptions, rules: rules,
            repositoryEnabled: editor.repositoryDefaultActive, repositoryInherits: !editor.repositoryHasOverride)
    }

    private func editAutomation(_ change: RemoteCardChange, editor: MRAutomationScopeEditor) async -> RemoteCommandResult.Status {
        let saved: Bool
        switch change {
        case .automation(let preference):
            let choice: MRAutomationScope.Choice = switch preference {
            case .default: .inherit
            case .on: .forceOn
            case .off: .paused
            }
            saved = await editor.choose(choice)
        case .rule(let kind, let preference):
            guard let action = MRAutomaticAction(rawValue: kind.rawValue), editor.applicableActions.contains(action),
                  editor.canChoose(action), let choice = MRAutomationPreference(rawValue: preference.rawValue) else { return .changed }
            saved = await editor.choose(choice, for: action)
        case .repository(let preference):
            switch preference {
            case .default: saved = await editor.followGeneralScope()
            case .on, .off: saved = await editor.setRepositoryDefault(preference == .on)
            }
        default: return .changed
        }
        return saved ? .completed : .failed
    }
}
