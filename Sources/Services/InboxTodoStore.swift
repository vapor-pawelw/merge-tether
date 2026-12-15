import Foundation
import Observation

/// Account-scoped inbox state. The monitor coordinates MR routing and automation after a successful read.
@MainActor @Observable
final class InboxTodoStore {
    enum AcknowledgementResult {
        case acknowledged, notStarted, uncertain
    }

    struct Fetch {
        let host: String?
        let username: String?
        let revision: UInt64
        let result: Result<CodeHostInbox, GlabError>
    }

    let glab: GlabService
    private let settings: SettingsManager
    private(set) var allTodos: [Todo] = []
    var lastError: GlabError?
    private var actionFailure: (revision: UInt64, error: GlabError)?
    var lastActionError: GlabError? {
        guard let actionFailure, actionFailure.revision == glab.accountRevision else { return nil }
        return actionFailure.error
    }
    private var lastAcceptedAt: Date?
    var lastRefresh: Date? { isBoundToCurrentAccount ? lastAcceptedAt : nil }
    private(set) var isLoading = false
    var hasCompletedFirstFetch: Bool { lastAcceptedAt != nil }
    private(set) var host: String?
    private(set) var username: String?
    private(set) var accountRevision: UInt64?
    private var optimisticallyDone: Set<Todo.FeedbackIdentity> = []
    @ObservationIgnored private var guardedAcknowledgements: Set<Todo.FeedbackIdentity> = []
    private var pendingMarkDoneTask: Task<Void, Never>?
    private(set) var undoableTodo: Todo?
    static let undoWindow: Duration = .seconds(4)
    private var acknowledgedDuringFetch: Set<Todo.FeedbackIdentity> = []
    @ObservationIgnored var onAcknowledged: ((Int) -> Void)?

    init(settings: SettingsManager, glab: GlabService) {
        self.settings = settings
        self.glab = glab
    }

    var visibleTodos: [Todo] {
        allTodos.filter { !optimisticallyDone.contains($0.feedbackIdentity) }.sorted { $0.createdAt > $1.createdAt }
    }

    var isBoundToCurrentAccount: Bool {
        guard let currentHost = glab.resolvedHost, let currentUsername = glab.currentUsername else { return false }
        return host == currentHost && username == currentUsername && accountRevision == glab.accountRevision
    }

    var currentAccountTodos: [Todo] {
        isBoundToCurrentAccount ? visibleTodos : []
    }

    private func containsCurrentEvent(_ todo: Todo) -> Bool {
        isBoundToCurrentAccount && allTodos.contains { $0.feedbackIdentity == todo.feedbackIdentity }
    }

    func isPending(_ todo: Todo) -> Bool {
        !optimisticallyDone.contains(todo.feedbackIdentity) && containsCurrentEvent(todo)
    }

    @discardableResult func beginRefresh() -> Bool {
        guard !isLoading else { return false }
        isLoading = true
        return true
    }

    func finishRefresh() {
        isLoading = false
        acknowledgedDuringFetch.removeAll()
    }

    /// A stale response must not replace the inbox after any account-epoch transition.
    func fetch() async -> Fetch? {
        guard !Task.isCancelled else { return nil }
        let username = glab.currentUsername
        let host = username == nil ? nil : glab.resolvedHost
        let revision = glab.accountRevision
        let result = await glab.api.fetchInbox(host: host)
        guard !Task.isCancelled, glab.accountRevision == revision, glab.currentUsername == username,
              username == nil || glab.resolvedHost == host else { return nil }
        let acknowledged = accountRevision == revision ? acknowledgedDuringFetch : []
        return Fetch(host: host, username: username, revision: revision,
            result: result.map { fetched in
                .init(todos: fetched.todos.filter { !acknowledged.contains($0.feedbackIdentity) }, excludedIDs: fetched.excludedIDs)
            })
    }

    /// Keep the still-selected part of the last successful inbox available
    /// while a new scope loads, including if its first refresh fails.
    func boardSourcesDidChange(from previousRevision: UInt64) {
        let filter = glab.boardFilter
        let previousDate = lastAcceptedAt
        let sameLogin = host == glab.resolvedHost && username == glab.currentUsername && accountRevision == previousRevision
        allTodos = sameLogin ? visibleTodos.filter { filter.includes(path: $0.project.pathWithNamespace) } : []
        guard !allTodos.isEmpty else { return }
        bindAccount(host: host, username: username, revision: glab.accountRevision)
        lastAcceptedAt = previousDate
    }

    func bindAccount(host: String?, username: String?, revision: UInt64) {
        if accountRevision != revision {
            // To-do IDs can be reused across accounts, including a new session on the same host.
            undoMarkDone()
            optimisticallyDone.removeAll()
            guardedAcknowledgements.removeAll()
            acknowledgedDuringFetch.removeAll()
            lastAcceptedAt = nil
        }
        self.host = host
        self.username = username
        accountRevision = revision
    }

