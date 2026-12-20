import Darwin
import Foundation
import Testing
@testable import MergeTether

@MainActor
struct AssistantRunReclamationTests {
    @Test(arguments: ["closed", "merged", "opened"])
    func reclaimsOnlyFinishedMergeRequestsAndLeavesRunEvidence(_ state: String) async throws {
        let fixture = try Fixture(useLegacyStorage: state == "merged")
        defer { fixture.remove() }
        let upstream = fixture.home.appending(path: "upstream", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
        let head = try await initialize(upstream)
        let clone = fixture.run.appending(path: "repo", directoryHint: .isDirectory)
        try await git(["clone", "--no-hardlinks", "--", upstream.path, clone.path], in: fixture.home)
        let linked = fixture.run.appending(path: "tmp/linked checkout", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: linked.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await git(["worktree", "add", "--detach", linked.path, head], in: clone)
        let proofPaths = ["seal-receipt.json", "push-receipt.json", "result.json", "draft-origin.json", "approval-proof.json"]
        for path in proofPaths { try Data(path.utf8).write(to: fixture.run.appending(path: path)) }
        try FileManager.default.createDirectory(at: fixture.storage.checkpoints, withIntermediateDirectories: true)
        let checkpoint = fixture.storage.checkpoints.appending(path: "\(fixture.job.id).json")
        try Data("checkpoint".utf8).write(to: checkpoint)

        var job = fixture.job
        job.execution?.finishedAt = Date().addingTimeInterval(state == "opened" ? -2 * 86_400 : -3_600)
        try await fixture.clean(state: state, head: head, authorize: false, job: job)
        #expect(exists(clone) && exists(linked))
        try await fixture.clean(state: state, head: head, job: job)
        try await fixture.clean(state: state, head: head, job: job)
        #expect(exists(clone) == (state == "opened"))
        #expect(exists(linked) == (state == "opened"))
        for path in proofPaths { #expect(try Data(contentsOf: fixture.run.appending(path: path)) == Data(path.utf8)) }
        #expect(try Data(contentsOf: checkpoint) == Data("checkpoint".utf8))
    }

    @Test(arguments: ["clean", "ignored", "outside"])
    func reclaimsOwnedBareRepositoriesAndTheirLinkedWorktrees(_ scenario: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let upstream = fixture.home.appending(path: "upstream", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: false)
        let head = try await initialize(upstream)
        let bare = fixture.run.appending(path: "mirror.git", directoryHint: .isDirectory)
        try await git(["clone", "--bare", "--no-tags", "--no-hardlinks", "--", upstream.path, bare.path], in: fixture.home)
        let owner = scenario == "outside" ? fixture.home : fixture.run
        let checkout = owner.appending(path: "working tree", directoryHint: .isDirectory)
        try await git(["worktree", "add", "--detach", checkout.path, head], in: bare)
        if scenario == "ignored" {
            let ignored = checkout.appending(path: "target", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: ignored, withIntermediateDirectories: false)
            try Data("local work".utf8).write(to: ignored.appending(path: "local.patch"))
        }

        try await fixture.clean(state: "closed", head: head)
        #expect(exists(bare) == (scenario == "outside"))
        #expect(exists(checkout) == (scenario == "outside"))
        #expect(exists(upstream))
    }

    @Test(arguments: ["listed", "omitted", "accountChanged", "activeRun", "readFailed", "staleWorkflow", "preparedWorkflow"])
    func monitorRetainsAnExpiredFailedRunOnAnOpenMergeRequest(_ scenario: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let logs = try fixture.directory("cli-output")
        let stdout = logs.appending(path: "stdout")
        let diagnostics = Data(repeating: 65, count: 262_144)
        try diagnostics.write(to: stdout)
        try FileManager.default.setAttributes([.modificationDate: fixture.finishedAt], ofItemAtPath: stdout.path)
        let suite = "AssistantRunReclamationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        var run = fixture.job
        run.execution?.state = .failed
        settings.assistantHandoffs = [run]
        if scenario == "activeRun" {
            settings.assistantHandoffs.append(.init(id: UUID(), key: run.key, title: "Active", prompt: "Active",
                createdAt: Date(), allowsPush: false, execution: .init(state: .running)))
        }
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: run.key.work.host, username: run.key.username)
        let request = fixture.requestJSON(state: "opened", head: head)
        if scenario == "staleWorkflow" || scenario == "preparedWorkflow" {
            let mergeRequest = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(request.utf8))
            let prepared = scenario == "preparedWorkflow"
            settings.workflowActivity = [.init(id: "review-update",
                event: .init(kind: .reviewUpdate, mergeRequest: mergeRequest, identity: "review-update", context: "Updated review"),
                createdAt: fixture.finishedAt, host: run.key.work.host, user: .init(id: 21, username: run.key.username),
                state: prepared ? .running : .waitingForAssistant, assistantJobID: prepared ? nil : run.id,
                preparedReviewJobID: prepared ? run.id : nil)]
        }
        var exactReads = 0
        var accountReads = 0
        gitlab.handler = { command in
            switch command.endpoint {
            case "/user":
                accountReads += 1
                let id = scenario == "accountChanged" && accountReads > 1 ? 22 : 21
                return InMemoryGitLab.output(#"{"id":\#(id),"username":"me","name":"Viewer"}"#)
            case "/projects/7/merge_requests/11":
                exactReads += 1
                if scenario == "readFailed" { throw GlabError.notAuthenticated }
                return InMemoryGitLab.output(request)
            case let path where path.hasPrefix("/merge_requests?"):
                return InMemoryGitLab.output(scenario == "omitted" ? "[]" : "[\(request)]")
            default: return InMemoryGitLab.output("[]")
            }
        }
        let monitor = MergeRequestAttentionMonitor(glab: glab, settings: settings, provenanceDirectory: fixture.home,
            runStorage: fixture.storage, canAutomate: { _ in false })
        func refresh() async {
            await withCheckedContinuation { continuation in
                monitor.onRefreshed = { monitor.onRefreshed = nil; continuation.resume() }
                monitor.refresh(host: run.key.work.host, username: run.key.username, todos: [])
            }
        }
        await refresh()

        #expect(exists(clone))
        #expect(try Data(contentsOf: stdout) == diagnostics)
        #expect(settings.assistantHandoffs.contains(where: { $0.id == run.id }))
        if scenario == "listed" {
            let firstReads = exactReads
            await refresh()
            #expect(exactReads == firstReads)
        }
        #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: ["unassigned", "hidden", "filteredSource", "assigned", "incomplete", "failedList",
                      "failedRead", "wrongAccount", "accountChanged", "queued", "process", "unknownOwner", "audit", "stale",
                      "pending-intent", "pending-workflow", "retry", "duplicate-owner", "ambiguous-source", "renamed", "wrong-host"])
    func historyUsesCurrentBoardMembershipAndRetriesProtectedRuns(_ scenario: String) async throws {
        // given
        let fixture = try Fixture(useLegacyStorage: true)
        defer { fixture.remove() }
        let clone = try fixture.directory("verification")
        let head = try await initialize(clone)
        let suite = "AssistantHistory.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        var finished = fixture.job
        let target = finished.key.automationTarget
        finished.execution?.state = .failed
        finished.execution?.finishedAt = Date().addingTimeInterval(-30)
        finished.accountUserID = scenario == "wrongAccount" ? 9 : 21
        finished.mergeRequestURL = URL(string: "https://gitlab.example.test/team/repo/-/merge_requests/11")
        if scenario == "ambiguous-source" { finished.mergeRequestURL = nil }
        if scenario == "wrong-host" { finished.mergeRequestURL = URL(string: "https://other.example.test/team/repo/-/merge_requests/11") }
        if scenario == "unknownOwner" { finished.execution?.workingDirectory = fixture.home.path }
        settings.assistantHandoffs = [finished]
        if scenario == "queued" || scenario == "audit" {
            var other = AssistantAutomationRunner.Handoff(id: UUID(), key: finished.key, title: "Later", prompt: "Later",
                createdAt: Date(), allowsPush: false, execution: .init(state: .queued))
            if scenario == "audit" {
                other.execution?.state = .failed
                other.execution?.pendingWorkerAudit = .init(baseline: .init(head: head, approved: false, discussions: [], userID: 22),
                    userID: 22, sourceProjectID: 7, sourceBranch: "feature")
            }
            settings.assistantHandoffs.append(other)
        }
        let reviewing = scenario == "assigned" || scenario == "hidden"
        let reviewers = reviewing ? #"[{"id":21,"username":"me","name":"Viewer"}]"# : "[]"
        let reviewField = scenario == "incomplete" ? "" : #","reviewers":\#(reviewers)"#
        let request = fixture.requestJSON(state: "opened", head: head)
            .replacingOccurrences(of: #""id":21,"username":"me""#, with: #""id":8,"username":"author""#)
            .replacingOccurrences(of: #""labels":[]"#, with: #""labels":[],"assignees":[]\#(reviewField)"#)
        let live = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(request.utf8))
        if scenario == "hidden" { settings.ignoredMergeRequests = [target] }
        if scenario == "duplicate-owner" {
            let other = AssistantAutomationRunner.Handoff(id: UUID(), key: finished.key, title: "Other", prompt: "Other",
                createdAt: Date(), allowsPush: false, execution: finished.execution)
            settings.assistantHandoffs.append(other)
        }
        if scenario == "pending-intent" {
            settings.mrActionIntents = [.init(id: UUID(), target: target, kind: .followUp, state: .verifying,
                todoIDs: [], noteIDs: [], sourceEvents: [], request: live, headSHA: head, updatedAt: Date())]
        }
        if scenario == "pending-workflow" {
            settings.workflowActivity = [.init(id: "review-pending",
                event: .init(kind: .reviewUpdate, mergeRequest: live, identity: "pending", context: "Updated review"),
                createdAt: Date(), host: target.host, user: .init(id: 21, username: target.username), state: .queued)]
        }
        if scenario == "retry" {
            settings.assistantAutomaticRetryAttempts = [.init(id: UUID(), rootID: finished.id, parentJobID: finished.id,
                target: .init(host: target.host, username: target.username, projectID: 7, iid: 11),
                family: "review", attempt: 1, reservedAt: Date())]
        }
        let process = Process()
        if scenario == "process" {
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["90"]
            process.currentDirectoryURL = clone
            try process.run()
        }
        defer { if process.isRunning { process.terminate() } }
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let username = scenario == "renamed" ? "renamed" : target.username
        let glab = gitlab.service(host: target.host, username: username)
        glab.ownershipSettings = settings
        if scenario == "filteredSource" || scenario == "ambiguous-source" {
            settings.gitLabEnabled = true
            glab.authStatus = .authenticated
            glab.usesBoardSources = true
            #expect(glab.confirmAuthenticatedAccount(.init(host: target.host, username: target.username, userID: 21),
                revision: glab.accountRevision))
            let account = try #require(glab.boardAccount)
            settings.boardSourcesByAccount[account.id] = .selected(personal: true, groups: [])
            try #require(!glab.boardFilter.isEmpty)
        }
        var userReads = 0
        gitlab.handler = { command in
            switch command.endpoint {
            case "/user":
                userReads += 1
                let id = scenario == "accountChanged" && userReads > 1 ? 22 : 21
                return InMemoryGitLab.output(#"{"id":\#(id),"username":"\#(username)","name":"Viewer"}"#)
            case let path where path.hasPrefix("/merge_requests?"):
                if scenario == "failedList" && path.contains("reviewer_id") { throw GlabError.notAuthenticated }
                return InMemoryGitLab.output(scenario == "hidden" && path.contains("reviewer_id") ? "[\(request)]" : "[]")
            case "/projects/7/merge_requests/11":
                if scenario == "failedRead" { throw GlabError.notAuthenticated }
                if scenario == "stale" { settings.mrLifecycleLedger.record(live, for: target, now: Date().addingTimeInterval(60)) }
                return InMemoryGitLab.output(request)
            default: return InMemoryGitLab.output("[]")
            }
        }
        let monitor = MergeRequestAttentionMonitor(glab: glab, settings: settings, provenanceDirectory: fixture.home,
            runStorage: fixture.storage, canAutomate: { _ in false })
        func refresh() async {
            await withCheckedContinuation { continuation in
                monitor.onRefreshed = { monitor.onRefreshed = nil; continuation.resume() }
                monitor.refresh(host: target.host, username: username, todos: [])
            }
        }

        // when
        await refresh()

        // then
        let shouldClean = ["unassigned", "hidden", "filteredSource", "renamed"].contains(scenario)
        #expect(exists(clone) == !shouldClean)
        #expect(settings.assistantHandoffs.first?.id == finished.id)
        #expect(settings.assistantHandoffs.first?.execution?.state == .failed)
        #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
        if scenario == "filteredSource" || scenario == "ambiguous-source" {
            #expect(!gitlab.requests.contains { $0.endpoint.contains("/projects/7/") })
        }
        if ["queued", "process", "audit", "retry", "duplicate-owner", "pending-intent", "pending-workflow"].contains(scenario) {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            settings.assistantHandoffs = [finished]
            settings.assistantAutomaticRetryAttempts = []
            settings.workflowActivity = []
            settings.mrActionIntents = []
            await refresh()
            #expect(!exists(clone))
        }
    }

    @Test(arguments: ["inbox", "failed-inbox", "failed-login", "delayed-owner", "visible-build", "closed-during-failure"])
    func cleanupWaitsForTheFinalAuthenticatedBoard(_ scenario: String) async throws {
        // given
        let fixture = try Fixture(useLegacyStorage: true)
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let cache = try fixture.directory("tmp/flutter-pub/hosted")
        let suite = "AssistantBoard.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsManager(defaults: defaults)
        let target = fixture.job.key.automationTarget
        let gitlab = InMemoryGitLab()
        defer { gitlab.close() }
        let glab = gitlab.service(host: target.host, username: target.username)
        glab.authStatus = .authenticated
        settings.onboardingCompleted = true
        settings.notificationsEnabled = false
        settings.gitLabEnabled = true
        settings.glabPath = glab.glabPath
        settings.resolvedHost = target.host
        let service = TodoMonitorService(settings: settings, glab: glab,
            assistantDependencies: AssistantDependencyMonitor(probe: { _ in .missingCLI }),
            runStorage: fixture.storage, managed: true)
        try #require(glab.confirmAuthenticatedAccount(.init(host: target.host, username: target.username, userID: 21),
            revision: glab.accountRevision))
        let account = try #require(glab.boardAccount)
        settings.boardSourcesByAccount[account.id] = .all
        var job = fixture.job
        job.accountUserID = 21
        job.mergeRequestURL = URL(string: "https://gitlab.example.test/team/repo/-/merge_requests/11")
        settings.assistantHandoffs = [job]
        let inbox = #"[{"id":501,"action_name":"mentioned","target_type":"MergeRequest","target_url":"https://gitlab.example.test/team/repo/-/merge_requests/11","body":"Please check","state":"pending","created_at":"2026-11-06T10:00:00Z","project":{"id":7,"name_with_namespace":"Team / Repo","path_with_namespace":"team/repo"},"author":{"id":8,"username":"author","name":"Author"},"target":{"id":11,"iid":11,"title":"Fixture","state":"opened","author":{"id":8,"username":"author","name":"Author"}}}]"#
        let offBoard = fixture.requestJSON(state: scenario == "closed-during-failure" ? "closed" : "opened", head: head)
            .replacingOccurrences(of: #""id":21,"username":"me""#, with: #""id":8,"username":"author""#)
            .replacingOccurrences(of: #""labels":[]"#, with: #""labels":[],"reviewers":[],"assignees":[]"#)
        let own = fixture.requestJSON(state: "opened", head: head)
        var first = true
        var accountReads = 0
        gitlab.handler = { command in
            switch command.endpoint {
            case "/user":
                accountReads += 1
                if scenario == "failed-login" && accountReads == 1 { throw GlabError.notAuthenticated }
                return InMemoryGitLab.output(#"{"id":21,"username":"me","name":"Viewer"}"#)
            case _ where command.arguments.contains("/todos?per_page=100&state=pending"):
                if first && ["failed-inbox", "closed-during-failure"].contains(scenario) { throw GlabError.unknown("Offline") }
                return InMemoryGitLab.output(first && scenario == "inbox" ? inbox : "[]")
            case let path where path.hasPrefix("/merge_requests?"):
                if first && scenario == "delayed-owner" && !gitlab.has("paused") {
                    gitlab.write("paused")
                    try await gitlab.waitFor("released")
                }
                let listOwn = scenario == "visible-build" && path.contains("created_by_me")
                return InMemoryGitLab.output(listOwn ? "[\(own)]" : "[]")
            case "/projects/7/merge_requests/11":
                return InMemoryGitLab.output(scenario == "visible-build" ? own : offBoard)
            default: return InMemoryGitLab.output("[]")
            }
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(8))
            while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(condition())
        }

        // when
        if scenario == "delayed-owner" {
            service.authoredMergeRequests.setVisible(true)
            try await waitUntil { gitlab.has("paused") }
        }
        await service.refreshNow()
        try await waitUntil { !service.attention.isLoading }
        await service.attention.runCleanupTask?.value

        // then
        if scenario == "visible-build" {
            try await waitUntil { !exists(cache) }
            #expect(exists(clone))
            #expect(service.boardSnapshot.own.contains { $0.id == target.mergeRequestID })
        } else {
            if scenario == "failed-inbox" || scenario == "closed-during-failure" {
                #expect(service.lastError != nil)
                #expect(exists(cache))
            }
            if scenario == "inbox" {
                let id = try #require(target.mergeRequestID)
                #expect(service.boardSnapshot.visibleRequestIDs.contains(id))
                #expect(!exists(cache))
            }
            #expect(exists(clone))
            first = false
            if scenario == "delayed-owner" { gitlab.write("released") }
            else { await service.refreshNow() }
            try await waitUntil { !exists(clone) }
            #expect(!exists(cache))
        }
        #expect(settings.assistantHandoffs.map(\.id) == [job.id])
        #expect(gitlab.requests.allSatisfy { $0.method == "GET" })
    }

    @Test(arguments: ["promisor", "metadata-only", "obsolete-head", "stale-registration", "bare", "alternate", "deep"])
    func removesHistoricalGitLayoutsWithoutFetchingOrDeletingBorrowedObjects(_ layout: String) async throws {
        // given
        let fixture = try Fixture(useLegacyStorage: true)
        defer { fixture.remove() }
        let upstream = fixture.home.appending(path: "source")
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: false)
        let head = try await initialize(upstream)
        let repo = fixture.run.appending(path: layout == "deep" ? "verification/a/b/c/d/e/nested" : "verification")
        var flags = layout == "bare" ? ["--bare"] : layout == "alternate" ? ["--shared"] : ["--no-hardlinks"]
        if layout == "promisor" || layout == "metadata-only" {
            try await git(["config", "uploadpack.allowFilter", "true"], in: upstream)
            flags = ["--no-local", "--filter=blob:none"]
            if layout == "metadata-only" { flags.append("--no-checkout") }
        }
        try await git(["clone"] + flags + ["--", upstream.path, repo.path], in: fixture.home)
        try await git(["remote", "set-url", "origin", "https://invalid.example.test/source.git"], in: repo)
        if layout == "metadata-only" {
            let objects = try await git(["rev-list", "--objects", "--all", "--missing=print"], in: repo)
            try #require(objects.contains("\n?"))
        }
        if layout == "stale-registration" {
            let removed = fixture.run.appending(path: "tmp/removed")
            try await git(["worktree", "add", "--detach", removed.path, head], in: repo)
            try FileManager.default.removeItem(at: removed)
        }
        if layout == "deep" {
            for index in 0..<320 { _ = try fixture.directory("tmp/component-cache/part-\(index)") }
        }
        let requestHead = layout == "obsolete-head" ? String(repeating: "e", count: 40) : head

        // when
        try await fixture.clean(state: "merged", head: requestHead)

        // then
        #expect(!exists(repo))
        #expect(try await git(["rev-parse", "HEAD"], in: upstream) == head)
        #expect(try Data(contentsOf: upstream.appending(path: "pom.xml")) == Data("<project/>\n".utf8))
    }

