import Foundation

/// Last confirmed presentation only. This cache never grants an action or supplies GitLab proof.
@MainActor
struct ConfirmedAttentionSnapshot {
    struct Input {
        var account: GitLabAccountSession?
        var candidates: [UserAttentionSnapshot.Candidate] = []
        var checkingIDs: Set<String> = []
        var humanActions: [String: MRHumanAction] = [:]
    }
    private var account: GitLabAccountSession?
    private var confirmed: [String: [UserAttentionSnapshot.Candidate]] = [:]
    private(set) var humanActions: [String: MRHumanAction] = [:]
    private(set) var snapshot: UserAttentionSnapshot = .empty

    func matches(account: GitLabAccountSession?) -> Bool { account != nil && self.account == account }

    mutating func update(_ input: Input) {
        if account != input.account || input.account == nil {
            confirmed.removeAll()
            humanActions.removeAll()
            snapshot = .empty
        }
        account = input.account
        guard input.account != nil else { return }
        let groups = Dictionary(grouping: input.candidates, by: \.id)
        var changed = false
        for id in Set(confirmed.keys).subtracting(groups.keys) {
            confirmed.removeValue(forKey: id)
            humanActions.removeValue(forKey: id)
            changed = true
        }
        for (id, candidates) in groups where !input.checkingIDs.contains(id) {
            if confirmed[id] != candidates {
                confirmed[id] = candidates
                changed = true
            }
            humanActions[id] = input.humanActions[id]
        }
        if changed { snapshot = .init(candidates: confirmed.values.flatMap { $0 }) }
    }
}
