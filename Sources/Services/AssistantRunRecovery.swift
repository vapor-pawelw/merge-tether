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
        guard await Self.savePack(objects.stdout, in: directory, to: recovery, as: "changes.pack") else { return false }
        return recovery.save(objects.stdout, as: "objects.txt")
    }

    private static let patchOptions = ["diff", "--binary", "--full-index", "--no-ext-diff", "--no-textconv", "--no-renames"]

    private static func savePack(_ objects: Data, in repository: AssistantRunDirectory,
                                 to recovery: AssistantRunRecovery, as name: String) async -> Bool {
        guard let pack = await git(["pack-objects", "--stdout", "--quiet"], in: repository, input: objects),
              pack.exitCode == 0, pack.stdout.starts(with: Data("PACK".utf8)) else { return false }
        return recovery.save(pack.stdout, as: name)
    }

    /// A combined diff cannot reproduce the index stages or a binary conflict resolution.
    /// Preserve those objects and snapshot the working files as individual patches.
    private static func preserveIndex(in checkout: AssistantRunDirectory, to recovery: AssistantRunRecovery,
                                      prefix: String) async -> (individual: Set<String>, conflicts: Set<String>)? {
        guard let index = await git(["ls-files", "-z", "-v", "--stage"], in: checkout), index.exitCode == 0,
              let entries = String(data: index.stdout, encoding: .utf8) else { return nil }
        var individual = Set<String>(), conflicts = Set<String>(), objects = Set<String>()
        var stages = Data()
        for record in entries.split(separator: "\0") {
            if record.hasPrefix("H "), !record.hasPrefix("H 160000 ") { continue }
            guard let separator = record.firstIndex(of: "\t") else { return nil }
            let fields = record[..<separator].split(separator: " ")
            guard fields.count == 4 else { return nil }
            let path = String(record[record.index(after: separator)...])
            if fields[1] == "160000" {
                // A populated gitlink may own another index and unpublished changes.
                guard fields[3] == "0", fileIsPresent(path, in: checkout, allowEmptyDirectory: true) == false else { return nil }
                continue
            }
            individual.insert(path)
            guard fields[3] != "0" else { continue }
            guard GlabService.isFullGitSHA(String(fields[2])) else { return nil }
            conflicts.insert(path)
            objects.insert(String(fields[2]))
            stages.append(contentsOf: record.dropFirst(2).utf8)
            stages.append(0)
        }
        if !conflicts.isEmpty {
            let ids = Data((objects.sorted().joined(separator: "\n") + "\n").utf8)
            guard await savePack(ids, in: checkout, to: recovery, as: "\(prefix)-conflicts.pack"),
                  recovery.save(stages, as: "\(prefix)-conflicts.index") else { return nil }
        }
        return (individual, conflicts)
    }

    private func preserveEdits(in recovery: AssistantRunRecovery) async -> Bool {
        for (index, checkout) in checkouts.enumerated() {
            let prefix = "checkout-\(index)"
            guard let savedIndex = await Self.preserveIndex(in: checkout, to: recovery, prefix: prefix) else { return false }
            var changed = !savedIndex.conflicts.isEmpty
            // A --no-checkout clone may contain a patch or other local files. Diffing
            // a missing index would produce fake deletions and require missing blobs.
            if checkout !== directory || metadata.entry("index") != nil {
                let paths = ["--"] + savedIndex.conflicts.sorted().map { ":(exclude,literal)\($0)" }
                let stagedOptions = Self.patchOptions + ["--cached", "--ignore-submodules=none"] + paths
                let unstagedOptions = Self.patchOptions + ["--ignore-submodules=all"] + paths
                guard let staged = await Self.git(stagedOptions, in: checkout), staged.exitCode == 0,
                      let unstaged = await Self.git(unstagedOptions, in: checkout), unstaged.exitCode == 0,
                      recovery.save(staged.stdout, as: "\(prefix)-staged.patch"),
                      recovery.save(unstaged.stdout, as: "\(prefix)-unstaged.patch") else { return false }
                changed = changed || !staged.stdout.isEmpty || !unstaged.stdout.isEmpty
            }
            guard let others = await Self.git(["ls-files", "-z", "--others", "--exclude-standard"], in: checkout),
                  others.exitCode == 0,
                  let ignored = await Self.git(["ls-files", "-z", "--others", "--ignored", "--exclude-standard"], in: checkout),
                  ignored.exitCode == 0 else { return false }
            let local = Self.records(ignored.stdout).filter { !Self.isBuildProduct($0) }
            let files = Self.records(others.stdout) + local + savedIndex.individual.sorted()
            for (file, path) in files.enumerated() {
                guard !Task.isCancelled, let present = Self.fileIsPresent(path, in: checkout) else { return false }
                if !present && savedIndex.individual.contains(path) { continue }
                guard present, let patch = await Self.git(Self.patchOptions + ["--no-index", "--", "/dev/null", path], in: checkout),
                      patch.exitCode == 1, !patch.stdout.isEmpty,
                      recovery.save(patch.stdout, as: "\(prefix)-file-\(file).patch") else { return false }
                changed = true
            }
            if changed {
                guard let head = await Self.git(["rev-parse", "--verify", "--quiet", "HEAD"], in: checkout),
                      head.exitCode == 0 || head.exitCode == 1 else { return false }
                let base = head.exitCode == 0 ? head.stdout : Data("unborn\n".utf8)
                guard recovery.save(base, as: "\(prefix)-head.txt") else { return false }
            }
        }
        return true
    }

    /// Missing parent folders are normal for a sparse checkout. Existing inaccessible
    /// paths and symlink ancestors must still block removal.
    private static func fileIsPresent(_ path: String, in checkout: AssistantRunDirectory,
                                      allowEmptyDirectory: Bool = false) -> Bool? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var folder = checkout
        for (index, name) in parts.enumerated() {
            guard !name.isEmpty, name != ".", name != ".." else { return nil }
            guard let entry = folder.entry(name) else { return folder.names()?.contains(name) == false ? false : nil }
            guard entry.isOwned else { return nil }
            if index == parts.count - 1 {
                if allowEmptyDirectory, entry.isDirectory, folder.child(name)?.names()?.isEmpty == true { return false }
                return entry.isFile || entry.isLink ? true : nil
            }
            guard let child = folder.child(name) else { return nil }
            folder = child
        }
        return nil
    }

    private static func isBuildProduct(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard let file = parts.last else { return false }
        if [".patch", ".diff", ".rej"].contains(where: file.lowercased().hasSuffix) { return false }
        let directories: Set<Substring> = ["target", "build", ".build", "DerivedData", ".dart_tool", ".gradle", "node_modules"]
        return file == ".DS_Store" || parts.dropLast().contains(where: directories.contains)
    }
}
