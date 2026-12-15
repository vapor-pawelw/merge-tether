import Foundation
import MergeTetherRemote

typealias CodeHost = MergeTetherRemote.CodeHost
typealias GitHubCommentKind = MergeTetherRemote.GitHubCommentKind

// Existing callers and imported records use the original GitLab vocabulary.
// New service boundaries use the same domain types on both hosts.
typealias GlabError = CodeHostError
typealias GitLabAccountIdentity = CodeHostAccount
typealias GitLabAccountSession = CodeHostSession
typealias GitLabMergeRequestID = ChangeRequestID
typealias GitLabAuthenticatedUser = CodeHostUser
typealias GitLabMergeRequest = ChangeRequest
typealias GitLabMergeRequestReviewer = ChangeReviewer
typealias GitLabMergeRequestApprovalState = ReviewApprovalState
typealias GitLabMergeRequestApprovalCounts = ReviewApprovalCounts
typealias GitLabMergeRequestDiscussion = ReviewDiscussion
typealias GitLabWorkflowUser = WorkflowUser
typealias GitLabDraftNote = ReviewDraft
typealias GitLabPipelineJob = PipelineJob
typealias GitLabPipelineStatus = PipelineStatus
typealias GitLabReviewerState = ReviewerState
typealias GitLabMergeRequestState = ChangeRequestState
typealias GitLabDetailedMergeStatus = DetailedMergeStatus
typealias GitLabReviewDiff = ReviewDiff
typealias GitLabMergeActionPolicy = MergeActionPolicy
typealias GitLabMRDependencySnapshot = ChangeDependencySnapshot
typealias MRGitLabActivity = ChangeActivity

extension CodeHost {
    static let defaultGitHubHost = "github.com"

    func evidenceBlock(_ text: String) -> String {
        let tag = name.lowercased() + "-evidence"
        return "\n\n<\(tag)>\n" + text + "\n</\(tag)>"
    }
}
