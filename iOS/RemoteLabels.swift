import SwiftUI
import MergeTetherRemote

extension RemoteCard {
    var gitLabActionURL: URL? {
        guard id.hasPrefix("mr:") || mergeRequestIID != nil,
              let url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              parts.host != nil, parts.user == nil, parts.password == nil else { return nil }
        return url
    }

    var repositoryName: String {
        project.split(separator: "/").last?.trimmingCharacters(in: .whitespaces) ?? project
    }
}

extension RemoteLaneID {
    func countedTitle(_ count: Int) -> Text {
        switch self {
        case .own: Text(.Board.boardLaneOwn(count))
        case .reviewed: Text(.Board.boardLaneReviewing(count))
        default: Text(verbatim: "\(String(localized: title)) (\(count.formatted()))")
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .ready: .Remote.remoteReady
        case .attention: .Remote.remoteAttention
        case .todos: .Remote.remoteTodos
        case .drafts: .Remote.remoteDrafts
        case .other: .Remote.remoteOther
        case .own: .Remote.remoteOwn
        case .reviewed: .Remote.remoteReviewed
        }
    }
}
extension RemoteActionKind {
    var title: LocalizedStringResource {
        switch self {
        case .checkThreads: .MergeActions.mergeActionsCheckThreads
        case .markReady: .Remote.remoteMarkReady
        case .claimAssignment: .Board.boardAssignmentClaim
        case .merge: .MergeActions.mergeActionsMergeNow
        case .enqueueMerge: .MergeActions.mergeActionsEnqueue
        case .resolveThreads: .MergeActions.mergeActionsResolveConfirm
        case .retryJob: .Remote.remoteRetryJob
        case .publish: .Remote.remotePublish
        case .deleteDraft: .CommentReview.commentReviewDelete
        case .ignoreReviewFinding: .CommentReview.commentReviewIgnore
        case .finishCommentReview: .CommentReview.commentReviewFinish
        case .approve: .Remote.remoteApprove
        case .personalApprove: .Board.boardApprovalsApprove
        case .removeApproval: .Board.boardApprovalsRemove
        case .editReviewers: .Board.boardReviewersEdit
        case .editCard: .CommandCenter.commandCenterActions
        case .editAgentContext: .MRAgentContext.agentContextTitle
        case .editBusinessDecision: .BusinessDecisions.decisionRequired
        case .markDone: .Remote.remoteMarkDone
        case .prepare: .Remote.remotePrepare
        case .handoff: .Remote.remoteHandoff
        case .reReview: .Remote.remoteReReview
        case .verify: .Remote.remoteVerify
        case .publishDraft: .Remote.remotePublishDraft
        case .runReview: .Remote.remoteRunReview
        case .stopJob: .Remote.remoteStopJob
        case .ignoreSuggestion: .FeedbackSuggestions.feedbackSuggestionsIgnore
        case .restoreSuggestion: .FeedbackSuggestions.feedbackSuggestionsRestore
        case .setCommentOrigin: .RemoteDetail.remoteDetailOriginMenuTitle
        case .confirmAIReply: .CommentReview.commentReviewAuthorChoicePublishAndAllow
        case .markReplyHuman: .CommentReview.commentReviewAuthorChoiceAlwaysAsk
        case .startDraftRegeneration: .DraftRegeneration.draftRegenerationGenerate
        case .applyDraftRegeneration: .DraftRegeneration.draftRegenerationSaveDraft
        case .discardDraftRegeneration: .DraftRegeneration.draftRegenerationDiscard
        }
    }
}

private extension RemoteAction {
    var usesCodingProvider: Bool {
        switch kind {
        case .prepare: !id.hasPrefix("intent:") || codingProvider != nil
        case .handoff, .verify, .retryJob, .runReview, .checkThreads, .startDraftRegeneration: true
        default: false
        }
    }
}

struct RemoteActionLabel: View {
    let action: RemoteAction?
    let title: Text
    var iconSize: CGFloat = 12

    var body: some View {
        if let action, action.usesCodingProvider {
            Label { title } icon: {
                CodingProviderIcon(provider: action.codingProvider.flatMap(CodingProviderGlyph.init(rawValue:)), size: iconSize)
            }
        } else {
            title
        }
    }
}

struct RemoteRestoredActionNotice: View {
    let model: RemotePhoneModel

