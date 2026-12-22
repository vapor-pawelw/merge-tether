import Foundation
import MergeTetherRemote
import Testing
@testable import MergeTether

struct BoardRefreshStateTests {
    @Test func signedOutOrMissingAccountNeverLooksSynchronized() {
        #expect(GitLabMenuBarStatus(setupComplete: true, username: nil, authStatus: .notAuthenticated,
                                    refresh: .current, error: nil, catalogFailed: false) == .signedOut)
        #expect(GitLabMenuBarStatus(setupComplete: true, username: "cached", authStatus: .authenticated,
                                    refresh: .current, error: .notAuthenticated, catalogFailed: false) == .signedOut)
        #expect(GitLabMenuBarStatus(setupComplete: true, username: nil, authStatus: .unknown,
                                    refresh: .syncing, error: nil, catalogFailed: false) == .syncing)
    }

    @Test func staleCatalogsAndFailedInitialReadsRemainVisible() {
        #expect(GitLabMenuBarStatus(setupComplete: true, username: "reviewer", authStatus: .authenticated,
                                    refresh: .current, error: nil, catalogFailed: true) == .failed)
        #expect(GitLabMenuBarStatus(setupComplete: true, username: nil, authStatus: .unknown,
                                    refresh: .unavailable, error: .timedOut, catalogFailed: false) == .failed)
        #expect(GitLabMenuBarStatus(setupComplete: true, username: "reviewer", authStatus: .authenticated,
                                    refresh: .current, error: nil, catalogFailed: false) == .current)
    }

    @Test func setupAndDefaultHostHaveDistinctRecoveryPaths() {
        #expect(GitLabMenuBarStatus(setupComplete: false, username: nil, authStatus: .unknown,
                                    refresh: .current, error: nil, catalogFailed: false) == .setup)
        #expect(GitLabMenuBarStatus(setupComplete: true, username: nil, authStatus: .unknown,
                                    refresh: .unavailable, error: .cliNotInstalled, catalogFailed: false) == .setup)
        #expect(GitLabMenuBarStatus(setupComplete: true, username: nil, authStatus: .wrongDefaultHost(authedHosts: []),
                                    refresh: .unavailable, error: .notAuthenticated, catalogFailed: false) == .hostConfiguration)
    }

    @MainActor
    @Test func explicitMRProgressWaitsForCoalescedCatalogReadsWithoutAffectingOtherCards() async {
        let state = RefreshProgressState()
        let target = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 2)
        let other = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 3)
        var catalogLoading = true
        var refreshCalls = 0
        var waits = 0
        await state.perform(scope: .mergeRequest(target), accountRevision: 1, currentAccountRevision: { 1 },
            isRefreshing: { catalogLoading }, refresh: {
                refreshCalls += 1
                #expect(state.showsRefresh(for: target, accountRevision: 1))
                #expect(!state.showsRefresh(for: other, accountRevision: 1))
                #expect(!state.showsGlobal(accountRevision: 1))
            }, wait: {
                waits += 1
                #expect(state.showsRefresh(for: target, accountRevision: 1))
                catalogLoading = false
            })
        #expect(refreshCalls == 1 && waits == 1)
        #expect(!state.showsRefresh(for: target, accountRevision: 1))
    }

    @MainActor
    @Test func overlappingGlobalAndMRRequestsRetainOnlyTheirOwnVisualIntent() async {
        let state = RefreshProgressState()
        let target = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 2)
        let other = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 3)
        await state.perform(scope: .mergeRequest(target), accountRevision: 1, currentAccountRevision: { 1 },
            isRefreshing: { false }, refresh: {
                await state.perform(scope: .global, accountRevision: 1, currentAccountRevision: { 1 },
                    isRefreshing: { false }, refresh: {
                        #expect(state.showsGlobal(accountRevision: 1))
                        #expect(state.showsRefresh(for: target, accountRevision: 1))
                        #expect(!state.showsRefresh(for: other, accountRevision: 1))
                    })
                #expect(!state.showsGlobal(accountRevision: 1))
                #expect(state.showsRefresh(for: target, accountRevision: 1))
                #expect(!state.showsRefresh(for: other, accountRevision: 1))
            })
        #expect(!state.showsRefresh(for: target, accountRevision: 1))
    }

    @MainActor
    @Test func accountSwitchEndsVisibleIntentWithoutWaitingOrRepeatingReads() async {
        let state = RefreshProgressState()
        var revision: UInt64 = 1
        var refreshCalls = 0
        var waits = 0
        await state.perform(scope: .global, accountRevision: revision, currentAccountRevision: { revision },
            isRefreshing: { true }, refresh: {
                refreshCalls += 1
                #expect(state.showsGlobal(accountRevision: 1))
                revision = 2
                #expect(!state.showsGlobal(accountRevision: revision))
            }, wait: { waits += 1 })
        #expect(refreshCalls == 1 && waits == 0)
        #expect(!state.showsGlobal(accountRevision: 1))
    }

    @Test func startupWaitsForAllCatalogSourcesEvenBeforeTheFirstRequestStarts() {
        #expect(BoardRefreshState(todosReady: false, catalogReady: false, authoredReady: false,
                                  isRefreshing: false, hasError: false) == .syncing)
    }

    @Test(arguments: [0, 1, 2])
    func partialInitialResultsRemainVisiblyUnverified(_ missingSource: Int) {
        #expect(BoardRefreshState(todosReady: missingSource != 0, catalogReady: missingSource != 1,
                                  authoredReady: missingSource != 2, isRefreshing: true, hasError: false) == .syncing)
    }

    @Test func failedInitialSyncStopsTheLoaderWithoutClaimingFreshness() {
        #expect(BoardRefreshState(todosReady: true, catalogReady: false, authoredReady: true,
                                  isRefreshing: false, hasError: true) == .unavailable)
    }

    @Test func retryShowsProgressWhileAFormerErrorIsStillVisible() {
        #expect(BoardRefreshState(todosReady: true, catalogReady: false, authoredReady: true,
                                  isRefreshing: true, hasError: true) == .syncing)
    }

    @Test func backgroundRefreshDoesNotDimAlreadySynchronizedCards() {
        #expect(BoardRefreshState(todosReady: true, catalogReady: true, authoredReady: true,
                                  isRefreshing: true, hasError: false) == .current)
    }

    @Test func backgroundFailureDoesNotReenterTheInitialLoadingState() {
        #expect(BoardRefreshState(todosReady: true, catalogReady: true, authoredReady: true,
                                  isRefreshing: false, hasError: true) == .current)
    }

    @Test func openPreviewSwitchesToTheCurrentRequestAfterInitialSync() throws {
        let url = try #require(URL(string: "https://gitlab.example/team/repo/-/merge_requests/2"))
        let account = BoardLaunchSnapshot.Account(provider: .gitLab, host: "gitlab.example",
            username: "reviewer", userID: 8, sources: .all)
        let id = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 2)
        let item = MergeRequestAttentionMonitor.Item(id: id, title: "Current title", url: url)
        let preview = CommandCenterBoardView.PreviewSelection(
            card: .init(requestID: id, url: url, title: "Saved title"), account: account, section: .discussions)
        let board = MergeRequestBoardSnapshot(own: [], reviewed: [item], todos: [], attention: [], handoffs: [],
                                               host: account.host, username: account.username)

        guard case .cached(isLoading: true) = preview.detail(refreshState: .syncing, currentAccount: nil, board: board),
              case .cached(isLoading: false) = preview.detail(refreshState: .unavailable, currentAccount: nil, board: board),
              case .live(let live) = preview.detail(refreshState: .current, currentAccount: account.sourceAccount, board: board)
        else {
            Issue.record("Expected loading, saved fallback and then live details")
            return
        }

        #expect(live.title == "Current title")
        #expect(live.url == preview.id)
        #expect(preview.section == .discussions)
    }

    @Test func completedSyncKeepsTheSavedPreviewWhenItCannotOpenTheSameRequest() throws {
        let url = try #require(URL(string: "https://gitlab.example/team/repo/-/merge_requests/2"))
        let otherURL = try #require(URL(string: "https://gitlab.example/team/other/-/merge_requests/2"))
        let account = BoardLaunchSnapshot.Account(provider: .gitLab, host: "gitlab.example",
            username: "reviewer", userID: 8, sources: .all)
        let id = MergeRequestAttentionMonitor.Item.ID(projectID: 1, iid: 2)
        let preview = CommandCenterBoardView.PreviewSelection(
            card: .init(requestID: id, url: url, title: "Saved title"), account: account, section: .overview)
        let item = MergeRequestAttentionMonitor.Item(id: id, title: "Other request", url: otherURL)
        let board = MergeRequestBoardSnapshot(own: [], reviewed: [item], todos: [], attention: [], handoffs: [],
                                               host: account.host, username: account.username)

        guard case .cached(isLoading: false) = preview.detail(refreshState: .current,
                                                               currentAccount: account.sourceAccount, board: board)
        else {
            Issue.record("Expected the saved preview when the current request is missing")
            return
        }
    }

    @Test func restoredReviewStepsKeepCountsAndScopeWithoutSavingLiveCommentExcerpts() throws {
        let url = try #require(URL(string: "https://gitlab.example/team/repo/-/merge_requests/2"))
        let timeline = try #require(MRCardPresentation.StepChain(.active, .AutomationTimeline.review,
            previous: .AutomationTimeline.discussionsChanged, next: .AutomationTimeline.checkResult,
            detail: .reviewReasons([.targetChanged]), details: .init(
                previous: .init(title: .localized(.AutomationTimeline.newComments(1)),
                    comments: [.init(noteID: 42, author: "Max", label: .AutomationTimeline.newComment, excerpt: "Sample excerpt")]),
                current: .init(.AutomationTimeline.reviewScope, facts: [.init(.AutomationTimeline.targetBranch, "main")]))))
        var card = BoardLaunchSnapshot.Card(requestID: .init(projectID: 1, iid: 2), url: url, title: "Test")
        card.timeline = timeline.withoutCommentExcerpts
        let data = try PropertyListEncoder().encode(card)
        let restored = try PropertyListDecoder().decode(BoardLaunchSnapshot.Card.self, from: data)
        let change = try #require(restored.timeline?.style.info(at: 0, count: 3))
        #expect(change.title == String(localized: .AutomationTimeline.newComments(1)))
        #expect(change.comments.isEmpty && change.showsDiscussions == true)
        #expect(restored.timeline?.style.info(at: 1, count: 3)?.facts.first?.value == "main")
        #expect(timeline.style.info(at: 0, count: 3)?.comments.first?.noteID == 42)
        #expect(restored.timeline?.detail == .reviewReasons([.targetChanged]))
        #expect(restored.timeline?.labels == timeline.labels)
    }

    @Test func aSavedLabelKeepsTheCurrentLocaleAndItsArguments() throws {
        let title: LocalizedStringResource = .AutomationTimeline.issuesBlockApproval(2)
        let message = MRCardMessage.localized(title)
        let data = try PropertyListEncoder().encode(message)
        let restored = try PropertyListDecoder().decode(MRCardMessage.self, from: data)
        guard case .localized(let label) = restored else {
            Issue.record("Expected a localized label")
            return
        }
        #expect(label.key == title.key)
        #expect(label.table == title.table)
        #expect(label.locale.identifier == title.locale.identifier)
        #expect(restored.rendered == message.rendered)
    }

    @Test func aNewStoreRestoresBothLanesWithTheirSavedOrderAndFilters() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = BoardLaunchSnapshot.Account(provider: .gitLab, host: "gitlab.example",
            username: "reviewer", userID: 8, sources: .all)
        let filters = RemoteBoardLaneFilter(cards: [.pinned], sections: [.regular])
        let url = try #require(URL(string: "https://gitlab.example/team/repo/-/merge_requests/2"))
        // On macOS 15 the current locale can compare unequal to its decoded value.
        // Use a fixed locale so the entire snapshot can be compared after reopening.
        func label(_ resource: LocalizedStringResource) -> LocalizedStringResource {
            var resource = resource
            resource.locale = Locale(identifier: "pl_PL")
            return resource
        }
        let status = label(.ReviewingContext.reviewingReviewNeeded)
        var first = BoardLaunchSnapshot.Card(requestID: .init(projectID: 1, iid: 2), url: url,
            title: "Second by number")
        first.status = .neutral(status)
        first.review = .init(kind: .blocker, title: .localized(label(.AutomationTimeline.issuesBlockApproval(2))),
            context: .joined([.localized(label(.AutomationTimeline.otherOpenThreads(3))),
                              .localized(label(.AutomationTimeline.blocksMerge))], .bullet))
        first.pinned = true
        first.primaryAction = .init(title: label(.AutomationTimeline.reviewDraftDecision), destination: .drafts)
        let second = BoardLaunchSnapshot.Card(requestID: .init(projectID: 1, iid: 1),
            url: try #require(URL(string: "https://gitlab.example/team/repo/-/merge_requests/1")),
            title: "First by number")
        let snapshot = BoardLaunchSnapshot(accounts: [account], filter: nil, reviewingSelected: true,
            own: .init(filters: .init(filters), hiddenExpanded: false, cards: [first, second], hidden: []),
            reviewing: .init(filters: .init(.init()), hiddenExpanded: true, cards: [], hidden: []))
        try await BoardLaunchSnapshotStore(directory: directory).save(snapshot)

        let reopened = try #require(await BoardLaunchSnapshotStore(directory: directory).load())
        #expect(reopened == snapshot)
        #expect(reopened.own.filters.selection == filters)
        #expect(reopened.own.cards.map(\.title) == ["Second by number", "First by number"])
        let filteredCards = reopened.own.cards.filter { $0.matches(filters) }
        #expect(filteredCards.map(\.url) == [url])
        #expect(filteredCards.first?.status == .neutral(status))
        #expect(filteredCards.first?.review?.remote == first.review?.remote)
        #expect(filteredCards.first?.primaryAction?.destination == .drafts)
        let contents = try Data(contentsOf: directory.appending(path: "board-v3.plist"))
        let plist = try #require(PropertyListSerialization.propertyList(from: contents, format: nil) as? [String: Any])
        let lane = try #require(plist["own"] as? [String: Any])
        #expect(lane["tiles"] == nil)
        let records = try #require(lane["cards"] as? [[String: Any]])
        #expect(records.count == 2)
        #expect(records[0]["text"] == nil)
        #expect(records[0]["status"] is [String: Any])
        let summary = try #require(records[0]["review"] as? [String: Any])
        #expect(summary["title"] is [String: Any])
        #expect(reopened.accounts[0].matches(account.sourceAccount))
        #expect(!reopened.accounts[0].matches(.init(provider: .gitLab, host: "gitlab.example", userID: 9, username: "reviewer")))
    }

    @Test func aDamagedBoardPreviewIsTreatedAsMissing() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data([0, 1, 2]).write(to: directory.appending(path: "board-v3.plist"))
        #expect(await BoardLaunchSnapshotStore(directory: directory).load() == nil)
    }

    @Test(arguments: ["board-v1.plist", "board-v2.plist"])
    func anOlderBoardPreviewIsDiscarded(filename: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let legacy = directory.appending(path: filename)
        let pngTile = ["tiles": [["png": Data([0x89, 0x50, 0x4e, 0x47])]]]
        try PropertyListSerialization.data(fromPropertyList: ["own": pngTile], format: .binary, options: 0).write(to: legacy)
        #expect(await BoardLaunchSnapshotStore(directory: directory).load() == nil)
        #expect(!FileManager.default.fileExists(atPath: legacy.path))
    }
}
