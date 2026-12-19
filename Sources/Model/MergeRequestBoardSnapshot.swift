import Foundation

/// Presents durable MR actions; raw unknown events remain available for manual reading.
struct MergeRequestBoardSnapshot {
    struct Row: Identifiable {
        let item: MergeRequestAttentionMonitor.Item
        let latestJob: AssistantAutomationRunner.Handoff?
        let intents: [MRTodoIntent]
        var attentionPresentation: MergeRequestAttentionMonitor.ItemPresentation? = nil
        var presented: MergeRequestAttentionMonitor.ItemPresentation {
            attentionPresentation ?? .init(evidence: item, verifiesFeedback: false)
        }
        var pipelineEvidence: GitLabMergeRequest? = nil
        var pipelineEvidenceCheckedAt: Date? = nil
        var obsoletePipelineJobIDs: Set<UUID> = []
        var clearedPipelineFailure = false
        var catalog: MRCurrentRowProjection.Catalog? = nil
        /// Compatibility only; fresh command guards still decide every action.
        var evidenceMatchesCatalogContext = true
        var isEligibleForAutomaticMerge = false
        var manualOrderEntry: MRBoardManualOrder.Entry? = nil
        var newReviewAssignedAt: Date? = nil
        var waitsForReviewStart: Bool = false
        var assignmentClaimState: MRAutomationScope.AssignmentClaimState? = nil
        var treatAssignedMergeRequestsAsOwn = true
        var waitsForAssignmentClaim: Bool { assignmentClaimState == .awaitingConfirmation }
        var reviewIntentForManualStart: MRTodoIntent? {
            guard waitsForReviewStart else { return nil }
            return intents.first { $0.kind == .review && $0.state == .pending && $0.jobID == nil }
        }
        var displayRequest: GitLabMergeRequest? { catalog?.facts.request ?? item.mergeRequest }
        var displayTitle: String { catalog?.facts.title ?? item.title }
        var displayURL: URL { catalog?.facts.url ?? item.url }
        var isDraft: Bool {
            displayRequest?.isDraft(fallback: item.draftFromTodo) ?? (presented.section == .draftMergeRequests)
        }
        var displayItem: MergeRequestAttentionMonitor.Item {
            guard let catalog else { return item }
            let facts = catalog.facts
            return .init(id: item.id, title: facts.title, url: facts.url,
                lifecycleCompletionID: facts.lifecycleCompletionID, approvalProgress: facts.approvalProgress,
                mergeRequest: facts.request, isAuthored: facts.isAuthored, reviewingActivity: facts.reviewingActivity,
                dependencies: catalog.dependencies)
        }
        /// Dedicated CI metadata never replaces the MR snapshot bound to drafts or feedback.
        var currentPipelineRequest: GitLabMergeRequest? {
            PipelineJobReconciliation.matchingDetails(displayRequest, details: pipelineEvidence,
                checkedAt: pipelineEvidenceCheckedAt, job: latestJob) ?? displayRequest
        }
        var id: MergeRequestAttentionMonitor.Item.ID { item.id }
        /// Own MRs, including ones whose author matches the signed-in username, never show the
        /// viewer's approval. An unknown author is treated as own so the indicator stays off.
        func isOwnMergeRequest(viewer: String?) -> Bool {
            let item = displayItem
            if item.isAuthored { return true }
            guard let author = displayRequest?.author.username, !author.isEmpty else { return true }
            guard let viewer, !viewer.isEmpty else { return true }
            return GitLabAccountIdentity.normalize(author) == GitLabAccountIdentity.normalize(viewer)
        }
        var isCheckingReadOnlyReconciliation: Bool {
            guard let status = presented.authorFeedbackStatus, let request = item.mergeRequest else { return false }
            return status.readOnlyReconciliation && status.phase == .checking
                && status.head == request.sha && status.fingerprint == item.observedDiscussionFingerprint
                && status.semanticContextFingerprint == request.semanticContextFingerprint
        }
        fileprivate func ownsReconciliation(for target: MRAutomationScope.Target) -> Bool {
            guard evidenceMatchesCatalogContext, !waitsForAssignmentClaim, item.isAuthored,
                  let request = displayRequest, request.isOpen, request.mergeRequestID == id, target.mergeRequestID == id,
                  request.webURL.isGitLabMergeRequest(host: target.host, iid: id.iid) else { return false }
            return request.isOwned(by: target.username, includingAssignee: treatAssignedMergeRequestsAsOwn)
        }
        func isReconciling(_ intent: MRTodoIntent) -> Bool {
            isCheckingReadOnlyReconciliation && intent.kind == .followUp && intent.jobID == nil
                && intent.state == .failed && ownsReconciliation(for: intent.target)
        }
        var hasFollowUpInProgress: Bool {
            attentionIntents.contains { $0.kind == .followUp && ($0.state == .running || $0.state == .verifying) }
        }
        var attentionIntents: [MRTodoIntent] {
            intents.filter { intent in
                guard intent.kind == .pipeline, let jobID = intent.jobID else { return true }
                if obsoletePipelineJobIDs.contains(jobID) { return false }
                return jobID != latestJob?.id || !PipelineJobReconciliation.isObsolete(latestJob, request: currentPipelineRequest)
            }
        }
        var stoppedJobNeedsAttention: Bool {
            Self.jobNeedsAttention(latestJob?.operationalExecution?.state)
                && !PipelineJobReconciliation.isObsolete(latestJob, request: currentPipelineRequest)
                && !stoppedFollowUpIsReconciled
                && !intents.contains { $0.jobID == latestJob?.id && $0.state == .completed }
        }
        private var stoppedFollowUpIsReconciled: Bool {
            guard item.isAuthored, let job = latestJob, let request = item.mergeRequest else { return false }
            return presented.authorFeedbackStatus?.reconciles(job, request: request,
                discussionFingerprint: item.observedDiscussionFingerprint) == true
        }
        var hasIndependentStoppedWork: Bool {
            stoppedJobNeedsAttention || attentionIntents.contains { $0.state == .failed && !isReconciling($0) }
        }
        var needsAttention: Bool {
            if displayRequest.map({ [.merged, .closed].contains($0.state) }) == true { return false }
            if waitsForAssignmentClaim { return true }
            if let humanActionRequired = presented.humanActionRequired { return humanActionRequired }
            if latestJob?.operationalExecution?.state.isActive == true { return false }
            if item.draftProofRecoveryChecking || isCheckingReadOnlyReconciliation {
                return hasIndependentStoppedWork
            }
            if presented.authorFeedbackStatus?.phase == .checking || item.aiOriginChecking { return false }
            return presented.needsAttention || attentionIntents.contains { ($0.state == .pending && !$0.isDeferredReview) || $0.state == .failed }
                || stoppedJobNeedsAttention
        }
        static func jobNeedsAttention(_ state: AssistantJobExecution.State?) -> Bool {
            switch state {
            case .failed, .blocked, .interrupted, .cancelled: true
            default: false
            }
        }
    }

