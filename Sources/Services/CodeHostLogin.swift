import AppKit

/// The copyable command and Terminal must use the same applied host. Terminal
/// runs the detected binary even when it isn't on the interactive shell's PATH.
struct CodeHostLogin: Equatable {
    let provider: CodeHost
    let executable: URL
    private let arguments: [String]

    init?(provider: CodeHost, executable: URL, host: String?) {
        guard executable.isFileURL, executable.lastPathComponent == provider.executable else { return nil }
        self.provider = provider
        self.executable = executable
        switch provider {
        case .gitLab:
            arguments = ["auth", "login"]
        case .gitHub:
            guard let host, let domain = CodeHost.gitHubHostname(host) else { return nil }
            arguments = ["auth", "login", "--hostname", domain]
        }
    }

    var command: String { ([provider.executable] + arguments).joined(separator: " ") }

    func writeScript(in directory: URL) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        // Unique names prevent another window or a host switch replacing a command
        // while Launch Services is still opening it. The script removes itself.
        let script = directory.appendingPathComponent("\(provider.name)-\(UUID()).command")
        let command = ([executable.path] + arguments).map(AssistantLaunchContext.shellQuote).joined(separator: " ")
        let source = "#!/bin/zsh\n/bin/rm -f -- \"$0\"\nexec \(command)\n"
        do {
            try Data(source.utf8).write(to: script, options: .atomic)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            return script
        } catch {
            try? files.removeItem(at: script)
            throw error
        }
    }

    @MainActor
    func openInTerminal() async throws {
        guard ApplicationLaunchMode.resolve(environment: ProcessInfo.processInfo.environment) == .application,
              OnboardingDetector.isExecutable(executable) else { throw CocoaError(.fileNoSuchFile) }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let script = try writeScript(in: InstallationStorage.current.root.appending(path: "CLI Login"))
        do {
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: script)
            throw error
        }
    }
}

extension TodoMonitorService {
    var pendingLoginCommand: CodeHostLogin? {
        switch glab.authStatus {
        case .notAuthenticated, .wrongDefaultHost: loginCommand
        case .unknown, .authenticated: nil
        }
    }

    var loginCommand: CodeHostLogin? {
        guard sessionEnabled, let executable = glab.executableURL else { return nil }
        if provider == .gitHub {
            guard let host = settings.validGitHubHost(settings.gitHubHost), glab.resolvedHost == host else { return nil }
        }
        return CodeHostLogin(provider: provider, executable: executable, host: glab.resolvedHost)
    }
}
