import Darwin
import Foundation

enum AssistantRunReclamation {
    typealias Handoff = AssistantAutomationRunner.Handoff
    struct Candidate: Equatable, Sendable {
        let id: UUID
        let work: AssistantAutomationRunner.MergeRequestWork
        let path: String
        let finishedAt: Date
        let state: AssistantJobExecution.State
        let expectedHead: String?
    }

    enum Observation: Sendable {
        case terminal(GitLabMergeRequest)
        case offBoard(GitLabMergeRequest)
        case excludedSource
        case visible
    }

    private static let rawLogLifetime: TimeInterval = 7 * 24 * 60 * 60
    private static let rawLogTailBytes = 128 * 1024
    private static let claims = Claims()
    @MainActor private static var clearingWork: Set<AssistantAutomationRunner.MergeRequestWork> = []

    private actor Claims {
        private var paths: Set<String> = []
        func acquire(_ path: String) -> Bool { paths.insert(path).inserted }
        func release(_ path: String) { paths.remove(path) }
    }

    static func runPath(for job: Handoff, storage: InstallationStorage = .current) -> String? {
        guard let path = job.execution?.workingDirectory, [storage.runs, storage.legacyRuns].contains(where: {
            $0.appending(path: job.id.uuidString, directoryHint: .isDirectory).path == path
        }) else { return nil }
        return path
    }

    static func hasCheckout(for job: Handoff) -> Bool {
        guard let path = runPath(for: job), let run = AssistantRunDirectory.open(path) else { return false }
        return !discoverRepositories(in: run, limit: 1).isEmpty
    }

    static func candidate(_ job: Handoff, storage: InstallationStorage, finishedBy: Date) -> Candidate? {
        guard let execution = job.execution, !execution.state.isActive,
              execution.pendingWorkerAudit == nil, let finishedAt = execution.finishedAt, finishedAt <= finishedBy,
              let path = runPath(for: job, storage: storage) else { return nil }
        return Candidate(id: job.id, work: job.key.work, path: path, finishedAt: finishedAt,
                         state: execution.state, expectedHead: job.expectedHeadSHA)
    }

    /// Avoid GitLab reads for runs whose repository was already reclaimed.
    static func hasFilesToInspect(_ candidate: Candidate, isListedOpen: Bool, at now: Date) -> Bool {
        guard let run = AssistantRunDirectory.open(candidate.path) else { return false }
        if !temporaryBuilds(in: run).isEmpty { return true }
        guard !isListedOpen else { return false }
        if candidate.state == .succeeded,
           expiredRawLogs(in: run, finishedAt: candidate.finishedAt, now: now) != nil { return true }
        return !discoverRepositories(in: run, limit: 1).isEmpty
    }