    struct Proposal: Identifiable {
        let target: MRAutomationScope.Target
        let title: String
        let url: URL
        let item: MergeRequestAttentionMonitor.Item?
        var todos: [Todo]
        let intents: [MRTodoIntent]
        var latestJob: AssistantAutomationRunner.Handoff? = nil
        var id: MRAutomationScope.Target { target }

        func isDraft(using request: GitLabMergeRequest?) -> Bool {
            let fallback = item.map { $0.section == .draftMergeRequests }
                ?? (todos.contains(where: \.isDraft) || intents.contains {
                    $0.target == target && ProposalMRContext.matches($0.request, proposal: self) && $0.request.isDraft
                })
            return request?.isDraft(fallback: fallback) ?? fallback
        }
    }

    let own: [Row]
    let reviewed: [Row]
    let otherMergeRequests: [Row]
    let proposals: [Proposal]
    let otherTodos: [Todo]
    let completions: [MergeRequestLifecycleLedger.CompletionReceipt]
    let hiddenReviewNotifications: [HiddenReview]

    /// Only current request rows and Inbox cards need a checkout. Completion receipts
    /// and notices about hidden reviews can outlive their board membership.
    var visibleRequestIDs: Set<MergeRequestAttentionMonitor.Item.ID> {
        Set((own + reviewed + otherMergeRequests).map(\.id))
            .union(proposals.compactMap(\.target.mergeRequestID))
            .union(otherTodos.compactMap(\.mergeRequestID))
    }
    private struct ReviewedMembership: Hashable {
        let id: MergeRequestAttentionMonitor.Item.ID
        let url: URL
    }
    private let reviewedMembership: Set<ReviewedMembership>
    private let ignoredTargets: Set<MRAutomationScope.Target>
    private let automation: AutomationSettings?
    private let grouping: MRBoardGrouping
    private let knownRequests: [MergeRequestAttentionMonitor.Item.ID: GitLabMergeRequest]

