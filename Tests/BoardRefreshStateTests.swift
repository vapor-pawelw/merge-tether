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

    @Test func aNewStoreRestoresBothLanesWithTheirSavedOrderAndFilters() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let account = BoardLaunchSnapshot.Account(provider: .gitLab, host: "gitlab.example",
            username: "reviewer", userID: 8, sources: .all)
        let filters = RemoteBoardLaneFilter(cards: [.pinned], sections: [.regular])
        let first = BoardLaunchSnapshot.Tile(label: "Second by number", height: 217, png: Data([2]))
        let second = BoardLaunchSnapshot.Tile(label: "First by number", height: 183, png: Data([1]))
        let snapshot = BoardLaunchSnapshot(accounts: [account], filter: nil,
            appearance: .init(locale: "pl", dark: true, rightToLeft: false), width: 590, reviewingSelected: true,
            own: .init(count: 2, filters: .init(filters), hiddenExpanded: false, tiles: [first, second]),
            reviewing: .init(count: 0, filters: .init(.init()), hiddenExpanded: true, tiles: []))
        try await BoardLaunchSnapshotStore(directory: directory).save(snapshot)

        let reopened = try #require(await BoardLaunchSnapshotStore(directory: directory).load())
        #expect(reopened == snapshot)
        #expect(reopened.own.filters.selection == filters)
        #expect(reopened.own.tiles.map(\.label) == ["Second by number", "First by number"])
        #expect(reopened.accounts[0].matches(account.sourceAccount))
        #expect(!reopened.accounts[0].matches(.init(provider: .gitLab, host: "gitlab.example", userID: 9, username: "reviewer")))
    }

    @Test func aDamagedBoardPreviewIsTreatedAsMissing() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data([0, 1, 2]).write(to: directory.appending(path: "board-v1.plist"))
        #expect(await BoardLaunchSnapshotStore(directory: directory).load() == nil)
    }
}
