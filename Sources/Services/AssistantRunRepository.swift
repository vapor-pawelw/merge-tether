import Foundation

/// Locally inspects Git repositories inside a single run. Git never contacts a remote.
struct AssistantRunRepository {
    let directory: AssistantRunDirectory
    let metadata: AssistantRunDirectory
    let worktrees: [AssistantRunDirectory]

    var checkouts: [AssistantRunDirectory] {
        directory === metadata ? worktrees : [directory] + worktrees
    }

    static func isBareRepository(_ directory: AssistantRunDirectory) -> Bool {
        directory.entry("HEAD")?.isFile == true && directory.entry("config")?.isFile == true
            && directory.entry("objects")?.isDirectory == true && directory.entry("refs")?.isDirectory == true
    }

    static func inspect(_ directory: AssistantRunDirectory, in run: AssistantRunDirectory) async -> Self? {
        let bare = directory.entry(".git") == nil && isBareRepository(directory)
        guard let metadata = bare ? directory : directory.child(".git"), metadata.isCurrent,
              metadataTreeIsLocal(metadata, depth: 0),
              metadata.entry("commondir") == nil, metadata.entry("modules") == nil,
              metadata.child("info")?.entry("grafts") == nil,
              metadata.child("objects")?.child("info")?.entry("http-alternates") == nil,
              let config = metadata.read("config"),
              let configuration = await git(["config", "--file", "-", "--no-includes", "--null", "--list"], in: directory, input: config),
              configuration.exitCode == 0, supportedConfig(configuration.stdout, bare: bare),
              await supportedWorktreeConfigs(metadata, in: directory),
              let worktrees = registeredWorktrees(metadata: metadata, in: run),
              let gitDir = await git(["rev-parse", "--absolute-git-dir"], in: directory), gitDir.exitCode == 0,
              gitDir.stdout == Data((metadata.path + "\n").utf8) else { return nil }
        return Self(directory: directory, metadata: metadata, worktrees: worktrees)
    }

    static func checkout(in directory: AssistantRunDirectory, run: AssistantRunDirectory, at head: String?,
                         includeLocalCommits: Bool) async -> URL? {
        let bare = directory.entry(".git") == nil && isBareRepository(directory)
        guard let metadata = bare ? directory : directory.child(".git") else { return nil }
        let linked = registeredWorktrees(metadata: metadata, in: run, includeLocked: true) ?? []
        for checkout in linked + (bare ? [] : [directory]) {
            guard let actual = await git(["rev-parse", "--verify", "HEAD"], in: checkout), actual.exitCode == 0 else { continue }
            guard let head else {
                return URL(fileURLWithPath: checkout.path, isDirectory: true)
            }
            if actual.stdout == Data((head + "\n").utf8) {
                return URL(fileURLWithPath: checkout.path, isDirectory: true)
            }
            if includeLocalCommits,
               let ancestry = await git(["merge-base", "--is-ancestor", head, "HEAD"], in: checkout), ancestry.exitCode == 0 {
                return URL(fileURLWithPath: checkout.path, isDirectory: true)
            }
        }
        return nil
    }

    /// Only inspected repositories reach explicit removal, so no worktree metadata outside this run is removed.
    func removeWorkspace() -> Bool {
        for checkout in worktrees + [directory] {
            guard checkout.removeContents() else { return false }
            checkout.removeIfEmpty()
            guard !checkout.isCurrent else { return false }
        }
        return true
    }

    func reclaimGeneratedFiles(authorize: @MainActor @Sendable () -> Bool) async {
        for checkout in checkouts {
            guard let tracked = await Self.git(["ls-files", "-z"], in: checkout), tracked.exitCode == 0 else { continue }
            for path in Set(Self.records(tracked.stdout)) where path == "pom.xml" || path.hasSuffix("/pom.xml") {
                let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard let project = parts.dropLast().reduce(checkout as AssistantRunDirectory?, { $0?.child($1) }),
                      project.entry("pom.xml")?.isFile == true, let target = project.child("target"),
                      target.entry(".git") == nil else { continue }
                let relative = (parts.dropLast() + ["target"]).joined(separator: "/")
                let ignorePath = "./" + relative
                guard let ignored = await Self.git(["check-ignore", "-z", "--stdin"], in: checkout, input: Data((ignorePath + "\0").utf8)),
                      ignored.exitCode == 0, Self.records(ignored.stdout) == [ignorePath],
                      let paths = await Self.git(["ls-files", "-z", "--", relative], in: checkout), paths.exitCode == 0, paths.stdout.isEmpty,
                      await authorize() else { continue }
                for name in ["classes", "test-classes"] {
                    if let classes = target.child(name) { Self.reclaimClassFiles(classes, depth: 0) }
                }
                target.removeIfEmpty()
            }
        }
    }