    init(own: [MergeRequestAttentionMonitor.Item], reviewed: [MergeRequestAttentionMonitor.Item],
         todos: [Todo], attention: [MergeRequestAttentionMonitor.Item],
         handoffs: [AssistantAutomationRunner.Handoff], host: String?, username: String?,
         intents: [MRTodoIntent] = [], routedTodoIDs: Set<Int> = [],
         ignoredTargets: Set<MRAutomationScope.Target> = [], humanAttention: UserAttentionSnapshot? = nil,
         pinnedCards: Set<BoardCardPin> = [], pipelineEvidence: [GitLabMergeRequest] = [],
         pipelineEvidenceCheckedAt: Date? = nil, preservedOrder: [MergeRequestAttentionMonitor.Item.ID: Int] = [:],
         automation: AutomationSettings? = nil, displayRequests: [GitLabMergeRequest] = [],
         grouping: MRBoardGrouping = .withoutAutomation,
         completions: [MergeRequestLifecycleLedger.CompletionReceipt] = [],
         hiddenReviewNotifications: [HiddenReview] = [],
         currentRows: [MergeRequestAttentionMonitor.Item.ID: MRCurrentRowProjection] = [:],
         automaticMerges: Set<MergeRequestAttentionMonitor.Item.ID> = [],
         attentionPresentations: [MergeRequestAttentionMonitor.Item.ID: MergeRequestAttentionMonitor.ItemPresentation] = [:],
         assignmentsAreAuthoritative: Bool = false,
         newReviewAssignments: [MergeRequestAttentionMonitor.Item.ID: Date] = [:],
         treatAssignedMergeRequestsAsOwn: Bool = true) {
        let listedReviewMembership = Set(reviewed.map { ReviewedMembership(id: $0.id, url: $0.url) })
        reviewedMembership = listedReviewMembership
        self.ignoredTargets = ignoredTargets
        self.automation = automation
        self.grouping = grouping
        self.completions = completions.filter { receipt in
            guard let iid = receipt.target.iid, iid > 0 else { return false }
            return receipt.target.host == host && receipt.target.username == username
                && receipt.target.projectID > 0 && (receipt.kind == .merged || receipt.kind == .closed)
                && receipt.url.isGitLabMergeRequest(host: receipt.target.host, iid: iid)
        }
        self.hiddenReviewNotifications = hiddenReviewNotifications.filter { review in
            review.target.host == host && review.target.username == username
                && ignoredTargets.contains(review.target) && review.inboxNotification != nil
        }
        let validatedDisplay = displayRequests.filter { request in
            guard let host, let username, !username.isEmpty, request.projectID > 0, request.iid > 0 else { return false }
            return request.webURL.isGitLabMergeRequest(host: host, iid: request.iid)
        }
        knownRequests = Dictionary((validatedDisplay + (own + reviewed + attention).compactMap(\.mergeRequest)).map {
            (MergeRequestAttentionMonitor.Item.ID(projectID: $0.projectID, iid: $0.iid), $0)
        }, uniquingKeysWith: { first, _ in first })
        func target(for todo: Todo) -> MRAutomationScope.Target? {
            guard let host, let username, todo.targetType == .mergeRequest,
                  let iid = todo.target.iid, iid > 0, todo.project.id > 0,
                  todo.targetURL.gitLabTodoMergeRequestURL(host: host, iid: iid) != nil else { return nil }
            return .mergeRequest(host: host, username: username, projectID: todo.project.id, iid: iid)
        }
        func recognized(_ todo: Todo) -> Bool {
            guard let username else { return false }
            return MRTodoIntent.kind(for: todo, username: username) != nil
        }
        let accountIntents = intents.filter { $0.target.host == host && $0.target.username == username }
        let remaining = todos.filter { todo in
            guard !routedTodoIDs.contains(todo.id) else { return false }
            return target(for: todo).map { !ignoredTargets.contains($0) } ?? true
        }
        func sameMergeRequest(_ left: MergeRequestAttentionMonitor.Item, _ right: MergeRequestAttentionMonitor.Item) -> Bool {
            guard left.id == right.id, let host else { return false }
            return left.url.isGitLabMergeRequest(host: host, iid: left.id.iid)
                && right.url.isGitLabMergeRequest(host: host, iid: right.id.iid)
        }
        let humanAttentionIDs = humanAttention.map { Set($0.items.map(\.id)) }
        func row(_ original: MergeRequestAttentionMonitor.Item) -> Row {
            let valid = host.map { original.url.isGitLabMergeRequest(host: $0, iid: original.id.iid) } == true
            let projection = currentRows[original.id] ?? MRCurrentRowProjection(evidence: attention.first { sameMergeRequest($0, original) } ?? original,
                catalog: original, username: username, presentation: attentionPresentations[original.id],
                treatAssignedMergeRequestsAsOwn: treatAssignedMergeRequestsAsOwn)
            let item = projection.item
            var presented = projection.presentation
            let jobs = handoffs.filter {
                !$0.isObsoleteReminder && valid && $0.key.work.host == host && $0.key.username == username
                    && $0.key.work.projectID == item.id.projectID && $0.key.work.iid == item.id.iid
            }
            let newest = jobs.max { $0.createdAt < $1.createdAt }
            let displayed = projection.catalog.facts.request ?? item.mergeRequest
            let evidence = pipelineEvidence.first { $0.projectID == item.id.projectID && $0.iid == item.id.iid }
            let details = PipelineJobReconciliation.matchingDetails(displayed, details: evidence,
                checkedAt: pipelineEvidenceCheckedAt, job: newest)
            let current = details ?? displayed
            let relevant = AssistantJobExecution.relevantJobs(in: jobs, currentRequest: current)
            // A retired diagnosis remains in history, but must not cover an independent stopped run.
            let latest = relevant.latest ?? newest
            let clearedPipelineFailure = projection.evidenceMatchesCatalogContext && !relevant.obsoletePipelineJobIDs.isEmpty
                && current?.detailedMergeStatus != .ciMustPass
                && current?.headPipeline.map { PipelineJobReconciliation.clearsFailure($0.status) } == true
            if clearedPipelineFailure { presented.hide([.failedPipeline]) }
            let currentIntents = accountIntents.filter {
                valid && $0.target.host == host && $0.target.username == username
                    && $0.target.projectID == item.id.projectID && $0.target.iid == item.id.iid
            }.sorted { $0.updatedAt > $1.updatedAt }
            let actionKey = "\(host ?? "")/\(username ?? "")/mr/\(item.id.projectID)/\(item.id.iid)"
            presented.humanActionRequired = humanAttentionIDs?.contains(actionKey)
            let target = host.flatMap { host in username.map {
                MRAutomationScope.Target.mergeRequest(host: host, username: $0, projectID: item.id.projectID, iid: item.id.iid)
            } }
            let waiting = automation.map { configuration in
                listedReviewMembership.contains(.init(id: item.id, url: item.url))
                    && latest == nil && item.drafts.isEmpty
                    && item.reviewingProgress != .current
                    && (item.reviewingActivity?.publishedCommentCount ?? 0) == 0
                    && target.map { configuration.waitsForReviewStart(on: projection.catalog.facts.request, target: $0) } == true
            } ?? false
            let assignmentClaimState: MRAutomationScope.AssignmentClaimState? = if let automation, automation.hasEnabledAutomation,
                let target, let request = projection.catalog.facts.request {
                automation.scope.assignmentClaimState(for: request, target: target)
            } else { nil }
            var result = Row(item: item, latestJob: latest, intents: currentIntents, attentionPresentation: presented,
                pipelineEvidence: newest == nil ? evidence : details, pipelineEvidenceCheckedAt: pipelineEvidenceCheckedAt,
                obsoletePipelineJobIDs: relevant.obsoletePipelineJobIDs, clearedPipelineFailure: clearedPipelineFailure,
                catalog: projection.catalog,
                evidenceMatchesCatalogContext: projection.evidenceMatchesCatalogContext,
                isEligibleForAutomaticMerge: automaticMerges.contains(item.id),
                newReviewAssignedAt: newReviewAssignments[item.id], waitsForReviewStart: waiting,
                assignmentClaimState: assignmentClaimState, treatAssignedMergeRequestsAsOwn: treatAssignedMergeRequestsAsOwn)
            // A previous owner's check must not suppress a current retry or leave the card busy.
            if presented.authorFeedbackStatus?.readOnlyReconciliation == true,
               target.map({ result.ownsReconciliation(for: $0) }) != true {
                result.attentionPresentation?.hideReadOnlyReconciliation()
            }
            return result
        }
        let originalListed = own + reviewed
        let orphanIntents = accountIntents.filter { intent in
            intent.grantsManagement && intent.state != .completed && !ignoredTargets.contains(intent.target)
                && !originalListed.contains { $0.id.projectID == intent.target.projectID && $0.id.iid == intent.target.iid
                    && $0.url.isGitLabMergeRequest(host: intent.target.host, iid: $0.id.iid) }
        }
        var orphanRows: [MergeRequestAttentionMonitor.Item] = []
        for intent in orphanIntents where !orphanRows.contains(where: { $0.id.projectID == intent.target.projectID && $0.id.iid == intent.target.iid }) {
            let request = intent.request
            orphanRows.append(.init(id: .init(projectID: request.projectID, iid: request.iid), title: request.title,
                url: request.webURL, mergeRequest: request,
                isAuthored: request.isOwned(by: username ?? "", includingAssignee: treatAssignedMergeRequestsAsOwn)))
        }
        let ownRows = own + orphanRows.filter(\.isAuthored)
        let reviewedRows = assignmentsAreAuthoritative ? reviewed : reviewed + orphanRows.filter { !$0.isAuthored }
        self.own = Self.ordered(ownRows.map(row), host: host, username: username, pinnedCards: pinnedCards, preservedOrder: preservedOrder, automation: automation, grouping: grouping)
        self.reviewed = Self.ordered(reviewedRows.map(row), draftsLast: true, host: host, username: username, pinnedCards: pinnedCards, preservedOrder: preservedOrder, automation: automation, grouping: grouping)
        let listed = ownRows + reviewedRows
        otherMergeRequests = Self.ordered(attention.filter { candidate in
            guard !listed.contains(where: { sameMergeRequest($0, candidate) }) else { return false }
            guard let host, let username else { return true }
            return !ignoredTargets.contains(.init(host: host, username: username,
                projectID: candidate.id.projectID, iid: candidate.id.iid))
        }.map(row), host: host, username: username, pinnedCards: pinnedCards, preservedOrder: preservedOrder, automation: automation, grouping: grouping)
        var grouped: [Proposal] = []
        if let host, let username {
            for row in otherMergeRequests where row.item.url.isGitLabMergeRequest(host: host, iid: row.item.id.iid) {
                grouped.append(.init(target: .mergeRequest(host: host, username: username, projectID: row.item.id.projectID, iid: row.item.id.iid),
                    title: row.item.title, url: row.item.url, item: row.item, todos: [], intents: row.intents))
            }
        }
        var unknown: [Todo] = []
        for todo in remaining {
            guard recognized(todo), let target = target(for: todo), let iid = target.iid,
                  let canonical = todo.targetURL.gitLabTodoMergeRequestURL(host: target.host, iid: iid)
            else { unknown.append(todo); continue }
            // A managed MR's raw event remains readable until live routing accepts it.
            guard !listed.contains(where: { $0.id.projectID == target.projectID && $0.id.iid == target.iid
                && $0.url.isGitLabMergeRequest(host: target.host, iid: $0.id.iid) }) else {
                unknown.append(todo)
                continue
            }
            if let index = grouped.firstIndex(where: { $0.target == target }) {
                grouped[index].todos.append(todo)
            } else {
                grouped.append(.init(target: target, title: todo.displayTitle, url: canonical, item: nil, todos: [todo], intents: []))
            }
        }
        for index in grouped.indices {
            let target = grouped[index].target
            grouped[index].latestJob = handoffs.filter {
                !$0.isObsoleteReminder && $0.key.work.host == target.host && $0.key.username == target.username
                    && $0.key.work.projectID == target.projectID && $0.key.work.iid == target.iid
            }.max { $0.createdAt < $1.createdAt }
        }
        proposals = Self.pinnedFirst(grouped, pins: pinnedCards) { proposal in
            BoardCardPin.mergeRequest(host: proposal.target.host, username: proposal.target.username,
                projectID: proposal.target.projectID, iid: proposal.target.iid ?? 0)
        }
        otherTodos = unknown
    }