    var body: some View {
        if model.state.isRecoveringCommand {
            ProgressView { Text(.Remote.remoteCheckingPreviousAction) }
                .controlSize(.small)
                .padding()
                .accessibilityIdentifier("remote.restored-action-result")
        } else if let result = model.restoredActionResult {
            RemoteActionResultNotice(model: model, result: result)
                .accessibilityIdentifier("remote.restored-action-result")
        }
    }
}

struct RemoteActionResultNotice: View {
    let model: RemotePhoneModel
    let result: RemoteCommandResult
    @State private var failedAcknowledgement: UUID?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            // A long result in a safe area inset must leave room for both the button and the screen below.
            ViewThatFits(in: .vertical) {
                summary
                ScrollView { summary }
                    .scrollIndicatorsFlash(onAppear: true)
                    .id(result.id)
            }
            .frame(maxHeight: verticalSizeClass == .compact ? 104 : 180)
            .fixedSize(horizontal: false, vertical: true)
            if result.status != .running {
                Button(.RemoteDetail.remoteDetailAcknowledgeResult) {
                    guard model.state.result?.id == result.id else { return }
                    model.state.acknowledgeResult()
                    if model.state.result?.id == result.id { failedAcknowledgement = result.id }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(minHeight: 44)
                .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: 10) {
            statusIcon.font(.title3).dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            VStack(alignment: .leading, spacing: 3) {
                if let message = result.message { Text(verbatim: message) }
                else { Text(model.resultTitle) }
                if model.showsAutomaticApprovalOffResult { Text(.Board.boardApprovalsAutomationOff) }
                if result.status != .running {
                    Text(failedAcknowledgement == result.id
                         ? .RemoteDetail.remoteDetailAcknowledgementFailed : .RemoteDetail.remoteDetailActionsPaused)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .font(.subheadline.weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var statusIcon: some View {
        switch result.status {
        case .running: ProgressView().controlSize(.small)
        case .completed, .checked, .queued, .inTrain:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
        case .partial, .failed, .changed, .limit, .uncertain:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
        }
    }
}

extension RemoteCommandResult.Status {
    var title: LocalizedStringResource {
        switch self {
        case .checked: .MergeActions.mergeActionsChecked
        case .queued: .MergeActions.mergeActionsQueued
        case .inTrain: .MergeActions.mergeActionsInTrain
        case .partial: .Remote.remotePartiallyCompleted
        case .running: .Remote.remoteRunning
        case .completed: .Remote.remoteCompleted
        case .changed: .Remote.remoteChanged
        case .failed: .Remote.remoteFailed
        case .uncertain: .Remote.remoteUncertain
        case .limit: .Remote.remoteLimit
        }
    }
}

extension RemotePhoneModel {
    var showsRepositoryService: Bool { (state.board?.connectedServices?.count ?? 0) > 1 }

    var resultTitle: LocalizedStringResource {
        if agentContextRestartFailed { return .MRAgentContext.agentContextRestartFailed }
        if isMergeSubmissionResult, state.result?.status == .changed { return .Remote.remoteMergeConditionsChanged }
        if isInboxReadResult {
            switch state.result?.status {
            case .partial: return .Board.boardInboxReadPartial
            case .changed: return .Board.boardInboxReadChanged
            case .uncertain: return .Board.boardInboxReadUncertain
            default: break
            }
        }
        return switch completedPersonalApproval {
        case .removeApproval: .Board.boardApprovalsRemoved
        case .personalApprove: .Board.boardApprovalsApproved
        default: state.result?.status.title ?? .Remote.remoteCompleted
        }
    }
}

extension RemotePhoneConnectionStatus {
    var label: some View {
        Label {
            Text(title)
        } icon: {
            Image(systemName: symbol).foregroundStyle(self == .connected ? .green : .secondary)
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .unpaired: .Remote.remotePair
        case .connecting: .Remote.remoteConnecting
        case .connected: .Remote.remoteConnected
        case .offline: .Remote.remoteUnavailable
        case .failed: .Remote.remoteConnectionFailed
        }
    }
    var help: LocalizedStringResource {
        switch self {
        case .unpaired: .Remote.remotePairHelp
        case .connecting: .Remote.remoteConnectingHelp
        case .connected, .offline: .Remote.remoteUnavailableHelp
        case .failed: .Remote.remoteConnectionFailedHelp
        }
    }
    var symbol: String {
        switch self {
        case .unpaired: "laptopcomputer.and.iphone"
        case .connecting: "laptopcomputer"
        case .connected: "checkmark.circle.fill"
        case .offline: "wifi.slash"
        case .failed: "exclamationmark.triangle"
        }
    }
}