    func accept(_ todos: [Todo]) {
        if let undoableTodo, !todos.contains(where: { $0.feedbackIdentity == undoableTodo.feedbackIdentity }) {
            undoMarkDone()
        }
        allTodos = todos
        lastError = nil
        lastAcceptedAt = Date()
    }

    func reportActionFailure(_ error: GlabError) {
        actionFailure = (glab.accountRevision, error)
    }

    func dismissActionFailure() {
        actionFailure = nil
    }

    func acknowledge(_ ids: Set<Int>, from snapshot: [Todo]? = nil) {
        guard !ids.isEmpty, accountRevision == glab.accountRevision else { return }
        // GitLab can update a pending to-do in place. A response for the old event must
        // neither remove the new one nor filter it out of an overlapping read.
        let accepted = Set((snapshot ?? allTodos).filter { ids.contains($0.id) }.map(\.feedbackIdentity))
        allTodos.removeAll { accepted.contains($0.feedbackIdentity) }
        if isLoading { acknowledgedDuringFetch.formUnion(accepted) }
    }

    func markDone(_ todo: Todo, automatically: Bool) async {
        guard containsCurrentEvent(todo), !guardedAcknowledgements.contains(todo.feedbackIdentity),
              optimisticallyDone.insert(todo.feedbackIdentity).inserted else { return }
        _ = await performMarkDone(todo, automatically: automatically)
    }

    func acknowledgeVisibleTodo(_ todo: Todo, shouldProceed: @escaping @MainActor @Sendable () -> Bool) async -> AcknowledgementResult {
        // Keep the card visible while the write is pending so admission can recheck the Inbox.
        let revision = accountRevision
        guard isPending(todo), guardedAcknowledgements.insert(todo.feedbackIdentity).inserted else { return .notStarted }
        defer { if accountRevision == revision { guardedAcknowledgements.remove(todo.feedbackIdentity) } }
        return await performMarkDone(todo, automatically: false, shouldProceed: shouldProceed)
    }

    /// Preserve the current pending action before replacing the single undo slot.
    func markDoneWithUndo(_ todo: Todo) {
        guard isPending(todo), !guardedAcknowledgements.contains(todo.feedbackIdentity) else { return }
        commitPendingMarkDone()
        optimisticallyDone.insert(todo.feedbackIdentity)
        undoableTodo = todo
        pendingMarkDoneTask = Task { [weak self] in
            try? await Task.sleep(for: Self.undoWindow)
            guard !Task.isCancelled else { return }
            self?.commitPendingMarkDone()
        }
    }

    func undoMarkDone() {
        guard let todo = undoableTodo else { return }
        pendingMarkDoneTask?.cancel()
        pendingMarkDoneTask = nil
        undoableTodo = nil
        optimisticallyDone.remove(todo.feedbackIdentity)
    }

    private func commitPendingMarkDone() {
        guard let todo = undoableTodo else { return }
        pendingMarkDoneTask?.cancel()
        pendingMarkDoneTask = nil
        undoableTodo = nil
        let revision = accountRevision
        Task {
            guard accountRevision == revision else { return }
            _ = await performMarkDone(todo, automatically: false)
        }
    }

    private func performMarkDone(_ todo: Todo, automatically: Bool,
                                 shouldProceed: @escaping @MainActor @Sendable () -> Bool = { true }) async -> AcknowledgementResult {
        guard let revision = accountRevision, containsCurrentEvent(todo),
              !automatically || settings.automaticPublicWritesAllowed else {
            optimisticallyDone.remove(todo.feedbackIdentity)
            return .notStarted
        }
        let host = self.host
        let username = glab.currentUsername
        var authorizationRejected = false
        let result = await glab.markAsDone(id: todo.id, host: host, event: todo) {
            let allowed = !Task.isCancelled && self.host == host && self.username == username
                && self.glab.currentUsername == username && self.accountRevision == revision
                && self.glab.accountRevision == revision && (!automatically || self.settings.automaticPublicWritesAllowed)
                && self.containsCurrentEvent(todo) && shouldProceed()
            authorizationRejected = !allowed
            return allowed
        }
        if accountRevision == revision { optimisticallyDone.remove(todo.feedbackIdentity) }
        if authorizationRejected { return .notStarted }
        guard self.host == host, glab.currentUsername == username, glab.accountRevision == revision else { return .uncertain }
        if case .failure(let error) = result, !error.isNotFound {
            reportActionFailure(error)
            Log.monitor.error("Mark-as-done failed for \(todo.id, privacy: .public): \(String(describing: error), privacy: .private)")
            return .uncertain
        }
        guard !allTodos.contains(where: { $0.id == todo.id && $0.feedbackIdentity != todo.feedbackIdentity }) else { return .uncertain }
        acknowledge([todo.id], from: [todo])
        onAcknowledged?(todo.id)
        if glab.provider == .gitLab { settings.lastSeenTodoIDs.remove(todo.id) }
        if let host, let username {
            settings.pendingTodoAcknowledgements.remove(.init(host: host, username: username, todo: todo.feedbackIdentity))
        }
        settings.save()
        return .acknowledged
    }
}
