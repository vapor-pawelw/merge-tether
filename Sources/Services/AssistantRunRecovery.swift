import Foundation

/// Keep local work independently of the disposable clone. A clean run creates no archive.
final class AssistantRunRecovery {
    static let directoryName = "Recovered Changes"
    private let run: AssistantRunDirectory
    private var archive: AssistantRunDirectory?

    init(in run: AssistantRunDirectory) { self.run = run }

    func save(_ bytes: Data, as name: String) -> Bool {
        guard !bytes.isEmpty else { return true }
        if archive == nil {
            archive = run.privateDirectory(Self.directoryName, allowExisting: true)?.privateDirectory(UUID().uuidString)
        }
        return archive?.save(bytes, as: name) == true
    }

    func finish(repository: AssistantRunRepository) -> Bool {
        guard archive != nil else { return true }
        let paths = repository.checkouts.map { String($0.path.dropFirst(run.path.count + 1)) }
        let source = String(repository.directory.path.dropFirst(run.path.count + 1))
        guard let manifest = try? JSONEncoder().encode(["repository": [source], "checkouts": paths]) else { return false }
        return save(manifest, as: "workspaces.json")
    }

    func discardIncomplete() {
        guard let archive, archive.removeContents() else { return }
        archive.removeIfEmpty()
        run.child(Self.directoryName)?.removeIfEmpty()
    }
}

extension AssistantRunRepository {
    func reclaim(in run: AssistantRunDirectory, anchors: [String], authorize: () async -> Bool) async {
        let recovery = AssistantRunRecovery(in: run)
        guard await preserveCommits(in: recovery, anchors: anchors),
              await preserveEdits(in: recovery), recovery.finish(repository: self),
              let current = await Self.inspect(directory, in: run), metadata.isCurrent,
              worktrees.allSatisfy(\.isCurrent), current.worktrees.map(\.path).sorted() == worktrees.map(\.path).sorted(),
              await authorize() else {
            recovery.discardIncomplete()
            return
        }
        // Even a partial removal can make the archive the only copy.
        _ = removeWorkspace()
    }

    private func preserveCommits(in recovery: AssistantRunRecovery, anchors: [String]) async -> Bool {
        var known = Set(anchors.filter(GlabService.isFullGitSHA))
        if let fetched = metadata.read("FETCH_HEAD") {
            for record in String(decoding: fetched, as: UTF8.self).split(separator: "\n") {
                if let sha = record.split(separator: "\t").first.map(String.init), GlabService.isFullGitSHA(sha) {
                    known.insert(sha)
                }
            }
        }
        var exclusions = [String]()
        for sha in known {
            guard let type = await Self.git(["cat-file", "-t", sha], in: directory) else { return false }
            if type.exitCode == 0, type.stdout == Data("commit\n".utf8) { exclusions.append(sha) }
        }
        // Expired reflogs can leave a reset edit or commit without any reference.
        // Inspect connectivity locally. Do not copy a shared alternate object pool.
        guard let loose = await Self.git(["fsck", "--connectivity-only", "--no-full", "--unreachable", "--no-progress"],
                                         in: directory), loose.exitCode == 0 else { return false }
        let unreachable = String(decoding: loose.stdout, as: UTF8.self).split(separator: "\n").compactMap { record -> String? in
            guard record.hasPrefix("unreachable "), let sha = record.split(separator: " ").last.map(String.init),
                  GlabService.isFullGitSHA(sha) else { return nil }
            return sha + "\n"
        }.joined()
        // Include detached worktrees but exclude objects promised by the remote,
        // which Git can report as unreachable in a partial clone.
        let revisions = ["rev-list", "--objects", "--no-object-names", "--exclude-promisor-objects",
                         "--stdin", "--all", "--reflog", "--not", "--remotes"] + exclusions
        guard let objects = await Self.git(revisions, in: directory, input: Data(unreachable.utf8)),
              objects.exitCode == 0 else { return false }
        guard !objects.stdout.isEmpty else { return true }
        guard let pack = await Self.git(["pack-objects", "--stdout", "--quiet"], in: directory, input: objects.stdout),
              pack.exitCode == 0, pack.stdout.starts(with: Data("PACK".utf8)) else { return false }
        return recovery.save(pack.stdout, as: "changes.pack") && recovery.save(objects.stdout, as: "objects.txt")
    }

    private static let patchOptions = ["diff", "--binary", "--full-index", "--no-ext-diff", "--no-textconv", "--no-renames"]

    private func preserveEdits(in recovery: AssistantRunRecovery) async -> Bool {
        for (index, checkout) in checkouts.enumerated() {
            // A --no-checkout clone has neither a worktree nor an index. Comparing the
            // absent index to HEAD would manufacture a deletion of every tracked file.
            if checkout === directory, metadata.entry("index") == nil, checkout.names() == [".git"] { continue }
            let prefix = "checkout-\(index)"
            let options = Self.patchOptions + ["--ignore-submodules=all"]
            guard let staged = await Self.git(options + ["--cached"], in: checkout), staged.exitCode == 0,
                  let unstaged = await Self.git(options, in: checkout), unstaged.exitCode == 0,
                  recovery.save(staged.stdout, as: "\(prefix)-staged.patch"),
                  recovery.save(unstaged.stdout, as: "\(prefix)-unstaged.patch"),
                  let others = await Self.git(["ls-files", "-z", "--others", "--exclude-standard"], in: checkout),
                  others.exitCode == 0,
                  let ignored = await Self.git(["ls-files", "-z", "--others", "--ignored", "--exclude-standard"], in: checkout),
                  ignored.exitCode == 0,
                  let indexFlags = await Self.git(["ls-files", "-z", "-v", "--cached"], in: checkout),
                  indexFlags.exitCode == 0 else { return false }
            let hidden = Self.records(indexFlags.stdout).compactMap { record -> String? in
                guard let flag = record.first, flag == "S" || flag.isLowercase else { return nil }
                return String(record.dropFirst(2))
            }
            let files = Self.records(others.stdout) + Self.records(ignored.stdout).filter { !Self.isBuildProduct($0) } + hidden
            for (file, path) in files.enumerated() {
                let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard let name = parts.last, !name.isEmpty,
                      let folder = parts.dropLast().reduce(checkout as AssistantRunDirectory?, { $0?.child($1) }) else { return false }
                guard let entry = folder.entry(name) else {
                    // A sparse checkout can omit a skip-worktree path entirely.
                    if hidden.contains(path), folder.names()?.contains(name) == false { continue }
                    return false
                }
                guard entry.isOwned, entry.isFile || entry.isLink,
                      let patch = await Self.git(Self.patchOptions + ["--no-index", "--", "/dev/null", path], in: checkout),
                      patch.exitCode == 1, !patch.stdout.isEmpty,
                      recovery.save(patch.stdout, as: "\(prefix)-file-\(file).patch") else { return false }
            }
            if !staged.stdout.isEmpty || !unstaged.stdout.isEmpty || !files.isEmpty {
                guard let head = await Self.git(["rev-parse", "--verify", "HEAD"], in: checkout), head.exitCode == 0,
                      recovery.save(head.stdout, as: "\(prefix)-head.txt") else { return false }
            }
        }
        return true
    }

    private static func isBuildProduct(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard let file = parts.last else { return false }
        if [".patch", ".diff", ".rej"].contains(where: file.lowercased().hasSuffix) { return false }
        let directories: Set<Substring> = ["target", "build", ".build", "DerivedData", ".dart_tool", ".gradle", "node_modules"]
        return file == ".DS_Store" || parts.dropLast().contains(where: directories.contains)
    }
}