    private static func registeredWorktrees(metadata: AssistantRunDirectory, in run: AssistantRunDirectory,
                                            includeLocked: Bool = false) -> [AssistantRunDirectory]? {
        guard metadata.entry("worktrees") != nil else { return [] }
        guard let registrations = metadata.child("worktrees"), let names = registrations.names() else { return nil }
        var worktrees: [AssistantRunDirectory] = []
        for name in names {
            guard let registration = registrations.child(name), includeLocked || registration.entry("locked") == nil,
                  registration.read("commondir") == Data("../..\n".utf8),
                  let gitPath = registration.read("gitdir").flatMap({ String(data: $0, encoding: .utf8) }),
                  gitPath.hasPrefix(run.path + "/"), gitPath.hasSuffix("/.git\n") else { return nil }
            let path = gitPath.dropFirst(run.path.count + 1).dropLast("/.git\n".count)
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !parts.isEmpty, parts.allSatisfy({ AssistantRunReclamation.isWorkspaceDirectoryName(String($0)) }) else { return nil }
            // A removed worktree can leave a registration. Distinguish an absent component
            // from an existing link, an unreadable directory, or a mismatched back-pointer.
            var worktree = run
            for part in parts {
                let name = String(part)
                guard let next = worktree.child(name) else {
                    guard worktree.names()?.contains(name) == false, worktree.entry(name) == nil else { return nil }
                    break
                }
                worktree = next
            }
            guard worktree.path + "/.git\n" == gitPath else { continue }
            guard worktree.read(".git") == Data("gitdir: \(registration.path)\n".utf8) else { return nil }
            worktrees.append(worktree)
        }
        return worktrees
    }

    private static func metadataTreeIsLocal(_ directory: AssistantRunDirectory, depth: Int) -> Bool {
        guard depth < 16, let names = directory.names() else { return false }
        for name in names {
            guard let entry = directory.entry(name), entry.isOwned,
                  !name.hasSuffix(".lock") else { return false }
            if entry.isDirectory {
                guard let child = directory.child(name), metadataTreeIsLocal(child, depth: depth + 1) else { return false }
            } else if !entry.isFile { return false }
        }
        return true
    }

    private static func supportedConfig(_ bytes: Data, bare: Bool) -> Bool {
        let coreKeys: Set<String> = ["core.repositoryformatversion", "core.filemode", "core.bare", "core.logallrefupdates",
            "core.ignorecase", "core.precomposeunicode", "core.symlinks", "core.autocrlf", "core.eol"]
        let entries = records(bytes)
        if bare, entries.filter({ $0 == "core.bare" || $0.hasPrefix("core.bare\n") }) != ["core.bare\ntrue"] { return false }
        return entries.allSatisfy { record in
            let key = record.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            return coreKeys.contains(key) || key.hasPrefix("user.") || key.hasPrefix("branch.")
                || ["extensions.partialclone", "extensions.worktreeconfig"].contains(key)
                || (key.hasPrefix("remote.") && [".url", ".fetch", ".tagopt", ".promisor", ".partialclonefilter"].contains(where: key.hasSuffix))
        }
    }

    /// Sparse checkouts enable per-worktree config. Accept only the sparse index
    /// settings, never includes, filters or a redirect to another working tree.
    private static func supportedWorktreeConfigs(_ metadata: AssistantRunDirectory,
                                                  in repository: AssistantRunDirectory) async -> Bool {
        var directories = [metadata]
        if let registrations = metadata.child("worktrees") {
            guard let names = registrations.names() else { return false }
            for name in names {
                guard let registration = registrations.child(name) else { return false }
                directories.append(registration)
            }
        }
        for directory in directories where directory.entry("config.worktree") != nil {
            guard let config = directory.read("config.worktree"),
                  let parsed = await git(["config", "--file", "-", "--no-includes", "--null", "--list"], in: repository, input: config),
                  parsed.exitCode == 0, records(parsed.stdout).allSatisfy({ record in
                      let key = record.prefix { $0 != "\n" }
                      return ["core.sparsecheckout", "core.sparsecheckoutcone", "index.sparse"].contains(String(key))
                  }) else { return false }
        }
        return true
    }

    private static func reclaimClassFiles(_ directory: AssistantRunDirectory, depth: Int) {
        guard depth < 32, directory.entry(".git") == nil, let names = directory.names() else { return }
        for name in names where !name.hasPrefix(".") {
            if let child = directory.child(name) {
                reclaimClassFiles(child, depth: depth + 1)
            } else if name.hasSuffix(".class"), let entry = directory.entry(name),
                      let handle = directory.openFile(name, matching: entry),
                      let header = try? handle.read(upToCount: 8), isJavaClassHeader(header) {
                directory.unlink(name, matching: entry)
            }
        }
        directory.removeIfEmpty()
    }

    private static func isJavaClassHeader(_ bytes: Data) -> Bool {
        guard bytes.count == 8, bytes.prefix(4) == Data([0xca, 0xfe, 0xba, 0xbe]) else { return false }
        let version = Int(bytes[6]) * 256 + Int(bytes[7])
        return (45...100).contains(version)
    }

    static func records(_ bytes: Data) -> [String] {
        String(decoding: bytes, as: UTF8.self).split(separator: "\0").map(String.init)
    }

    static func git(_ arguments: [String], in directory: AssistantRunDirectory,
                            input: Data? = nil) async -> ProcessRunner.Output? {
        guard directory.isCurrent, !Task.isCancelled else { return nil }
        let pathspec = arguments.first == "ls-files" ? ["--literal-pathspecs"] : []
        return try? await ProcessRunner.run(URL(fileURLWithPath: "/usr/bin/git"),
            arguments: pathspec + ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                        "-c", "core.attributesFile=/dev/null", "-c", "core.commitGraph=false"] + arguments,
            environment: ["PATH": "/usr/bin:/bin", "HOME": "/var/empty", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1",
                          "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0", "GIT_NO_REPLACE_OBJECTS": "1",
                          "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": "", "GIT_TERMINAL_PROMPT": "0"],
            currentDirectory: URL(fileURLWithPath: directory.path, isDirectory: true), timeout: 12, input: input)
    }
}
