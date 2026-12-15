import Foundation

extension GitLabProvider {
    func mergeRequestAPI<Value: Decodable>(
        _ endpoint: String,
        host: String,
        arguments: [String] = [],
        timeout: TimeInterval = 15,
        decode: (Data) throws -> Value = { try JSONDecoder().decode(Value.self, from: $0) }
    ) async throws -> Value {
        // Current reads use only pagination. Fields can implicitly turn glab api into POST.
        guard endpoint != "graphql", arguments.isEmpty || arguments == ["--paginate"] else { throw CancellationError() }
        return try await performMergeRequestAPI(endpoint, host: host, arguments: arguments, timeout: timeout,
                                               authorizeLaunch: nil, decode: decode)
    }

    func mergeRequestWriteAPI<Value: Decodable>(
        _ endpoint: String, host: String, arguments: [String], timeout: TimeInterval = 15,
        shouldProceed: @escaping @MainActor @Sendable () -> Bool,
        decode: (Data) throws -> Value = { try JSONDecoder().decode(Value.self, from: $0) }
    ) async throws -> Value {
        try await performMergeRequestAPI(endpoint, host: host, arguments: arguments, timeout: timeout,
                                        authorizeLaunch: shouldProceed, decode: decode)
    }

    private func performMergeRequestAPI<Value: Decodable>(
        _ endpoint: String, host: String, arguments: [String], timeout: TimeInterval,
        authorizeLaunch: (@MainActor @Sendable () -> Bool)?, decode: (Data) throws -> Value
    ) async throws -> Value {
        let data = try await readMergeRequestAPIResponse(endpoint, host: host, arguments: arguments,
                                                         timeout: timeout, authorizeLaunch: authorizeLaunch)
        do {
            return try decode(data)
        } catch {
            throw CodeHostError.decoding(error.localizedDescription)
        }
    }

    func readMergeRequestAPIResponse(
        _ endpoint: String, host: String, arguments: [String], timeout: TimeInterval,
        authorizeLaunch: (@MainActor @Sendable () -> Bool)?
    ) async throws -> Data {
        guard service.provider == .gitLab else { throw CodeHostError.decoding("GitLab endpoint on a GitHub connection") }
        guard let glabPath = service.executableURL else { throw CodeHostError.cliNotInstalled }
        let output: ProcessRunner.Output
        do {
            if let authorizeLaunch {
                output = try await service.runWriteCommand(glabPath,
                    arguments: ["api", endpoint, "--hostname", host] + arguments,
                    environment: CodeHostService.shellEnvironment, timeout: timeout, shouldProceed: authorizeLaunch)
            } else {
                output = try await service.runCommand(glabPath,
                    arguments: ["api", endpoint, "--hostname", host] + arguments,
                    environment: CodeHostService.shellEnvironment, timeout: timeout)
            }
        } catch ProcessRunner.RunError.timedOut {
            throw CodeHostError.timedOut
        }

        guard output.exitCode == 0 else {
            throw CodeHostError.classify(exitCode: output.exitCode, stderr: output.stderr)
        }
        return output.stdout
    }
}
