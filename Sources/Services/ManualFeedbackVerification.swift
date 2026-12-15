import Foundation

@MainActor enum MergeSubmissionFingerprint {
    static func configuration(_ settings: SettingsManager) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let automation = try encoder.encode(settings.automation)
        let decisions = try encoder.encode(settings.feedbackSuggestionDecisions)
        let optOuts = try settings.autoMergeOptOuts.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.sorted()
        return UserAttentionSnapshot.digest(String(decoding: automation, as: UTF8.self)
            + String(decoding: decisions, as: UTF8.self) + optOuts.joined(separator: "\n"))
    }
}

extension AutomationAssistant {
    var manualMergeVerificationDisclosure: LocalizedStringResource {
        .MergeActions.mergeActionsVerifyBeforeSubmit(String(localized: displayName))
    }
}

/// Explicit manual checks can run when background automation is off. They use the
/// same read-only verifier and never grant a coding job, push or publication.
@MainActor enum ManualFeedbackVerification {
    static let verifier: ReReviewCoordinator.Verify = {
        try await ReReviewVerifier.verify($0, assistant: $1, model: $2)
    }

    struct Verified: Sendable {
        let assessment: ReReviewAssessment
        let agentContextRevision: UUID?
    }

    static func assess(request: GitLabMergeRequest, discussions: [GitLabMergeRequestDiscussion],
                       user: GitLabAuthenticatedUser, host: String, settings: SettingsManager,
                       glab: GlabService, verify: @escaping ReReviewCoordinator.Verify = verifier) async throws -> Verified {
        let target = MRAutomationScope.Target.mergeRequest(host: host, username: user.username, projectID: request.projectID, iid: request.iid)
        let discussions = GitLabMergeRequestDiscussion.activeForReview(discussions)
        let own = GitLabMergeRequestDiscussion.ownReviewFindings(in: discussions, request: request, userID: user.id).compactMap(\.id).sorted()
        guard !own.isEmpty || discussions.flatMap(\.notes).contains(where: { $0.system != true && $0.author?.id != user.id }) else {
            return .init(assessment: .init(notes: []), agentContextRevision: settings.agentContextRevision(for: target))
        }
        let configuration = settings.automation
        guard let assistant = configuration.selectedAssistant else { throw ReReviewVerifier.VerificationError.unavailable }
        let model = configuration.assistant == .codex ? configuration.codexVerificationModel.rawValue : configuration.claudeVerificationModel.rawValue
        let session = EvidenceContext(account: user.account(on: host), accountRevision: glab.accountRevision)
        return try await settings.agentContextVerifications.run(for: target) { id in
            let revision = settings.agentContextRevision(for: target)
            @MainActor func current() -> Bool {
                !Task.isCancelled && session.binds(to: glab.evidenceAccountContext, policy: .accountSession)
                    && settings.automation == configuration && settings.agentContextRevision(for: target) == revision
            }
            guard current() else { throw CancellationError() }
            let diff = try await glab.api.rawDiff(projectID: request.projectID, iid: request.iid, host: host)
            guard current() else { throw CancellationError() }
            let input = ReReviewVerifier.Input(authorID: user.id, headSHA: request.sha ?? "", title: request.title,
                description: request.description, agentContext: settings.agentContextText(for: target),
                diff: String(decoding: diff, as: UTF8.self), discussions: discussions,
                target: .init(host: host, projectID: request.projectID, iid: request.iid, url: request.webURL, expectedUsername: user.username),
                semanticContextFingerprint: request.semanticContextDigest, thinking: configuration.verificationThinking,
                ignoredSuggestions: settings.feedbackSuggestionDecisions.applicable(in: discussions, for: target),
                excludedReplyAuthorIDs: settings.reviewParticipationPreferences.excludedIDs(host: host, username: user.username).sorted(),
                ownReviewFindingIDs: own.isEmpty ? nil : own,
                usagePurpose: .manualFeedback, usageCorrelationID: id)
            let assessment = try await verify(input, assistant, model)
            guard current() else { throw CancellationError() }
            return Verified(assessment: assessment, agentContextRevision: revision)
        }
    }
}
