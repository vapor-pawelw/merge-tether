import Foundation
import MergeTetherRemote

@MainActor enum RemoteMRDetailSupplement {
    /// Mirrors the Mac's Automation button: shown only for open MRs while some automation is configured.
    static func automationStatus(settings: SettingsManager, target: MRAutomationScope.Target,
                                 request: GitLabMergeRequest) -> RemoteAutomationStatus? {
        let automation = settings.configuredAutomation
        guard settings.hasConfiguredAutomation(for: target), request.isOpen else { return nil }
        let isDraft = request.isDraft
        let summary = MRAutomationControl.summary(automation.scope, target: target, isDraft: isDraft)
        let state = String(localized: summary.active ? .Menu.menuScopeActive : .Menu.menuScopePaused)
        let source = String(localized: .Menu.menuScopePopoverSource(String(localized: MRAutomationControl.sourceLabel(summary.source))))
        return .init(active: summary.active, summary: state + " · " + source)
    }

    static func append(to details: inout RemoteMRDetails, row: MergeRequestBoardSnapshot.Row,
                       monitor: TodoMonitorService, usage: AssistantUsageSnapshot?, gitLabHistory: RemoteMRGitLabHistory) {
        let item = row.evidenceMatchesCatalogContext ? row.item : row.displayItem
        guard let request = row.displayRequest, let host = monitor.glab.resolvedHost,
              let username = monitor.glab.currentUsername else { return }
        details.issues = monitor.issueTags(for: request)
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: request.projectID, iid: request.iid)
        if request.isOpen, details.discussionFingerprint != nil,
           monitor.settings.authenticatedAccountID(host: host, username: username) != nil {
            let choices = monitor.settings.threadPublicationPermissions(for: target)
            if var threads = details.threads {
                for index in threads.indices {
                    guard let id = threads[index].gitLabDiscussionID else { continue }
                    let preference = choices[id] ?? .default
                    threads[index].publicationPreference = .init(rawValue: preference.rawValue)
                }
                details.threads = threads
            }
        }
        let people = request.personDirectory(approvals: item.approvalProgress, notes: item.feedback)
        let assessment = details.discussionFingerprint.flatMap {
            monitor.attention.discussionAssessment(for: request, fingerprint: $0,
                activeFingerprint: details.activeDiscussionFingerprint)
        }
        applyFeedback(to: &details, assessment: assessment, authorID: request.author.id, currentUsername: username)
        let presentation = MRCardPresentation(row: row, monitor: monitor, allowsRemoval: !item.isAuthored)
        if let recovery = RemoteBoardAdapter.failedFollowUp(in: row, monitor: monitor, presentation: presentation) {
            details.followUpRecovery = followUpRecovery(recovery, details: details, request: request)
        }
        if let change = monitor.commentOrigins.pending(for: target), let resumesAt = change.resumesAt {
            details.originResume = .init(changeID: change.id.uuidString, resumesAt: resumesAt, drafts: change.resumingDrafts)
        }
        let reasons = RemoteBoardAdapter.detail(row.evidenceMatchesCatalogContext ? row.presented : item.presentingVerifiedAuthorFeedback())
        if !reasons.isEmpty { details.reasons = [reasons] }
        let status = RemoteBoardAdapter.matchingMergeStatus(for: row, statuses: monitor.authoredMergeRequests.requests)
        let input = MREffectivePolicyPresentation.Input(request: request, target: target, settings: monitor.settings,
            assistantReady: monitor.selectedAssistantReady,
            readState: .init(catalogCurrent: monitor.attention.hasSyncedCurrentCatalog || monitor.authoredMergeRequests.hasSyncedCurrentCatalog,
                sameContext: row.evidenceMatchesCatalogContext, readFailed: monitor.lastError != nil || monitor.attention.hasError,
                rechecking: monitor.isLoading || monitor.attention.isLoading),
            submission: status?.displayedSubmissionState ?? .none,
            cliHold: monitor.cliHealth.hold(for: monitor.settings.automation.assistant)?.issue.kind)
        let policy = MREffectivePolicyPresentation(input: input)
        details.policy = policy.clauses.map { String(localized: message($0)) }
        details.rules = policy.routineClauses.map { String(localized: message($0)) }
        details.automation = automationStatus(settings: monitor.settings, target: target, request: request)
        if let feedback = item.authorFeedbackStatus, feedback.head == request.sha,
           feedback.semanticContextFingerprint == request.semanticContextFingerprint,
           feedback.fingerprint == details.discussionFingerprint {
            let phase: LocalizedStringResource = switch feedback.phase {
            case .checking: .AuthorFeedback.authorFeedbackChecking
            case .failed: .AuthorFeedback.authorFeedbackFailed
            case .waitingPublication: .AuthorFeedback.authorFeedbackWaitingPublication(feedback.pendingDraftCount)
            case .complete: .AuthorFeedback.authorFeedbackReady
            }
            details.feedback.append(.init(label: String(localized: .AuthorFeedback.authorFeedbackTitle), value: String(localized: phase)))
            for finding in feedback.displayFindings {
                let fallback: LocalizedStringResource = switch finding.state {
                case .waitingAcceptance: .AuthorFeedback.authorFeedbackWaitingAcceptance
                case .needsChanges: .AuthorFeedback.authorFeedbackNeedsChanges
                case .needsVerification: .AuthorFeedback.authorFeedbackNeedsVerification
                case .needsReply: .AuthorFeedback.authorFeedbackReplyNeeded
                case .disabled: .AuthorFeedback.authorFeedbackDisabled
                case .waitingPublication: .AuthorFeedback.authorFeedbackWaitingPublication(item.draftCount)
                case .ready: finding.isOwnReviewFinding ? .AuthorFeedback.authorFeedbackOwnReviewFindingReady : .AuthorFeedback.authorFeedbackReady
                }
                let clean = feedback.phase == .complete && feedback.pendingDraftCount == 0
                    && feedback.replyNoteIDs.isEmpty && feedback.followUpNoteIDs.isEmpty && feedback.codeReviewRequests.isEmpty
                let peopleMessage: RemotePeopleMessage? = if finding.manualDecision != nil { nil }
                    else {
                        (clean ? finding.resolutionWaitPeopleMessage(people: people) : nil)
                            ?? (finding.state == .waitingAcceptance ? finding.waitingAcceptancePeopleMessage(people: people) : nil)
                    }
                let state: LocalizedStringResource = finding.manualDecision != nil ? .AuthorFeedback.authorFeedbackManualDecision
                    : peopleMessage?.resource ?? fallback
                var components = URLComponents(url: request.webURL, resolvingAgainstBaseURL: false)
                components?.fragment = "note_\(finding.sourceNoteID ?? finding.id)"
                let reviewer = people.person(username: finding.reviewerUsername)
                let headline = GlabService.redactWorkflowEvidence(String(localized: state))
                let supportingText = [AgentExplanation.summary(finding.summary), finding.reason].compactMap { $0 }
                    .map(GlabService.redactWorkflowEvidence).joined(separator: "\n\n")
                details.feedback.append(.init(label: finding.isOwnReviewFinding ? String(localized: .AuthorFeedback.authorFeedbackOwnReviewFinding)
                    : people.displayName(username: finding.reviewerUsername),
                    value: supportingText.isEmpty ? headline : headline + "\n\n" + supportingText, url: components?.url,
                    person: reviewer.remotePerson, peopleMessage: peopleMessage,
                    supportingText: peopleMessage != nil && !supportingText.isEmpty ? supportingText : nil))
                if let decision = finding.manualDecision {
                    let sections: [(LocalizedStringResource, String)] = [
                        (.AuthorFeedback.authorFeedbackDecisionContext, decision.context),
                        (.AuthorFeedback.authorFeedbackDecisionVerified, decision.verifiedFacts),
                        (.AuthorFeedback.authorFeedbackDecisionMissing, decision.missingEvidence),
                        (.AuthorFeedback.authorFeedbackDecisionQuestion, decision.question),
                        (.AuthorFeedback.authorFeedbackDecisionImpact, decision.mergeImpact)
                    ]
                    details.feedback += sections.map { .init(label: String(localized: $0.0),
                        value: GlabService.redactWorkflowEvidence($0.1), url: components?.url) }
                }
            }
            for question in feedback.codeReviewRequests {
                details.feedback.append(.init(label: String(localized: .AuthorFeedback.authorFeedbackCodeReviewQuestion),
                    value: GlabService.redactWorkflowEvidence(question.summary + "\n\n" + question.question)))
            }
        }
        for decision in monitor.settings.feedbackSuggestionDecisions.entries(for: target) {
            details.feedback.append(.init(label: String(localized: .FeedbackSuggestions.feedbackSuggestionsIgnored),
                value: decision.concernSummary + "\n\n" + decision.concernReason))
        }
        appendActivity(to: &details, target: target, monitor: monitor, gitLabHistory: gitLabHistory)
        details.usage = usage.map { snapshot in
            let identity = AssistantUsageMergeRequest(host: host, username: username, projectID: request.projectID, iid: request.iid)
            var overall = AssistantUsageTotal()
            let field = { (title: LocalizedStringResource, total: AssistantUsageTotal) -> RemoteDetailField in
                var lines = [amount(total), String(localized: .AssistantUsage.assistantUsageMRAgentRequests(total.runs))]
                if total.unknownCostRuns > 0 { lines.append(String(localized: .AssistantUsage.assistantUsageMRUnknownRuns(total.unknownCostRuns))) }
                if total.runs > 0 {
                    if total.inputTokens > 0 || total.outputTokens > 0 || total.tokensUnavailable != true {
                        lines.append(String(localized: .AssistantUsage.assistantUsageTokens(total.inputTokens, total.cachedInputTokens, total.outputTokens)))
                        if total.tokensUnavailable == true { lines.append(String(localized: .AssistantUsage.assistantUsageTokensPartial)) }
                    } else { lines.append(String(localized: .AssistantUsage.assistantUsageTokensUnavailable)) }
                }
                return RemoteDetailField(label: String(localized: title), value: lines.joined(separator: "\n"))
            }
            let roles = AssistantUsageRole.allCases.map { role in
                let total = snapshot.total(for: identity, role: role)
                overall.add(total)
                return field(role == .verifier ? .AssistantUsage.assistantUsageMRVerifier : .AssistantUsage.assistantUsageMRReviewer, total)
            }
            let agents = AutomationAssistant.allCases.compactMap { assistant -> RemoteDetailField? in
                let total = snapshot.total(for: identity, assistant: assistant)
                return total.runs > 0 ? field(assistant.usageLabel, total) : nil
            }
            return roles + agents + [.init(label: String(localized: .AssistantUsage.assistantUsageMRLifetimeCost),
                value: amount(overall) + "\n\n" + String(localized: .AssistantUsage.assistantUsageMRHistoryHelp))]
        }
    }

    private static func appendActivity(to details: inout RemoteMRDetails, target: MRAutomationScope.Target,
                                       monitor: TodoMonitorService, gitLabHistory: RemoteMRGitLabHistory) {
        let history = MRAutomationHistory(target: target, handoffs: monitor.assistantHandoffs,
            workflows: monitor.authoredMergeRequests.workflow.entries, events: monitor.settings.automationEvents,
            gitLab: gitLabHistory.entries)
        details.activity = history.entries.prefix(RemoteDetailActivity.maximumEntries).map { entry in
            switch entry.source {
            case .job(let job, let attempt):
                return .init(id: entry.id, title: String(localized: .AutomationHistory.automationHistoryRun(attempt)) + " · " + job.title,
                    status: String(localized: job.execution?.statusTitle ?? .AssistantJobs.assistantJobsStatusUnavailable),
                    summary: (job.execution?.attentionExplanation ?? job.execution?.summary ?? job.execution?.errorExplanation).map(GlabService.redactWorkflowEvidence),
                    createdAt: entry.createdAt, head: job.expectedHeadSHA, fromMobile: job.fromMobile)
            case .workflow(let workflow):
                return .init(id: entry.id, title: String(localized: workflow.event.kind.displayLabel),
                    status: workflowStatus(workflow.state), summary: workflow.summary.map { GlabService.redactWorkflowEvidence(AssistantJobExecutor.ExecutionError.displayMessage(for: $0)) }, createdAt: entry.createdAt)
            case .event(let event):
                return .init(id: entry.id, title: String(localized: event.title),
                    status: eventStatus(event.state), summary: event.message.map { GlabService.redactWorkflowEvidence(AssistantJobExecutor.ExecutionError.displayMessage(for: $0)) },
                    createdAt: entry.createdAt, fromMobile: event.fromMobile)
            case .gitLab(let event, let appEvent):
                let source: LocalizedStringResource = appEvent == nil
                    ? .AutomationHistory.automationHistorySourceGitLab : .AutomationHistory.automationHistorySourceMergeTether
                let headline = event.systemHeadline
                let title = appEvent?.publicationBasedOnAuthorTrust == true ? appEvent?.title ?? event.title : event.title
                let status = [
                    String(localized: source),
                    entry.isAutomatic ? String(localized: .AutomationHistory.automationHistoryAutomated) : nil,
                    headline == nil ? event.actor : nil
                ].compactMap { $0 }.joined(separator: " · ")
                let note = event.noteID.map {
                    RemoteDetailActivity.Note(id: $0, threadID: event.discussionID.flatMap { $0.isEmpty ? nil : "discussion/\($0)" })
                }
                return .init(id: entry.id, title: GlabService.redactWorkflowEvidence(headline ?? String(localized: title)),
                    status: GlabService.redactWorkflowEvidence(status), summary: event.body.map(GlabService.redactWorkflowEvidence),
                    createdAt: entry.createdAt, note: note, fromMobile: appEvent?.fromMobile)
            }
        }
        details.activityPartial = gitLabHistory.isPartial
    }

    static func applyFeedback(to details: inout RemoteMRDetails, assessment: ReReviewAssessment?, authorID: Int,
                              currentUsername: String? = nil) {
        func evidence(_ note: RemoteDetailNote) -> MRDiscussionSnapshot.ReplyEvidence {
            .init(id: Int(note.id), authorID: note.authorID, username: note.username, body: note.body)
        }
        let allNotes = (details.threads ?? []).flatMap(\.notes).map(evidence)
        details.threads = details.threads.map { threads in
            threads.map { original in
                var thread = original
                thread.feedback = MRDiscussionSnapshot.Feedback.summarize(
                    notes: thread.notes.map { (Int($0.id), $0.authorID) }, assessment: assessment, authorID: authorID)
                    .flatMap { .init(rawValue: $0.rawValue) }
                let authors = MRDiscussionSnapshot.replyAuthorsCoveringFeedback(notes: thread.notes.map(evidence),
                    allNotes: allNotes, assessment: assessment, authorID: authorID)
                if let currentUsername, !currentUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    thread.reply = authors.map { authors in
                        authors.isEmpty ? .none : authors.allSatisfy { $0 == currentUsername } ? .published : .unknown
                    } ?? .unknown
                } else {
                    thread.reply = .unavailable
                }
                return thread
            }
        }
    }

    @discardableResult static func scheduleDisplayOrigins(in details: RemoteMRDetails, request: GitLabMergeRequest,
        monitor: TodoMonitorService, accountRevision: UInt64) -> Task<Void, Never>? {
        guard let coordinator = monitor.attention.displayAIOriginCoordinator else { return nil }
        return scheduleDisplayOrigins(in: details, request: request, glab: monitor.glab,
            coordinator: coordinator, accountRevision: accountRevision)
    }

    @discardableResult static func scheduleDisplayOrigins(in details: RemoteMRDetails, request: GitLabMergeRequest,
        glab: GlabService, coordinator: AICommentDisplayCoordinator, accountRevision: UInt64) -> Task<Void, Never>? {
        guard coordinator.permitsSourceRead(request: request, accountRevision: accountRevision),
              let host = glab.resolvedHost, let username = glab.currentUsername,
              let context = RemoteBoardAdapter.contextRevision(request) else { return nil }
        if details.truncated || details.threads?.contains(where: \.truncated) == true {
            let criteriaOverride = coordinator.activeCriteriaOverride
            return Task {
                do {
                    @MainActor func current(_ live: GitLabMergeRequest) -> Bool {
                        coordinator.permitsSourceRead(request: live, accountRevision: accountRevision)
                            && glab.resolvedHost == host && glab.currentUsername == username
                            && coordinator.activeCriteriaOverride == criteriaOverride
                            && RemoteBoardAdapter.contextRevision(live) == context
                    }
                    let live = try await glab.fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: host)
                    guard current(live) else { return }
                    let action = coordinator.sourceAssessmentDirectory
                    let store = MRDiscussionStore(assessmentDirectory: action,
                        provenanceDirectory: action.deletingLastPathComponent().appending(path: "display-comment-origins"),
                        displayAssessmentDirectory: coordinator.displayDirectory)
                    await store.refresh(target: .init(host: host, username: username, projectID: request.projectID,
                        iid: request.iid, url: request.webURL), glab: glab, criteriaOverride: criteriaOverride)
                    guard store.hasLoaded, !store.hasError, current(live) else { return }
                    let checked = try await glab.fetchMergeRequest(projectID: request.projectID, iid: request.iid, host: host)
                    guard current(checked) else { return }
                    await coordinator.schedule(request: checked, notes: store.discussions.flatMap(\.notes),
                        knownNoteIDs: Set(store.origins.keys))
                } catch {}
            }
        }
        guard let threads = details.threads else { return nil }
        let source = threads.flatMap(\.notes)
        let notes: [GitLabMergeRequestDiscussion.Note] = source.compactMap { note in
            guard let id = Int(note.id), let authorID = note.authorID else { return nil }
            return .init(id: id, author: .init(id: authorID, username: note.username, name: note.author), system: false,
                resolvable: nil, resolved: nil, resolvedBy: nil, body: note.body)
        }
        let known = Set(source.filter { $0.origin != nil }.compactMap { Int($0.id) })
        return Task {
            guard glab.accountRevision == accountRevision else { return }
            await coordinator.schedule(request: request, notes: notes, knownNoteIDs: known)
        }
    }

    static func followUpRecovery(_ recovery: MRHumanAction.FailedFollowUp, details: RemoteMRDetails,
                                 request: GitLabMergeRequest) -> RemoteFollowUpRecovery {
        let noteIDs: [Int]
        let count: Int?
        let currentRead: Bool
        switch recovery.evidence {
        case .rawNotes(let ids):
            noteIDs = ids
            count = ids.count
            currentRead = recovery.discussionFingerprint != nil && recovery.discussionFingerprint == details.discussionFingerprint
        case .unavailable(let id):
            noteIDs = id.map { [$0] } ?? []
            count = nil
            currentRead = false
        default:
            noteIDs = []
            count = nil
            currentRead = false
        }
        let notes = Dictionary(grouping: currentRead ? (details.threads ?? []).flatMap(\.notes) : [], by: \.id)
        let comments = noteIDs.map { id -> RemoteFollowUpRecovery.Comment in
            var components = URLComponents(url: request.webURL, resolvingAgainstBaseURL: false)
            components?.query = nil
            components?.fragment = "note_\(id)"
            guard let matches = notes[String(id)], matches.count == 1, let note = matches.first,
                  let authorID = note.authorID, authorID > 0, !note.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  recovery.matchesOriginalNote(id, authorID: authorID, body: note.body) else {
                return .init(id: id, url: components?.url)
            }
            return .init(id: id, author: note.author, body: GlabService.redactWorkflowEvidence(note.body), url: components?.url)
        }
        return .init(stage: recovery.prefersVerification ? .needsVerification : .stopped,
            reason: recovery.reason, diagnostics: recovery.diagnostics, comments: comments,
            commentCount: count, retryActionID: recovery.retryActionID)
    }

    private static func amount(_ total: AssistantUsageTotal) -> String {
        guard total.runs > 0 else { return String(localized: .AssistantUsage.assistantUsageNoActivity) }
        guard total.costUnavailable != true, total.estimatedUSD > 0 || total.unknownCostRuns < total.runs else {
            return String(localized: .AssistantUsage.assistantUsageCostUnavailable)
        }
        let value = total.estimatedUSD.formatted(.currency(code: "USD").precision(.fractionLength(8)))
        return String(localized: .AssistantUsage.assistantUsageEstimate(value))
    }

    private static func workflowStatus(_ state: MergeWorkflowActivityState) -> String {
        let label: LocalizedStringResource = switch state {
        case .preview: .Menu.menuWorkflowStatePreview
        case .notified: .Menu.menuWorkflowStateNotified
        case .awaitingPipelineHandoff: .Menu.menuWorkflowStateAwaitingPipelineHandoff
        case .alreadyRegistered: .Menu.menuWorkflowStateAlreadyRegistered
        case .queued: .Menu.menuWorkflowStateQueued
        case .running: .Menu.menuWorkflowStateRunning
        case .waitingForAssistant: .Menu.menuWorkflowStateWaitingForAssistant
        case .completed: .Menu.menuWorkflowStateCompleted
        case .failed: .Menu.menuWorkflowStateFailed
        case .skipped: .Menu.menuWorkflowStateSkipped
        }
        return String(localized: label)
    }

    private static func eventStatus(_ state: MRAutomationEvent.State) -> String {
        let label: LocalizedStringResource = switch state {
        case .requested: .AutomationHistory.automationHistoryStateRequested
        case .queued: .AssistantJobs.assistantJobsQueued
        case .failed: .AssistantJobs.assistantJobsFailed
        case .completed: .Menu.menuWorkflowStateCompleted
        case .blocked: .AssistantJobs.assistantJobsBlocked
        }
        return String(localized: label)
    }
    private static func message(_ clause: MREffectivePolicyPresentation.Clause) -> LocalizedStringResource {
        switch clause {
        case .publicationAfterChecks(let mode):
            switch mode {
            case .all: .EffectivePolicy.policyPublicationAll
            case .aiReplies: .EffectivePolicy.policyPublicationAi
            case .filtered: .EffectivePolicy.policyPublicationFiltered
            case .manual: .EffectivePolicy.policyPublicationThreads
            }
        case .publicationManual: .EffectivePolicy.policyPublicationManual
        case .mergeManual: .EffectivePolicy.policyMergeManual
        case .mergeAfterChecks: .EffectivePolicy.policyMergeChecks
        case .approvalManual: .EffectivePolicy.policyApprovalManual
        case .approvalAfterChecks: .EffectivePolicy.policyApprovalChecks
        case .deliveryManual: .EffectivePolicy.policyDeliveryManual
        case .draftPaused: .EffectivePolicy.policyDraftPaused
        case .scopePaused: .EffectivePolicy.policyScopePaused
        case .automationOff: .EffectivePolicy.policyOff
        case .automationDecisionRequired: .EffectivePolicy.policyAutomationDecision
        case .privateWork: .AutomationProfiles.privateWork
        case .savedDataHold: .EffectivePolicy.policySavedData
        case .requiresVerification: .EffectivePolicy.policyVerification
        case .assistantUnavailable: .EffectivePolicy.policyAssistant
        case .loginRequired: .EffectivePolicy.policyLogin
        case .rateLimited: .EffectivePolicy.policyLimit
        case .finishCommentReview: .EffectivePolicy.policyCommentReview
        case .mergeSubmission(let state): state.title ?? .EffectivePolicy.policyVerification
        }
    }
}
