import Foundation

enum OnboardingDetector {
    static let installationDirectories: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/opt/local/bin",
        "/usr/bin",
    ]

    static func isExecutable(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        let files = FileManager.default
        return url.isFileURL && files.fileExists(atPath: url.path, isDirectory: &directory)
            && !directory.boolValue && files.isExecutableFile(atPath: url.path)
    }

    /// Locate the file without executing it or inspecting any account. Prefer the
    /// saved path while it still works, then try standard locations and the login shell.
    static func findExecutable(for provider: CodeHost, preferred: URL? = nil) async -> URL? {
        #if DEBUG
        // Test sessions can have an injected virtual executable. Never inspect the user's PATH.
        guard ApplicationLaunchMode.resolve(environment: ProcessInfo.processInfo.environment) == .application else { return preferred }
        #endif
        if let preferred, isExecutable(preferred) { return preferred }
        for candidate in installationDirectories {
            let file = URL(fileURLWithPath: candidate).appendingPathComponent(provider.executable)
            if isExecutable(file) { return file }
        }

        let shell = URL(fileURLWithPath: "/bin/zsh")
        let output: ProcessRunner.Output
        do {
            output = try await ProcessRunner.run(
                shell,
                arguments: ["-lic", "command -v \(provider.executable)"],
                environment: minimalShellEnvironment,
                timeout: 5
            )
        } catch {
            return nil
        }
        guard output.exitCode == 0 else { return nil }
        let trimmed = String(data: output.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let trimmed, trimmed.hasPrefix("/") else { return nil }
        let file = URL(fileURLWithPath: trimmed)
        return isExecutable(file) ? file : nil
    }

    private static var minimalShellEnvironment: [String: String] {
        var env: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/opt/local/bin:/usr/bin:/bin",
            "HOME": NSHomeDirectory(),
        ]
        for key in ["USER", "LOGNAME", "LANG", "LC_ALL", "XDG_CONFIG_HOME", "GLAB_CONFIG_DIR"] {
            if let value = ProcessInfo.processInfo.environment[key] {
                env[key] = value
            }
        }
        return env
    }
}
