import Foundation

/// A description of existing policy, never an authorization to perform an action.
struct MREffectivePolicyPresentation {
    enum ReadState {
        case current, rechecking, unavailable

        init(catalogCurrent: Bool, sameContext: Bool, readFailed: Bool, rechecking: Bool) {
            guard catalogCurrent, sameContext, !readFailed else { self = .unavailable; return }
            self = rechecking ? .rechecking : .current
        }

        @MainActor
        init(catalogCurrent: Bool, row: MergeRequestBoardSnapshot.Row, input: MRBoardProjector.RowInput) {
            self.init(catalogCurrent: catalogCurrent, sameContext: row.evidenceMatchesCatalogContext,
                readFailed: MRBoardProjector.attentionRefreshFailed(for: row, input: input),
                rechecking: MRBoardProjector.isRecheckingAttention(for: row, input: input))
        }
    }

    enum Clause: Equatable {
        case publicationAfterChecks(AutomationPublicationMode), publicationManual, publicationDisabled
        case mergeManual, mergeAfterChecks, approvalManual, approvalAfterChecks, deliveryManual
        case draftPaused, scopePaused, automationOff, automationDecisionRequired, privateWork, savedDataHold, requiresVerification
        case assistantUnavailable, loginRequired, rateLimited, workerAuditPending, finishCommentReview
        case mergeSubmission(MergeSubmissionState)
    }

    /// A queued worker keeps its assigned provider. A completed run does not select the next one.
    @MainActor
    static func cliHold(for row: MergeRequestBoardSnapshot.Row, monitor: TodoMonitorService) -> AssistantCLIHealthIssue.Kind? {
        let active = row.latestJob.flatMap { $0.operationalExecution?.state.isActive == true ? $0.key.assistant : nil }
        guard let provider = active ?? monitor.settings.automation.selectedAssistant else { return nil }
        if case .loginRequired = monitor.assistantDependencies.statuses[provider] { return .loginRequired }
        return monitor.cliHealth.hold(for: provider)?.issue.kind
    }

    struct Input {
        let request: GitLabMergeRequest?
        let submission: MergeSubmissionState
        let automaticActionsAllowed: Bool
        let packageDecision: AutomationPackageDecision
        let publicActionsAllowed: Bool
        let enabled: Bool
        let scopeActive: Bool
        let draftPaused: Bool
        let workerAuditPending: Bool
        let publicationMode: AutomationPublicationMode
        let publicationAllowed: Bool
        let mergeAllowed: Bool
        let approvalAllowed: Bool
        let owned: Bool
        let localDelivery: Bool
        let commentReview: Bool
        let assistantReady: Bool
        let cliHold: AssistantCLIHealthIssue.Kind?
        let readState: ReadState

