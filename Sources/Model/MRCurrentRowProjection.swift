import Foundation

/// Ephemeral join of a checked action envelope and separately observed catalog facts.
/// Context compatibility describes this join; it is never action authorization.
struct MRCurrentRowProjection {
    /// Display-only dependency values stay outside the attention record's stored catalog slice.
    struct Catalog {
        let facts: MRAttentionRecord.CatalogObservation
        let dependencies: MergeRequestDependencySummary?
        init(_ item: MergeRequestAttentionMonitor.Item) {
            facts = .init(item)
            dependencies = item.dependencies
        }
    }
    let item: MergeRequestAttentionMonitor.Item
    let presentation: MergeRequestAttentionMonitor.ItemPresentation
    let catalog: Catalog
    let evidenceMatchesCatalogContext: Bool

    init(evidence: MergeRequestAttentionMonitor.Item, catalog: MergeRequestAttentionMonitor.Item,
         username: String?, presentation: MergeRequestAttentionMonitor.ItemPresentation? = nil,
         treatAssignedMergeRequestsAsOwn: Bool = true) {
        let sameRequest = evidence.id == catalog.id
            && evidence.url.gitLabTodoMergeRequestURL(host: catalog.url.host ?? "", iid: evidence.id.iid)
                == catalog.url.gitLabTodoMergeRequestURL(host: catalog.url.host ?? "", iid: catalog.id.iid)
        self.catalog = .init(catalog)
        var value = evidence
        if sameRequest, let joined = MRAttentionRecord(evidence: evidence, catalog: catalog).matchingCatalogItem {
            evidenceMatchesCatalogContext = true
            value = joined
            value.dependencies = catalog.dependencies ?? evidence.dependencies
            value.isAuthored = catalog.isAuthored || catalog.mergeRequest?.isOwned(by: username ?? "",
                includingAssignee: treatAssignedMergeRequestsAsOwn) == true
        } else {
            evidenceMatchesCatalogContext = false
            // Retain A's private material without advertising its checked verdict as B's.
            value.approvalObservation = .unchecked
            value.reReviewFeedbackChecked = false
            value.manualMergeAvailable = false
            value.automaticDraftIDs = []
            value.aiReplyDecisions = [:]
            value.personalReplySources = [:]
            value.automaticPublicationPolicy = nil
            if !value.drafts.isEmpty { value.requiresDiscussionRecheck = true }
        }
        item = value
        self.presentation = presentation?.replacingEvidence(value, keepsMergeDecision: evidenceMatchesCatalogContext)
            ?? value.presentingVerifiedAuthorFeedback()
    }
}