    /// Keep the queue's disk reservation until the worker has released its private build products.
    @MainActor
    static func reclaimGeneratedFiles(after handoff: Handoff, storage: InstallationStorage = .current,
                                      authorize: @escaping @MainActor @Sendable () -> Bool = { true }) async {
        guard let candidate = candidate(handoff, storage: storage, finishedBy: Date()) else { return }
        let task = Task.detached(priority: .utility) {
            await reclaim(candidate, trimLogsAt: nil, anchors: nil) { !Task.isCancelled && authorize() }
        }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    @MainActor
    static func reclaimObservedRuns(_ candidates: [Candidate], observation: Observation, readStartedAt: Date,
                                    authorize: @escaping @MainActor @Sendable (Candidate) -> Bool) async {
        guard let work = candidates.first?.work, !isClearing(work), !AssistantAutomationRunner.isWorking(on: work) else { return }
        let anchors: [String]?
        let confirmedTerminal: Bool
        switch observation {
        case .terminal(let request), .offBoard(let request):
            guard request.projectID == work.projectID, request.iid == work.iid,
                  request.webURL.isChangeRequest(host: work.host, iid: work.iid),
                  let head = request.sha, GlabService.isFullGitSHA(head) else { return }
            if case .terminal = observation {
                guard [.closed, .merged].contains(request.state) else { return }
                confirmedTerminal = true
            } else {
                guard request.isOpen else { return }
                confirmedTerminal = false
            }
            let diff = request.diffRefs.flatMap { $0.headSHA == head ? $0 : nil }
            anchors = [head, diff?.baseSHA, diff?.startSHA].compactMap { $0 }.filter(GlabService.isFullGitSHA)
        case .excludedSource:
            anchors = []
            confirmedTerminal = false
        case .visible:
            anchors = nil
            confirmedTerminal = false
        }
        clearingWork.insert(work)
        defer { clearingWork.remove(work) }
        let task = Task.detached(priority: .utility) {
            for candidate in candidates where candidate.work == work {
                guard !Task.isCancelled else { return }
                if case .visible = observation {
                    guard let run = AssistantRunDirectory.open(candidate.path), !temporaryBuilds(in: run).isEmpty else { continue }
                }
                let trimLogsAt = confirmedTerminal && candidate.state == .succeeded ? readStartedAt : nil
                await reclaim(candidate, trimLogsAt: trimLogsAt, anchors: anchors) {
                    !Task.isCancelled && !AssistantAutomationRunner.isWorking(on: work) && authorize(candidate)
                }
            }
        }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    @MainActor
    static func isClearing(_ work: AssistantAutomationRunner.MergeRequestWork) -> Bool {
        clearingWork.contains(work)
    }

    @MainActor
    static func clearableRuns(in jobs: [Handoff], for work: AssistantAutomationRunner.MergeRequestWork? = nil,
                              storage: InstallationStorage = .current, now: Date = Date()) -> [Candidate] {
        let busy = Set(jobs.filter { $0.execution?.state.isActive == true || $0.execution?.pendingWorkerAudit != nil }
            .map(\.key.work))
        return jobs.compactMap { job in
            guard work == nil || job.key.work == work, !busy.contains(job.key.work),
                  !isClearing(job.key.work), !AssistantAutomationRunner.isWorking(on: job.key.work),
                  let candidate = candidate(job, storage: storage, finishedBy: now),
                  let run = AssistantRunDirectory.open(candidate.path),
                  run.child("cli-output") != nil || !temporaryBuilds(in: run).isEmpty
                    || !discoverRepositories(in: run, limit: 1).isEmpty else { return nil }
            return candidate
        }
    }

    @MainActor
    static func clearSelectedRuns(_ selected: [Candidate], storage: InstallationStorage = .current,
                                  jobs: @escaping @MainActor @Sendable () -> [Handoff]) async -> Int {
        let snapshot = jobs()
        let permitted = Set(clearableRuns(in: snapshot, storage: storage).map(\.id))
        let approved = selected.filter { permitted.contains($0.id) }
        let workByID = Dictionary(approved.compactMap { candidate in
            snapshot.first(where: { $0.id == candidate.id && $0.execution?.workingDirectory == candidate.path })
                .map { (candidate.id, $0.key.work) }
        }, uniquingKeysWith: { first, _ in first })
        let reserved = Set(workByID.values)
        clearingWork.formUnion(reserved)
        defer { clearingWork.subtract(reserved) }
        let task = Task.detached(priority: .utility) {
            var cleared = 0
            for candidate in approved {
                guard !Task.isCancelled, let work = workByID[candidate.id] else { continue }
                if await clearOwnedFiles(candidate, authorize: {
                    let current = jobs()
                    guard !AssistantAutomationRunner.isWorking(on: work),
                          !current.contains(where: {
                              $0.key.work == work && ($0.execution?.state.isActive == true || $0.execution?.pendingWorkerAudit != nil)
                          }) else { return false }
                    let owners = current.filter { $0.id == candidate.id || $0.execution?.workingDirectory == candidate.path }
                    guard owners.count == 1, let owner = owners.first, owner.key.work == work else { return false }
                    return Self.candidate(owner, storage: storage, finishedBy: Date()) == candidate
                }) { cleared += 1 }
            }
            return cleared
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private static func clearOwnedFiles(_ candidate: Candidate,
                                        authorize: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        guard await claims.acquire(candidate.path) else { return false }
        let cleared = await clearClaimedFiles(candidate, authorize: authorize)
        await claims.release(candidate.path)
        return cleared
    }

    private static func clearClaimedFiles(_ candidate: Candidate,
                                          authorize: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        guard let run = AssistantRunDirectory.open(candidate.path), !hasProcess(in: run.path), await authorize() else { return false }
        var complete = true
        for directory in discoverRepositories(in: run) {
            guard !Task.isCancelled, await authorize(), !hasProcess(in: run.path) else { return false }
            guard let repository = await AssistantRunRepository.inspect(directory, in: run),
                  await authorize(), !hasProcess(in: run.path), repository.removeWorkspace() else {
                complete = false
                continue
            }
        }
        guard !Task.isCancelled, await authorize(), !hasProcess(in: run.path) else { return false }
        if let logs = run.child("cli-output") {
            if logs.removeContents() { logs.removeIfEmpty() }
            else { complete = false }
        }
        let reclaimed = await reclaimTemporaryFiles(in: run, authorize: authorize)
        return complete && reclaimed
    }

    /// Resolve at click time because an agent can create or lose its checkout after the menu is drawn.
    static func checkout(in jobs: [Handoff], at head: String?, includeLocalCommits: Bool = false,
                         storage: InstallationStorage = .current) async -> URL? {
        guard head.map(GlabService.isFullGitSHA) ?? includeLocalCommits else { return nil }
        let task = Task.detached(priority: .utility) { () -> URL? in
            for job in jobs.sorted(by: { $0.createdAt > $1.createdAt }) {
                guard !Task.isCancelled, let path = runPath(for: job, storage: storage),
                      let run = AssistantRunDirectory.open(path) else { continue }
                for directory in discoverRepositories(in: run) {
                    if let checkout = await AssistantRunRepository.checkout(in: directory, run: run, at: head,
                            includeLocalCommits: includeLocalCommits || job.expectedHeadSHA == head) {
                        return checkout
                    }
                }
            }
            return nil
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private static func reclaim(_ candidate: Candidate, trimLogsAt: Date?, anchors: [String]?,
                                authorize: @escaping @MainActor @Sendable () -> Bool) async {
        guard await claims.acquire(candidate.path) else { return }
        await reclaimClaimedRun(candidate, trimLogsAt: trimLogsAt, anchors: anchors, authorize: authorize)
        await claims.release(candidate.path)
    }

    private static func reclaimClaimedRun(_ candidate: Candidate, trimLogsAt: Date?, anchors: [String]?,
                                          authorize: @escaping @MainActor @Sendable () -> Bool) async {
        guard await authorize(), let run = AssistantRunDirectory.open(candidate.path), !hasProcess(in: run.path) else { return }
        if let trimLogsAt, await authorize() {
            trimExpiredRawLogs(in: run, finishedAt: candidate.finishedAt, now: trimLogsAt)
        }
        _ = await reclaimTemporaryFiles(in: run, authorize: authorize)
        for directory in discoverRepositories(in: run) {
            guard await authorize(), !hasProcess(in: run.path) else { return }
            guard let repository = await AssistantRunRepository.inspect(directory, in: run) else { continue }
            if let anchors {
                let known = anchors + [candidate.expectedHead].compactMap { $0 }
                await repository.reclaim(in: run, anchors: known) { await authorize() && !hasProcess(in: run.path) }
            } else {
                await repository.reclaimGeneratedFiles(authorize: authorize)
            }
        }
        if await authorize() { run.child("tmp")?.removeIfEmpty() }
    }

    private static func expiredRawLogs(in run: AssistantRunDirectory, finishedAt: Date, now: Date)
        -> (AssistantRunDirectory, [(String, AssistantRunDirectory.Entry)])? {
        let cutoff = now.addingTimeInterval(-rawLogLifetime)
        guard finishedAt <= cutoff, let logs = run.child("cli-output") else { return nil }
        let expired = ["stdout", "stderr"].compactMap { name -> (String, AssistantRunDirectory.Entry)? in
            guard let entry = logs.entry(name), entry.isFile, entry.isOwned,
                  entry.modified <= cutoff, entry.bytes > rawLogTailBytes else { return nil }
            return (name, entry)
        }
        return expired.isEmpty ? nil : (logs, expired)
    }

    private static func trimExpiredRawLogs(in run: AssistantRunDirectory, finishedAt: Date, now: Date) {
        guard let (logs, expired) = expiredRawLogs(in: run, finishedAt: finishedAt, now: now) else { return }
        for (name, entry) in expired {
            guard let handle = logs.openFile(name, matching: entry, writable: true) else { continue }
            do {
                try handle.seek(toOffset: UInt64(entry.bytes - Int64(rawLogTailBytes)))
                guard let tail = try handle.read(upToCount: rawLogTailBytes), tail.count == rawLogTailBytes,
                      try handle.seekToEnd() == UInt64(entry.bytes) else { continue }
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: tail)
                try handle.truncate(atOffset: UInt64(tail.count))
            } catch {
                Log.monitor.error("Could not compact an expired assistant run log")
            }
        }
    }

    private static func temporaryBuilds(in run: AssistantRunDirectory) -> [AssistantRunDirectory] {
        guard let tmp = run.child("tmp") else { return [] }
        let pub = AssistantJobInvocation.pubCacheName
        let pubFolders = ["hosted", "hosted-hashes", "git", "global_packages", "_temp", "active_roots", "bin", "log"]
        return (tmp.names() ?? []).compactMap { name in
            if name == AssistantJobInvocation.buildDirectoryName, let build = tmp.child(name),
               build.entry(".git") == nil { return build }
            // Older workers used mktemp suffixes. A similar name alone does not identify a package cache.
            guard name == pub || name.hasPrefix(pub + "-") || name.hasPrefix(pub + ".") || name.hasPrefix(pub + "_"),
                  let cache = tmp.child(name), let names = cache.names(),
                  names.allSatisfy({ pubFolders.contains($0) || ["README.md", ".DS_Store"].contains($0) }),
                  names.isEmpty || pubFolders.contains(where: { cache.child($0) != nil }) else { return nil }
            return cache
        }
    }

    private static func reclaimTemporaryFiles(in run: AssistantRunDirectory,
                                               authorize: @MainActor @Sendable () -> Bool) async -> Bool {
        guard let tmp = run.child("tmp") else { return true }
        guard !Task.isCancelled, await authorize(), !hasProcess(in: run.path) else { return false }
        reclaimJavaTemporaryFiles(in: tmp)
        var complete = true
        for directory in temporaryBuilds(in: run) {
            guard !Task.isCancelled, await authorize(), !hasProcess(in: run.path) else { return false }
            if directory.removeContents() { directory.removeIfEmpty() }
            if directory.isCurrent { complete = false }
        }
        tmp.removeIfEmpty()
        return complete
    }

    private static func reclaimJavaTemporaryFiles(in tmp: AssistantRunDirectory) {
        let magic: Set<Data> = [Data([0xca, 0xfe, 0xc0, 0xc0]), Data([0xc0, 0xc0, 0xfe, 0xca])]
        for name in tmp.names() ?? [] where name.hasPrefix("hsperfdata_") {
            guard let statistics = tmp.child(name) else { continue }
            for file in statistics.names() ?? [] where Int32(file).map({ $0 > 0 && String($0) == file }) == true {
                guard let pid = Int32(file), kill(pid, 0) == -1, errno == ESRCH,
                      let entry = statistics.entry(file), let handle = statistics.openFile(file, matching: entry),
                      let header = try? handle.read(upToCount: 4), magic.contains(header) else { continue }
                statistics.unlink(file, matching: entry)
            }
            statistics.removeIfEmpty()
        }
    }

    private static func hasProcess(in path: String) -> Bool {
        let user = geteuid()
        let estimate = Int(proc_listpids(UInt32(PROC_UID_ONLY), user, nil, 0))
        guard estimate > 0 else { return true }
        var pids = [pid_t](repeating: 0, count: estimate / MemoryLayout<pid_t>.size + 128)
        let bytes = pids.withUnsafeMutableBytes {
            proc_listpids(UInt32(PROC_UID_ONLY), user, $0.baseAddress, Int32($0.count))
        }
        guard bytes > 0, Int(bytes) < pids.count * MemoryLayout<pid_t>.size else { return true }
        for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size) where pid > 0 {
            var info = proc_vnodepathinfo()
            let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { continue }
            let workingDirectory = withUnsafeBytes(of: info.pvi_cdir.vip_path) {
                String(validatingCString: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if let workingDirectory, workingDirectory == path || workingDirectory.hasPrefix(path + "/") { return true }
        }
        return false
    }

    private static func discoverRepositories(in run: AssistantRunDirectory, limit: Int = .max) -> [AssistantRunDirectory] {
        var repositories: [AssistantRunDirectory] = []
        let caches = Set(temporaryBuilds(in: run).map(\.path))
        func visit(_ folder: AssistantRunDirectory) {
            guard !Task.isCancelled, repositories.count < limit, !caches.contains(folder.path) else { return }
            if let git = folder.entry(".git") {
                if folder !== run, git.isDirectory { repositories.append(folder) }
                return
            }
            if folder !== run, AssistantRunRepository.isBareRepository(folder) {
                repositories.append(folder)
                return
            }
            // Open one child at a time. A wide dependency cache must not exhaust the
            // descriptor budget or crowd later siblings out of the search.
            let names = (folder.names() ?? []).filter(isWorkspaceDirectoryName)
            for name in names.filter({ $0 != "tmp" }) + names.filter({ $0 == "tmp" }) {
                guard repositories.count < limit, !Task.isCancelled else { return }
                guard let child = folder.child(name) else { continue }
                visit(child)
            }
        }
        visit(run)
        return repositories
    }

    static func isWorkspaceDirectoryName(_ name: String) -> Bool {
        let preservedNames = ["approval", "checkpoint", "draft", "evidence", "proof", "receipt"]
        return !name.isEmpty && !name.hasPrefix(".") && name != "cli-output" && name != AssistantRunRecovery.directoryName
            && !preservedNames.contains(where: name.lowercased().contains)
    }
}