        @MainActor
        init(request: GitLabMergeRequest?, target: MRAutomationScope.Target?, settings: SettingsManager,
             assistantReady: Bool, readState: ReadState = .current, submission: MergeSubmissionState = .none,
             cliHold: AssistantCLIHealthIssue.Kind? = nil) {
            let bound = request.flatMap { request in
                target.flatMap { target in
                    request.projectID == target.projectID && request.iid == target.iid
                        && request.webURL.isGitLabMergeRequest(host: target.host, iid: request.iid) ? request : nil
                }
            }
            self.request = bound
            self.submission = bound == nil ? .none : submission
            automaticActionsAllowed = settings.automaticActionsAllowed
            let automation = settings.configuredAutomation
            packageDecision = automation.packageDecision
            publicActionsAllowed = automation.allowAutomaticPublicActions
            enabled = target.map { settings.hasConfiguredAutomation(for: $0) } ?? automation.hasEnabledAutomation
            let scope = target.map { automation.scope.resolve($0, isDraft: bound?.isDraft ?? false) }
            scopeActive = scope?.active == true
            draftPaused = scope?.source == .draft
            workerAuditPending = target.map { target in
                settings.assistantHandoffs.contains {
                    $0.execution?.pendingWorkerAudit != nil && settings.scopedTarget(for: $0) == target
                }
            } == true
            let publication = target.map { settings.publicationPolicy(for: $0) } ?? automation.automaticPublicationPolicy
            publicationMode = publication.mode
            publicationAllowed = bound.flatMap { request in
                target.map { settings.permitsAutomaticAction(.commentPublication, for: request, target: $0, ignoringGlobalSuspension: true) }
            } == true
            mergeAllowed = bound.flatMap { request in
                target.map { settings.permitsAutomaticAction(.merge, for: request, target: $0, ignoringGlobalSuspension: true) }
            } == true
            approvalAllowed = bound.flatMap { request in
                target.map { settings.permitsAutomaticAction(.approval, for: request, target: $0, ignoringGlobalSuspension: true) }
            } == true
            owned = bound.flatMap { request in target.map { settings.owns(request, username: $0.username) } } == true
            localDelivery = bound.flatMap { request in
                target.map { automation.followUpAutomationHold(for: request, target: $0) == nil }
            } == true && !automation.allowFollowUpPush
            commentReview = target.map { settings.pendingCommentReviews.contains($0) } == true
            self.assistantReady = assistantReady
            self.cliHold = cliHold
            self.readState = readState
        }
    }

    let clauses: [Clause]
    /// Saved rules that read the same on every card; the card keeps only conditions that stop work.
    var routineClauses: [Clause] { clauses.filter(\.isRoutine) }
    var cardClauses: [Clause] { clauses.filter { !$0.isRoutine } }
    enum SettingsAction: Equatable { case chooseAutomationSettings, chooseCodingAgent }
    var settingsAction: SettingsAction? {
        if clauses.contains(.automationDecisionRequired) { return .chooseAutomationSettings }
        if clauses.contains(.assistantUnavailable) || clauses.contains(.loginRequired) { return .chooseCodingAgent }
        return nil
    }

    init(input: Input) {
        guard let request = input.request else { clauses = [.requiresVerification]; return }
        guard request.isOpen, input.submission != .merged else { clauses = []; return }
        if input.submission != .none { clauses = [.mergeSubmission(input.submission)]; return }
        if !input.automaticActionsAllowed { clauses = [.savedDataHold]; return }
        if input.packageDecision == .undecided { clauses = [.automationDecisionRequired]; return }
        if !input.enabled { clauses = [.automationOff]; return }
        guard request.draft != nil else { clauses = [.requiresVerification]; return }
        if !input.scopeActive { clauses = [input.draftPaused ? .draftPaused : .scopePaused]; return }
        if input.workerAuditPending { clauses = [.workerAuditPending]; return }
        if let hold = input.cliHold {
            clauses = [hold == .loginRequired ? .loginRequired : .rateLimited]; return
        }
        if !input.assistantReady { clauses = [.assistantUnavailable]; return }
        if input.readState == .unavailable { clauses = [.requiresVerification]; return }
        if !input.publicActionsAllowed && !input.publicationAllowed && input.publicationMode != .disabled {
            clauses = [.privateWork]; return
        }
        let publication: Clause = input.publicationMode == .disabled ? .publicationDisabled
            : input.publicationAllowed ? .publicationAfterChecks(input.publicationMode) : .publicationManual
        let completion: Clause
        if input.commentReview { completion = .finishCommentReview }
        else if input.owned {
            completion = input.localDelivery ? .deliveryManual : input.mergeAllowed ? .mergeAfterChecks : .mergeManual
        } else { completion = input.approvalAllowed ? .approvalAfterChecks : .approvalManual }
        clauses = [publication, completion]
    }
}

extension MREffectivePolicyPresentation.Clause {
    var isRoutine: Bool {
        switch self {
        case .publicationAfterChecks, .publicationManual, .publicationDisabled, .mergeManual, .mergeAfterChecks,
             .approvalManual, .approvalAfterChecks, .deliveryManual, .privateWork, .finishCommentReview: true
        default: false
        }
    }
}