    @Test(arguments: ["missing-index", "sparse", "no-commit"])
    func recoversAPatchFromAnIncompleteOrSparseCheckout(_ layout: String) async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = fixture.home.appending(path: "source")
        try FileManager.default.createDirectory(at: source.appending(path: "sub/module"), withIntermediateDirectories: true)
        _ = try await initialize(source)
        try Data("upstream file".utf8).write(to: source.appending(path: "sub/module/source.txt"))
        try await git(["add", "--", "sub"], in: source)
        try await git(["commit", "-m", "Nested directory"], in: source)
        let head = try await git(["rev-parse", "HEAD"], in: source)
        let repo = fixture.run.appending(path: "working")
        if layout == "no-commit" {
            try await git(["init", "--quiet", repo.path], in: fixture.home)
        } else {
            try await git(["config", "uploadpack.allowFilter", "true"], in: source)
            let mode = layout == "sparse" ? "--sparse" : "--no-checkout"
            try await git(["clone", "--no-local", "--filter=blob:none", mode, "--", source.path, repo.path], in: fixture.home)
            try await git(["remote", "set-url", "origin", "https://invalid.example.test/source.git"], in: repo)
            try #require(!exists(repo.appending(path: "sub")))
        }
        let changes = Data("private edits\n".utf8)
        try changes.write(to: repo.appending(path: "local work.patch"))

