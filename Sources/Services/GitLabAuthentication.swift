import Foundation

extension GitLabProvider {
    func authenticate(executable glabPath: URL) async -> CodeHostError? {
        guard service.provider == .gitLab else { return .notAuthenticated }
        let revision = service.accountRevision
        let probedHost = await resolveHost(executable: glabPath)
        guard service.executableURL == glabPath, service.accountRevision == revision else { return nil }
        // The glab default host can change outside the app. Do not attach GitLab
        // to an active GitHub account or its host-scoped automation history.
        if let settings = service.ownershipSettings, settings.gitHubEnabled,
           (probedHost ?? service.resolvedHost)?.lowercased() == settings.gitHubHost.lowercased() {
            service.currentUsername = nil
            service.resolvedHost = nil
            service.authedHosts = []
            service.authStatus = .notAuthenticated
            return .notAuthenticated
        }
        let result = await probeAuthedHosts(executable: glabPath, defaultHost: probedHost ?? service.resolvedHost)
        guard service.executableURL == glabPath, service.accountRevision == revision else { return nil }
        switch result {
        case .success(let hosts): service.authedHosts = hosts
        case .failure(let error): return error
        }
        if let probedHost { service.resolvedHost = probedHost }

        if let defaultHost = service.resolvedHost,
           let entry = service.authedHosts.first(where: { $0.host == defaultHost }) {
            service.currentUsername = entry.username
            service.authStatus = .authenticated
            return nil
        }

        service.currentUsername = nil

        if service.authedHosts.isEmpty {
            service.authStatus = .notAuthenticated
            return nil
        }

        service.authStatus = .wrongDefaultHost(authedHosts: service.authedHosts)
        return nil
    }

    private func resolveHost(executable: URL) async -> String? {
        let output: ProcessRunner.Output
        do {
            output = try await service.runCommand(
                executable,
                arguments: ["config", "get", "host"],
                environment: CodeHostService.shellEnvironment,
                timeout: 5
            )
        } catch {
            return nil
        }
        guard output.exitCode == 0 else { return nil }
        let host = String(data: output.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host, !host.isEmpty else { return nil }
        return host
    }

    private func probeAuthedHosts(executable: URL, defaultHost: String?) async -> Result<[CodeHostService.AuthedHost], CodeHostError> {
        let output: ProcessRunner.Output
        do {
            output = try await service.runCommand(
                executable,
                arguments: ["auth", "status"],
                environment: CodeHostService.shellEnvironment,
                timeout: 10
            )
        } catch ProcessRunner.RunError.timedOut {
            return .failure(.timedOut)
        } catch {
            return .failure(.unknown(error.localizedDescription))
        }
        // A multi-host report may contain a valid login even when another host fails.
        let stdoutString = String(data: output.stdout, encoding: .utf8) ?? ""
        let report = (output.stderr + "\n" + stdoutString).trimmingCharacters(in: .whitespacesAndNewlines)
        let hosts = CodeHostService.parseAuthedHosts(from: report)
        guard output.exitCode != 0, !hosts.contains(where: { $0.host == defaultHost }) else { return .success(hosts) }
        // A first installation has no host section yet. glab reports this
        // separately from an expired login or a connection failure.
        if hosts.isEmpty, report.lowercased().contains("no gitlab instances have been authenticated") {
            return .success([])
        }
        let diagnostic = Self.authenticationDiagnostic(report, host: defaultHost)
        let error = CodeHostError.classify(exitCode: output.exitCode, stderr: diagnostic)
        if case .network = error { return .failure(error) }
        let lower = diagnostic.lowercased()
        if error == .notAuthenticated || lower.contains("has not been authenticated with glab") {
            return .success(hosts)
        }
        return .failure(diagnostic.isEmpty ? .nonZeroExit(code: output.exitCode, stderr: report) : error)
    }

    /// glab reports one unindented host followed by its indented diagnostics.
    /// Never let another host's missing token explain a default-host failure.
    private static func authenticationDiagnostic(_ report: String, host: String?) -> String {
        guard let host else { return report }
        let lines = report.components(separatedBy: "\n")
        if let index = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == host }) {
            return lines.dropFirst(index + 1).prefix { $0.isEmpty || $0.first?.isWhitespace == true }
                .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let scoped = lines.filter {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix(host + ":")
                || $0.contains("https://" + host + "/") || $0.contains("http://" + host + "/")
        }.joined(separator: "\n")
        return scoped.isEmpty && lines.count == 1 ? report : scoped
    }
}

extension CodeHostService {
    /// Backfills `resolvedHost` from a fetched todo's `target_url` when
    /// `glab config get host` didn't return anything. Call after a successful
    /// fetch when `resolvedHost == nil`.
    func resolveHostFromTodos(_ todos: [Todo]) {
        guard resolvedHost == nil,
              let host = Self.parseHost(from: todos.first?.targetURL)
        else { return }
        resolvedHost = host
    }

    // MARK: - Pure helpers (used by the service and tests)

    nonisolated static func decodeTodos(_ data: Data) throws -> [Todo] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            let primary = ISO8601DateFormatter()
            primary.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = primary.date(from: raw) { return date }
            let fallback = ISO8601DateFormatter()
            fallback.formatOptions = [.withInternetDateTime]
            if let date = fallback.date(from: raw) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date: \(raw)"
            )
        }
        return try GlabPaginatedJSON.decode(Todo.self, from: data, decoder: decoder)
    }

    nonisolated static func parseHost(from url: URL?) -> String? {
        guard let url, let host = url.host, !host.isEmpty else { return nil }
        return host
    }

    /// Parses `Logged in to <host> as <username>` lines out of `glab auth status`
    /// output. Deduplicates on host, preserving the first occurrence.
    nonisolated static func parseAuthedHosts(from text: String) -> [AuthedHost] {
        guard let regex = try? NSRegularExpression(pattern: #"Logged in to (\S+) as (\S+)"#) else {
            return []
        }
        var seen = Set<String>()
        var results: [AuthedHost] = []
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            let line = String(raw)
            let range = NSRange(line.startIndex..., in: line)
            guard let match = regex.firstMatch(in: line, range: range),
                  match.numberOfRanges >= 3,
                  let hostRange = Range(match.range(at: 1), in: line),
                  let userRange = Range(match.range(at: 2), in: line)
            else { continue }
            let host = String(line[hostRange])
            if seen.insert(host).inserted {
                results.append(AuthedHost(host: host, username: String(line[userRange])))
            }
        }
        return results
    }
}