    func preservingOrder(_ positions: [MergeRequestAttentionMonitor.Item.ID: Int], host: String?, username: String?,
                         pinnedCards: Set<BoardCardPin>) -> Self {
        guard !positions.isEmpty else { return self }
        return .init(reordering: self,
            own: Self.ordered(own, host: host, username: username, pinnedCards: pinnedCards,
                preservedOrder: positions, automation: automation, grouping: grouping),
            reviewed: Self.ordered(reviewed, draftsLast: true, host: host, username: username, pinnedCards: pinnedCards,
                preservedOrder: positions, automation: automation, grouping: grouping),
            otherMergeRequests: Self.ordered(otherMergeRequests, host: host, username: username, pinnedCards: pinnedCards,
                preservedOrder: positions, automation: automation, grouping: grouping))
    }

    var manualOrderEntries: [MRBoardManualOrder.Entry] {
        own.compactMap(\.manualOrderEntry) + reviewed.compactMap(\.manualOrderEntry)
    }

    func applyingManualOrder(_ order: MRBoardManualOrder, host: String, username: String,
                             pinnedCards: Set<BoardCardPin>, newReviews: Set<MRAutomationScope.Target> = []) -> Self {
        guard let automation else { return self }
        return .init(reordering: self, own: ordered(own, reviewing: false),
            reviewed: ordered(reviewed, reviewing: true), otherMergeRequests: otherMergeRequests)

        func ordered(_ rows: [Row], reviewing: Bool) -> [Row] {
            var fixed: [Row] = []
            var movable: [MRAutomationScope.Target: Row] = [:]
            for var row in rows {
                guard let request = row.displayRequest, request.isOpen,
                      row.displayURL.isGitLabMergeRequest(host: host, iid: row.id.iid),
                      let pin = BoardCardPin.mergeRequest(host: host, username: username,
                          projectID: row.id.projectID, iid: row.id.iid) else {
                    fixed.append(row)
                    continue
                }
                let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: row.id.projectID, iid: row.id.iid)
                let enabled = automation.hasEnabledAutomation && automation.scope.resolve(target, isDraft: row.isDraft).active
                row.manualOrderEntry = .init(target: target,
                    group: .init(reviewing: reviewing, automationEnabled: enabled, pinned: pinnedCards.contains(pin)),
                    needsAttention: row.needsAttention, isNew: reviewing && newReviews.contains(target))
                movable[target] = row
            }
            let ranks = order.ranked(movable.values.compactMap(\.manualOrderEntry))
            return fixed + ranks.compactMap { movable[$0.target] }
        }
    }

    private init(reordering original: Self, own: [Row], reviewed: [Row], otherMergeRequests: [Row]) {
        self.own = own
        self.reviewed = reviewed
        self.otherMergeRequests = otherMergeRequests
        proposals = original.proposals
        otherTodos = original.otherTodos
        completions = original.completions
        hiddenReviewNotifications = original.hiddenReviewNotifications
        reviewedMembership = original.reviewedMembership
        ignoredTargets = original.ignoredTargets
        automation = original.automation
        grouping = original.grouping
        knownRequests = original.knownRequests
    }

    func isReviewed(_ item: MergeRequestAttentionMonitor.Item) -> Bool {
        reviewedMembership.contains(.init(id: item.id, url: item.url))
    }

    /// An open Details selection may outlive a host change; numeric MR IDs alone are insufficient.
    func row(matching item: MergeRequestAttentionMonitor.Item, host: String?, username: String?) -> Row? {
        guard let host, let username, !username.isEmpty,
              let url = item.url.gitLabTodoMergeRequestURL(host: host, iid: item.id.iid) else { return nil }
        return (own + reviewed + otherMergeRequests).first {
            $0.id == item.id && $0.item.url.gitLabTodoMergeRequestURL(host: host, iid: item.id.iid) == url
        }
    }

    struct OtherCard: Identifiable {
        enum Content {
            case proposal(Proposal)
            case todo(Todo)
            case job(AssistantAutomationRunner.Handoff)
            case completion(MergeRequestLifecycleLedger.CompletionReceipt)
            case hiddenReview(HiddenReview, HiddenReview.InboxNotification)
        }
        let id: BoardCardPin
        let content: Content
        var activityGroup: MRBoardActivity.Group = .regular
    }

    /// One identity per card, including proposals with a matching agent run.
    func otherCards(jobs: [AssistantAutomationRunner.Handoff], host: String?, username: String?,
                    pinnedCards: Set<BoardCardPin>) -> [OtherCard] {
        guard let host, let username else { return [] }
        var cards = proposals.compactMap { proposal -> OtherCard? in
            guard proposal.target.host == host, proposal.target.username == username,
                  let pin = BoardCardPin.mergeRequest(host: host, username: username,
                      projectID: proposal.target.projectID, iid: proposal.target.iid ?? 0) else { return nil }
            return .init(id: pin, content: .proposal(proposal))
        }
        cards += otherTodos.compactMap { todo in
            BoardCardPin.todo(host: host, username: username, id: todo.id).map { .init(id: $0, content: .todo(todo)) }
        }
        let completionCards = completions.filter { $0.target.host == host && $0.target.username == username }.map { receipt in
            (receipt.observedAt, OtherCard(id: .init(host: host, username: username, item: .completion(receipt.id)),
                content: .completion(receipt)))
        }
        let hiddenCards = hiddenReviewNotifications.compactMap { review -> (Date, OtherCard)? in
            guard review.target.host == host, review.target.username == username, let notice = review.inboxNotification else { return nil }
            return (notice.observedAt, OtherCard(id: .init(host: host, username: username, item: .hiddenReviewNotification(notice.id)),
                content: .hiddenReview(review, notice)))
        }
        cards += (completionCards + hiddenCards).sorted { $0.0 > $1.0 }.map(\.1)
        let rows = own + reviewed + otherMergeRequests
        let accountJobs = jobs.filter { job in
            !job.isObsoleteReminder && job.key.work.host == host && job.key.username == username
        }
        let jobsByWork = Dictionary(grouping: accountJobs, by: \.key.work)
        let newestByWork: [AssistantAutomationRunner.Handoff] = jobsByWork.values.compactMap { runs in
            runs.max { $0.createdAt < $1.createdAt }
        }
        let latestJobs = newestByWork.sorted { lhs, rhs in
            if lhs.createdAt == rhs.createdAt {
                return lhs.id.uuidString < rhs.id.uuidString
            }
            return lhs.createdAt > rhs.createdAt
        }
        for job in latestJobs {
            let target = MRAutomationScope.Target.mergeRequest(host: host, username: username, projectID: job.key.work.projectID, iid: job.key.work.iid)
            guard !ignoredTargets.contains(target),
                  job.execution?.state.isActive == true || Row.jobNeedsAttention(job.execution?.state),
                  !rows.contains(where: { $0.item.id.projectID == target.projectID && $0.item.id.iid == target.iid
                      && $0.item.url.isGitLabMergeRequest(host: host, iid: job.key.work.iid) }),
                  !proposals.contains(where: { $0.target == target && $0.latestJob != nil }),
                  let pin = BoardCardPin.mergeRequest(host: host, username: username,
                      projectID: job.key.work.projectID, iid: job.key.work.iid) else { continue }
            cards.append(.init(id: pin, content: .job(job)))
        }
        for index in cards.indices {
            cards[index].activityGroup = activityGroup(for: cards[index].content, host: host, username: username)
        }
        let pinned = Self.pinnedFirst(cards, pins: pinnedCards) { $0.id }
        guard automation != nil else { return pinned }
        return pinned.enumerated().sorted {
            ($0.element.activityGroup.rawValue, $0.offset) < ($1.element.activityGroup.rawValue, $1.offset)
        }.map(\.element)
    }

    func displayRequest(projectID: Int, iid: Int, url: URL) -> GitLabMergeRequest? {
        guard let request = knownRequests[.init(projectID: projectID, iid: iid)], request.webURL == url else { return nil }
        return request
    }

    private func activityGroup(for content: OtherCard.Content, host: String, username: String) -> MRBoardActivity.Group {
        guard let automation else { return .regular }
        let target: MRAutomationScope.Target
        let isDraft: Bool
        let finished: Bool
        switch content {
        case .completion, .hiddenReview: return .regular
        case .proposal(let proposal):
            target = proposal.target
            let request = displayRequest(projectID: target.projectID, iid: target.iid ?? 0, url: proposal.url)
            isDraft = proposal.isDraft(using: request)
            finished = MergeRequestFinishedState(request ?? proposal.item?.mergeRequest) != nil
        case .todo(let todo):
            guard todo.targetType == .mergeRequest, let iid = todo.target.iid,
                  let url = todo.targetURL.gitLabTodoMergeRequestURL(host: host, iid: iid) else { return .regular }
            target = .mergeRequest(host: host, username: username, projectID: todo.project.id, iid: iid)
            let request = displayRequest(projectID: target.projectID, iid: iid, url: url)
            isDraft = request?.isDraft(fallback: todo.isDraft) ?? todo.isDraft
            finished = MergeRequestFinishedState(request) != nil
        case .job(let job):
            target = .mergeRequest(host: host, username: username, projectID: job.key.work.projectID, iid: job.key.work.iid)
            let request = knownRequests[.init(projectID: target.projectID, iid: target.iid ?? 0)]
            if let url = job.mergeRequestURL {
                guard url.isGitLabMergeRequest(host: host, iid: job.key.work.iid),
                      request == nil || request?.webURL == url else { return .regular }
            }
            isDraft = request?.isDraft == true
            finished = MergeRequestFinishedState(request) != nil
        }
        guard target.projectID > 0, let iid = target.iid, iid > 0,
              target.host == host, target.username == username else { return .regular }
        return MRBoardActivity(automation: automation, target: target, isDraft: isDraft, isFinished: finished, grouping: grouping).group
    }

    private static func ordered(_ rows: [Row], draftsLast: Bool = false, host: String?, username: String?,
                                pinnedCards: Set<BoardCardPin>,
                                preservedOrder: [MergeRequestAttentionMonitor.Item.ID: Int], automation: AutomationSettings?,
                                grouping: MRBoardGrouping) -> [Row] {
        func isPinned(_ row: Row) -> Bool {
            guard let host, row.item.url.isGitLabMergeRequest(host: host, iid: row.id.iid),
                  let pin = BoardCardPin.mergeRequest(host: host, username: username,
                      projectID: row.id.projectID, iid: row.id.iid) else { return false }
            return pinnedCards.contains(pin)
        }
        func isFinished(_ row: Row) -> Bool {
            row.displayRequest.map { [.merged, .closed].contains($0.state) } == true
        }
        func activityRank(_ row: Row) -> Int {
            guard let automation, let host, let username else { return 0 }
            let target: MRAutomationScope.Target? = row.id.projectID > 0 && row.id.iid > 0
                && row.item.url.isGitLabMergeRequest(host: host, iid: row.id.iid)
                ? .mergeRequest(host: host, username: username, projectID: row.id.projectID, iid: row.id.iid) : nil
            return MRBoardActivity(automation: automation, target: target,
                isDraft: row.isDraft, isFinished: isFinished(row), grouping: grouping).group.rawValue
        }
        func isCloseToMerge(_ row: Row) -> Bool {
            row.evidenceMatchesCatalogContext && row.presented.isCloseToMerge && row.displayItem.isCloseToMerge
        }
        func attentionRank(_ row: Row) -> Int {
            let closeToMerge = isCloseToMerge(row)
            if closeToMerge && !row.isEligibleForAutomaticMerge { return 0 }
            if row.needsAttention { return 1 }
            return closeToMerge ? 2 : 3
        }
        let normal = rows.enumerated().sorted {
            (isFinished($0.element) ? 0 : 1, activityRank($0.element), isPinned($0.element) ? 0 : 1,
             automation?.hasEnabledAutomation != true && draftsLast && $0.element.isDraft ? 1 : 0,
             attentionRank($0.element), $0.offset)
                < (isFinished($1.element) ? 0 : 1, activityRank($1.element), isPinned($1.element) ? 0 : 1,
                   automation?.hasEnabledAutomation != true && draftsLast && $1.element.isDraft ? 1 : 0,
                   attentionRank($1.element), $1.offset)
        }.map(\.element)
        let finished = normal.filter(isFinished)
        let active = normal.filter { !isFinished($0) }
        if automation != nil {
            let regular = active.filter { activityRank($0) == MRBoardActivity.Group.regular.rawValue }
            let inactive = active.filter { activityRank($0) != MRBoardActivity.Group.regular.rawValue }
            return finished + restorePositions(regular, offset: 0) + restorePositions(inactive, offset: regular.count)
        }
        return finished + restorePositions(active, offset: 0)

        func restorePositions(_ group: [Row], offset: Int) -> [Row] {
            // Retained positions cannot move ready MRs ahead of pins or auto-merge ahead of attention.
            let hasAutomaticMerge = group.contains { $0.isEligibleForAutomaticMerge && isCloseToMerge($0) }
            let leadingCount = group.contains(where: isCloseToMerge) ? group.prefix {
                isPinned($0) || isCloseToMerge($0) || (hasAutomaticMerge && $0.needsAttention)
            }.count : 0
            let leading = group.prefix(leadingCount)
            let remaining = group.dropFirst(leadingCount)
            let latched = remaining.enumerated().filter { preservedOrder[$0.element.id] != nil }.sorted {
                (preservedOrder[$0.element.id] ?? 0, $0.offset) < (preservedOrder[$1.element.id] ?? 0, $1.offset)
            }.map(\.element)
            var result = Array(leading) + remaining.filter { preservedOrder[$0.id] == nil }
            for row in latched {
                result.insert(row, at: min(max(leadingCount, (preservedOrder[row.id] ?? 0) - offset), result.count))
            }
            return result
        }
    }

    private static func pinnedFirst<Element>(_ values: [Element], pins: Set<BoardCardPin>,
                                              identity: (Element) -> BoardCardPin?) -> [Element] {
        values.enumerated().sorted {
            (identity($0.element).map { pins.contains($0) } == true ? 0 : 1, $0.offset)
                < (identity($1.element).map { pins.contains($0) } == true ? 0 : 1, $1.offset)
        }.map(\.element)
    }
}