        // when
        try await fixture.clean(state: "closed", head: head)

        // then
        #expect(!exists(repo))
        let files = try recoveryFiles(in: fixture)
        let patches = files.filter { $0.pathExtension == "patch" }
        try #require(patches.count == 1)
        try await git(["apply", "--", patches[0].path], in: source)
        #expect(try Data(contentsOf: source.appending(path: "local work.patch")) == changes)
        #expect(try Data(contentsOf: source.appending(path: "sub/module/source.txt")) == Data("upstream file".utf8))
    }

    @Test(arguments: ["outside-worktree", "outside-gitdir", "metadata-link", "locked", "running-git", "outside-config", "redirected-sparse"])
    func preservesUnverifiedOrBusyGitRelationships(_ scenario: String) async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let external = fixture.home.appending(path: "other")
        switch scenario {
        case "outside-worktree":
            try await git(["worktree", "add", "--detach", external.path, head], in: clone)
        case "outside-gitdir":
            let metadata = clone.appending(path: ".git")
            try FileManager.default.moveItem(at: metadata, to: external)
            try Data("gitdir: \(external.path)\n".utf8).write(to: metadata)
        case "metadata-link":
            try FileManager.default.createSymbolicLink(at: clone.appending(path: ".git/link"), withDestinationURL: fixture.home)
        case "locked":
            let linked = fixture.run.appending(path: "locked")
            try await git(["worktree", "add", "--lock", "--detach", linked.path, head], in: clone)
        case "running-git":
            try Data().write(to: clone.appending(path: ".git/index.lock"))
        case "outside-config":
            try await git(["config", "core.worktree", external.path], in: clone)
        case "redirected-sparse":
            try await git(["config", "extensions.worktreeConfig", "true"], in: clone)
            try await git(["config", "--worktree", "core.worktree", external.path], in: clone)
        default: Issue.record("Unknown Git fixture")
        }
        // when
        try await fixture.clean(state: "merged", head: head)
        // then
        #expect(exists(clone))
        #expect(exists(fixture.home))
        if scenario.hasPrefix("outside-") && scenario != "outside-config" { #expect(exists(external)) }
    }

    @Test(arguments: ["modified", "untracked", "local-build-script", "ignored", "staged", "skip-worktree", "linked-dirty", "binary"])
    func keepsLocalChangesOutsideTheReclaimedCheckout(_ scenario: String) async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let edits = Data("undelivered edit\n".utf8)
        switch scenario {
        case "modified", "binary":
            try (scenario == "binary" ? Data([0, 1, 2, 255]) : edits).write(to: clone.appending(path: "pom.xml"))
        case "untracked":
            try edits.write(to: clone.appending(path: "work.patch"))
        case "local-build-script":
            try Data("target/\nbuild/\n".utf8).write(to: clone.appending(path: ".gitignore"))
            try edits.write(to: fixture.directory("repo/build").appending(path: "local.sh"))
        case "ignored":
            try edits.write(to: fixture.directory("repo/target").appending(path: "work.patch"))
        case "staged":
            try edits.write(to: clone.appending(path: "pom.xml"))
            try await git(["add", "--", "pom.xml"], in: clone)
            try Data("<project/>\n".utf8).write(to: clone.appending(path: "pom.xml"))
        case "linked-dirty":
            let linked = fixture.run.appending(path: "linked")
            try await git(["worktree", "add", "--detach", linked.path, head], in: clone)
            try edits.write(to: linked.appending(path: "pom.xml"))
        case "skip-worktree":
            try await git(["update-index", "--skip-worktree", "pom.xml"], in: clone)
            try edits.write(to: clone.appending(path: "pom.xml"))
        default: Issue.record("Unknown Git fixture")
        }
        // when
        try await fixture.clean(state: "merged", head: head)
        // then
        #expect(!exists(clone))
        #expect(!exists(fixture.run.appending(path: "linked")))
        let recovered = try recoveryFiles(in: fixture)
        let marker = scenario == "binary" ? Data("GIT binary patch".utf8) : Data("undelivered edit".utf8)
        #expect(try recovered.contains { try Data(contentsOf: $0).range(of: marker) != nil })
    }

    @Test(arguments: [true, false])
    func anEmbeddedRepositoryWithItsOwnChangesIsNotAnEmptySubmodule(_ populated: Bool) async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let initial = try await initialize(clone)
        let nested = try fixture.directory("repo/nested")
        let ref = populated ? try await initialize(nested) : initial
        try await git(["update-index", "--add", "--cacheinfo", "160000,\(ref),nested"], in: clone)
        try await git(["commit", "-m", "Record nested repository"], in: clone)
        let head = try await git(["rev-parse", "HEAD"], in: clone)
        let local = nested.appending(path: "pom.xml")
        let edits = Data("work in another repository".utf8)
        if populated { try edits.write(to: local) }

        // when
        try await fixture.clean(state: "closed", head: head)

        // then
        #expect(exists(clone) == populated)
        if populated { #expect(try Data(contentsOf: local) == edits) }
    }

    @Test(arguments: [true, false])
    func restoresTheConflictIndexAndBinaryWorkingCopyAfterAnInterruptedMerge(_ keepFile: Bool) async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let restored = fixture.home.appending(path: "restored")
        try await git(["clone", "--no-local", "--", clone.path, restored.path], in: fixture.home)
        let original = try await git(["rev-parse", "HEAD:pom.xml"], in: clone)
        let ours = try await git(["hash-object", "-w", "--stdin"], in: clone, input: Data([0, 27, 249]))
        let theirs = try await git(["hash-object", "-w", "--stdin"], in: clone, input: Data([0, 49, 251]))
        let stages = "0 \(String(repeating: "0", count: 40))\tpom.xml\n100644 \(original) 1\tpom.xml\n"
            + "100644 \(ours) 2\tpom.xml\n100644 \(theirs) 3\tpom.xml\n"
        try await git(["update-index", "--index-info"], in: clone, input: Data(stages.utf8))
        let resolution = Data([0, 42, 255, 17])
        let file = clone.appending(path: "pom.xml")
        if keepFile { try resolution.write(to: file) }
        else { try FileManager.default.removeItem(at: file) }
        let ignored = clone.appending(path: ".gitignore")
        try Data("target/\nstaged/\n".utf8).write(to: ignored)
        try await git(["add", "--", ".gitignore"], in: clone)
        try Data("target/\nunstaged/\n".utf8).write(to: ignored)

        // when
        try await fixture.clean(state: "closed", head: head)

        // then
        #expect(!exists(clone))
        let files = try recoveryFiles(in: fixture)
        func saved(_ suffix: String) throws -> Data {
            let url = try #require(files.first { $0.lastPathComponent == "checkout-0-\(suffix)" })
            return try Data(contentsOf: url)
        }
        try await git(["index-pack", "--stdin"], in: restored, input: saved("conflicts.pack"))
        try await git(["apply", "--index", "-"], in: restored, input: saved("staged.patch"))
        try await git(["apply", "-"], in: restored, input: saved("unstaged.patch"))
        try await git(["update-index", "-z", "--index-info"], in: restored, input: saved("conflicts.index"))
        let destination = restored.appending(path: "pom.xml")
        try FileManager.default.removeItem(at: destination)
        if keepFile {
            try await git(["apply", "-"], in: restored, input: saved("file-0.patch"))
            #expect(try Data(contentsOf: destination) == resolution)
        } else {
            #expect(!files.contains { $0.lastPathComponent.contains("-file-") })
        }
        #expect(try await git(["rev-parse", ":2:pom.xml"], in: restored) == ours)
        #expect(try await git(["rev-parse", ":3:pom.xml"], in: restored) == theirs)
        try await git(["cat-file", "-e", ours], in: restored)
        try await git(["cat-file", "-e", theirs], in: restored)
        #expect(try await git(["show", ":.gitignore"], in: restored) == "target/\nstaged/")
        #expect(try Data(contentsOf: restored.appending(path: ".gitignore")) == Data("target/\nunstaged/\n".utf8))
    }

    @Test(arguments: ["unpublished", "dangling", "no-reflog"])
    func keepsLocalCommitsRecoverableAfterRemovingTheCheckout(_ scenario: String) async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let restored = fixture.home.appending(path: "restored")
        try await git(["clone", "--no-hardlinks", "--", clone.path, restored.path], in: fixture.home)
        try Data("unpublished commit\n".utf8).write(to: clone.appending(path: "pom.xml"))
        try await git(["commit", "-am", "Local commit"], in: clone)
        let commit = try await git(["rev-parse", "HEAD"], in: clone)
        if scenario != "unpublished" { try await git(["reset", "--hard", head], in: clone) }
        if scenario == "no-reflog" { try await git(["reflog", "expire", "--expire=now", "--all"], in: clone) }

        // when
        try await fixture.clean(state: "closed", head: head)

        // then
        #expect(!exists(clone))
        let files = try recoveryFiles(in: fixture)
        let pack = try #require(files.first { $0.pathExtension == "pack" })
        let bytes = try Data(contentsOf: pack)
        try await git(["index-pack", "--stdin"], in: restored, input: bytes)
        #expect(try await git(["show", "\(commit):pom.xml"], in: restored) == "unpublished commit")
        #expect(try files.contains { try Data(contentsOf: $0).range(of: Data(commit.utf8)) != nil })
    }

    private func recoveryFiles(in fixture: Fixture) throws -> [URL] {
        let recovery = fixture.run.appending(path: "Recovered Changes")
        let items = try #require(FileManager.default.enumerator(at: recovery, includingPropertiesForKeys: [.isRegularFileKey]))
        return try items.compactMap { item in
            guard let file = item as? URL, try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
            return file
        }
    }

    @Test func aRecoverySymlinkCannotRedirectLocalEditsAndCleanupRetriesAfterRepair() async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let edits = clone.appending(path: "work.patch")
        try Data("unique changes".utf8).write(to: edits)
        let external = fixture.home.appending(path: "external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        let link = fixture.run.appending(path: "Recovered Changes")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)

        // when
        try await fixture.clean(state: "closed", head: head)
        // then
        #expect(exists(edits))
        #expect(try FileManager.default.contentsOfDirectory(atPath: external.path).isEmpty)

        // when
        try FileManager.default.removeItem(at: link)
        try await fixture.clean(state: "closed", head: head)
        // then
        #expect(!exists(clone))
        #expect(try !recoveryFiles(in: fixture).isEmpty)
    }

    @Test func aPartialCheckoutWithOnlyRunPrivateBuildOutputLeavesNoRecoveryCopy() async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        try await git(["config", "remote.origin.promisor", "true"], in: clone)
        try await git(["config", "remote.origin.partialclonefilter", "blob:none"], in: clone)
        let output = try fixture.directory("tmp/\(AssistantJobInvocation.buildDirectoryName)").appending(path: "release.jar")
        try Data(repeating: 7, count: 32_000).write(to: output)

        // when
        try await fixture.clean(state: "merged", head: head)

        // then
        #expect(!exists(clone))
        #expect(!exists(output))
        #expect(!exists(fixture.run.appending(path: "Recovered Changes")))
    }

    @Test func manualCleanupAcceptsPartialClonesAndStaleRegistrations() async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("verification")
        let head = try await initialize(clone)
        let old = fixture.run.appending(path: "tmp/missing")
        try await git(["worktree", "add", "--detach", old.path, head], in: clone)
        try FileManager.default.removeItem(at: old)
        try await git(["config", "remote.origin.promisor", "true"], in: clone)
        let jobs = [fixture.job]
        let selection = AssistantRunReclamation.clearableRuns(in: jobs, storage: fixture.storage)

        // when
        let cleared = await AssistantRunReclamation.clearSelectedRuns(selection, storage: fixture.storage) { jobs }
        // then
        #expect(cleared == 1)
        #expect(!exists(clone))
    }

    @Test func successHookReclaimsOnlyRecognizableIgnoredArtifacts() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        _ = try await initialize(clone)
        let classes = try fixture.directory("repo/target/classes/com/example")
        let bytecode = classes.appending(path: "Generated.class")
        let fakeClass = classes.appending(path: "Notes.class")
        let untrackedWork = clone.appending(path: "local.patch")
        try Data([0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x41]).write(to: bytecode)
        try Data("keep locally created text".utf8).write(to: fakeClass)
        try Data("patch".utf8).write(to: untrackedWork)
        let performance = try fixture.directory("tmp/hsperfdata_fixture").appending(path: "2147483647")
        try Data([0xca, 0xfe, 0xc0, 0xc0] + Array(repeating: 0, count: 32)).write(to: performance)
        let unknown = try fixture.directory("tmp/mktemp-work").appending(path: "summary.txt")
        try Data("notes".utf8).write(to: unknown)

        await AssistantRunReclamation.reclaimGeneratedFiles(after: fixture.job, storage: fixture.storage)

        #expect(!exists(bytecode) && !exists(performance))
        #expect(exists(clone) && exists(fakeClass) && exists(untrackedWork) && exists(unknown))
    }

    @Test(arguments: [AssistantJobExecution.State.succeeded, .blocked, .failed, .interrupted, .cancelled, .queued, .running])
    func reclaimsRunPrivateBuildsAndPubCachesWithoutACheckout(_ state: AssistantJobExecution.State) async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        var job = fixture.job
        job.execution?.state = state
        job.execution?.finishedAt = .now
        let cache = try fixture.directory("tmp/flutter-pub/hosted/pub.dev")
        let legacy = try fixture.directory("tmp/flutter-pub-test/hosted-hashes")
        let build = try fixture.directory("tmp/mergetether-build/test-results")
        for directory in [cache, legacy, build] { try Data([1]).write(to: directory.appending(path: "generated")) }
        let unknown = try fixture.directory("tmp/flutter-public-notes")
        let unrelated = try fixture.directory("tmp/flutter-pub-notes")
        try Data([2]).write(to: unrelated.appending(path: "work.patch"))
        let external = fixture.home.appending(path: "keep")
        try Data([3]).write(to: external)
        try FileManager.default.createSymbolicLink(at: build.appending(path: "link"), withDestinationURL: external)
        let link = fixture.run.appending(path: "tmp/flutter-pub-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: fixture.home)

        // when
        await AssistantRunReclamation.reclaimGeneratedFiles(after: job, storage: fixture.storage)

        // then
        for directory in [cache, legacy, build] { #expect(exists(directory) == state.isActive) }
        #expect(exists(unknown) && exists(unrelated) && exists(link))
        #expect(try Data(contentsOf: external) == Data([3]))
    }

    @Test func explicitCleanupFindsAnIdleRunContainingOnlyAPubCache() async throws {
        // given
        let fixture = try Fixture()
        defer { fixture.remove() }
        let cache = try fixture.directory("tmp/flutter-pub.123/hosted/example.test")
        let jobs = [fixture.job]
        // when
        let selected = AssistantRunReclamation.clearableRuns(in: jobs, storage: fixture.storage)
        let cleared = await AssistantRunReclamation.clearSelectedRuns(selected, storage: fixture.storage) { jobs }
        // then
        #expect(cleared == 1)
        #expect(!exists(cache))
    }

    @Test func rejectsOrphanRunAndFilesystemIndirections() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let foreign = fixture.home.appending(path: "outside")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        let head = try await initialize(foreign)
        let orphan = fixture.storage.runs.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        let orphanRepository = orphan.appending(path: "repo")
        try FileManager.default.copyItem(at: foreign, to: orphanRepository)
        let symlink = fixture.run.appending(path: "repo")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: foreign)
        let logs = try fixture.directory("cli-output")
        let externalLog = fixture.home.appending(path: "external-log")
        let raw = Data(repeating: 65, count: 262_144)
        try raw.write(to: externalLog)
        try FileManager.default.setAttributes([.modificationDate: fixture.finishedAt], ofItemAtPath: externalLog.path)
        try FileManager.default.createSymbolicLink(at: logs.appending(path: "stdout"), withDestinationURL: externalLog)
        try FileManager.default.linkItem(at: externalLog, to: logs.appending(path: "stderr"))

        try await fixture.clean(state: "closed", head: head)
        try FileManager.default.removeItem(at: fixture.run)
        try FileManager.default.createSymbolicLink(at: fixture.run, withDestinationURL: orphan)
        try await fixture.clean(state: "closed", head: head)

        #expect(exists(foreign) && exists(orphanRepository))
        #expect(try Data(contentsOf: externalLog) == raw)
        var mismatched = fixture.job
        mismatched.execution?.workingDirectory = orphan.path
        #expect(AssistantRunReclamation.candidate(mismatched, storage: fixture.storage, finishedBy: Date()) == nil)
    }

    @Test func preservesRecentlyWrittenLogsAndTheExpiredDiagnosticTail() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let logs = try fixture.directory("cli-output")
        let stdout = logs.appending(path: "stdout")
        let stderr = logs.appending(path: "stderr")
        let raw = Data(repeating: 65, count: 262_144) + Data("diagnostic tail".utf8)
        try raw.write(to: stdout)
        try raw.write(to: stderr)
        try FileManager.default.setAttributes([.modificationDate: fixture.finishedAt], ofItemAtPath: stdout.path)

        try await fixture.clean(state: "closed", head: String(repeating: "a", count: 40))

        #expect(try Data(contentsOf: stdout) == Data(raw.suffix(131_072)))
        #expect(try Data(contentsOf: stderr) == raw)
    }

    @Test func liveProcessInCompletedRunDefersCleanupUntilNextAttempt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["10"]
        process.currentDirectoryURL = clone
        try process.run()
        defer { if process.isRunning { process.terminate() } }

        try await fixture.clean(state: "closed", head: head)
        #expect(exists(clone))
        process.terminate()
        process.waitUntilExit()
        try await fixture.clean(state: "closed", head: head)
        #expect(!exists(clone))
    }

    @Test(arguments: [AssistantJobExecution.State.queued, .running, .blocked, .failed, .cancelled, .interrupted, .feedbackResolved])
    func admitsEveryFinishedStateAndRetainsActiveRuns(_ state: AssistantJobExecution.State) throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var job = fixture.job
        let now = Date()
        job.execution?.state = state
        #expect((AssistantRunReclamation.candidate(job, storage: fixture.storage, finishedBy: now) == nil) == state.isActive)
        job.execution?.finishedAt = now.addingTimeInterval(-86_400)
        #expect((AssistantRunReclamation.candidate(job, storage: fixture.storage, finishedBy: now) == nil) == state.isActive)
    }

    @Test func openCleanupProtectsRecentRunsAndDoesNotTrustTheOldExpectedHead() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let liveHead = try await initialize(clone)
        var job = fixture.job
        job.execution?.finishedAt = Date().addingTimeInterval(-3_600)
        try await fixture.clean(state: "opened", head: liveHead, job: job)
        #expect(exists(clone))

        try await git(["commit", "--allow-empty", "-m", "Old head replaced on GitLab"], in: clone)
        job.expectedHeadSHA = try await git(["rev-parse", "HEAD"], in: clone)
        job.execution?.finishedAt = fixture.finishedAt
        try await fixture.clean(state: "opened", head: liveHead, job: job)
        #expect(exists(clone))
    }

    @Test func checkoutSelectionUsesTheMatchingLinkedWorktree() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        let head = try await initialize(clone)
        let worktree = fixture.run.appending(path: "isolated work", directoryHint: .isDirectory)
        try await git(["worktree", "add", "--detach", worktree.path, head], in: clone)
        try await git(["commit", "--allow-empty", "-m", "Unpushed fix"], in: worktree)
        var job = fixture.job
        job.expectedHeadSHA = head

        #expect(await AssistantRunReclamation.checkout(in: [job], at: head, storage: fixture.storage)?.path == worktree.path)
        #expect(await AssistantRunReclamation.checkout(in: [job], at: String(repeating: "b", count: 40),
            storage: fixture.storage) == nil)
    }

    @Test(arguments: [false, true])
    func explicitCleanupRechecksActiveWorkAndPreservesSavedEvidence(_ startedAfterSelection: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let clone = try fixture.directory("repo")
        _ = try await initialize(clone)
        try Data("local edits".utf8).write(to: clone.appending(path: "local.patch"))
        let transcript = try fixture.directory("cli-output").appending(path: "stdout")
        try Data("log".utf8).write(to: transcript)
        let result = fixture.run.appending(path: "result.json")
        try Data("saved results".utf8).write(to: result)
        var finished = fixture.job
        finished.execution?.state = .blocked
        finished.execution?.finishedAt = Date().addingTimeInterval(-30)
        let selection = AssistantRunReclamation.clearableRuns(in: [finished], storage: fixture.storage)
        #expect(selection.count == 1)

        var running = finished
        running.execution?.state = .running
        let live = startedAfterSelection ? [running] : [finished]
        let cleared = await AssistantRunReclamation.clearSelectedRuns(selection, storage: fixture.storage) { live }

        #expect(cleared == (startedAfterSelection ? 0 : 1))
        #expect(exists(clone) == startedAfterSelection)
        #expect(exists(transcript) == startedAfterSelection)
        #expect(exists(result))
    }

    private struct Fixture {
        let home: URL
        let storage: InstallationStorage
        let run: URL
        let job: AssistantAutomationRunner.Handoff
        let finishedAt = Date().addingTimeInterval(-8 * 86_400)

        init(useLegacyStorage: Bool = false) throws {
            home = try makeAssistantRunFixtureHome()
            storage = InstallationStorage(bundleIdentifier: "test.mergetether", home: home)
            let id = UUID()
            run = (useLegacyStorage ? storage.legacyRuns : storage.runs).appending(path: id.uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
            job = .init(id: id, key: .init(assistant: .codex,
                work: .init(host: "gitlab.example.test", projectID: 7, iid: 11), username: "me", workspace: "", access: .gitLabRead),
                title: "Run", prompt: "Run", createdAt: finishedAt, allowsPush: false,
                execution: .init(state: .succeeded, finishedAt: finishedAt, workingDirectory: run.path))
        }

        func remove() { try? FileManager.default.removeItem(at: home) }

        func directory(_ relativePath: String) throws -> URL {
            let directory = run.appending(path: relativePath, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        }

        func clean(state: String, head: String, authorize: Bool = true, job: AssistantAutomationRunner.Handoff? = nil) async throws {
            let observedAt = Date()
            let request = try JSONDecoder().decode(GitLabMergeRequest.self, from: Data(requestJSON(state: state, head: head).utf8))
            let candidate = try #require(AssistantRunReclamation.candidate(job ?? self.job, storage: storage, finishedBy: observedAt))
            await AssistantRunReclamation.reclaimObservedRuns([candidate], observation: .terminal(request), readStartedAt: observedAt) { _ in authorize }
        }

        func requestJSON(state: String, head: String) -> String {
            #"{"project_id":7,"iid":11,"author":{"id":21,"username":"me","name":"Viewer"},"title":"Fixture","web_url":"https://gitlab.example.test/team/repo/-/merge_requests/11","state":"\#(state)","sha":"\#(head)","source_branch":"feature","target_branch":"main","labels":[]}"#
        }
    }

    private func exists(_ path: URL) -> Bool { FileManager.default.fileExists(atPath: path.path) }

    private func initialize(_ directory: URL) async throws -> String {
        try await git(["init", "--quiet"], in: directory)
        try Data("<project/>\n".utf8).write(to: directory.appending(path: "pom.xml"))
        try Data("target/\n".utf8).write(to: directory.appending(path: ".gitignore"))
        try await git(["add", "--", "pom.xml", ".gitignore"], in: directory)
        try await git(["commit", "-m", "Published tree"], in: directory)
        return try await git(["rev-parse", "HEAD"], in: directory)
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL, input: Data? = nil) async throws -> String {
        let result = try await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/git"),
            arguments: ["-c", "core.hooksPath=/dev/null", "-c", "user.email=fixture@example.test", "-c", "user.name=Fixture"] + arguments,
            environment: ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "GIT_CONFIG_NOSYSTEM": "1",
                          "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_ALLOW_PROTOCOL": "file"], currentDirectory: directory, input: input)
        try #require(result.exitCode == 0, "\(result.stderr)")
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

func makeAssistantRunFixtureHome() throws -> URL {
    // Foundation can leave Darwin's /var alias in this URL after resolving links.
    let path = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
    defer { free(path) }
    return URL(fileURLWithPath: String(cString: path)).appending(path: UUID().uuidString)
}
