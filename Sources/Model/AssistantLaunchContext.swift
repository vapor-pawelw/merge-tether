import Foundation

/// A user-initiated conversation is independent of the app's automatic job queue.
struct AssistantLaunchContext: Sendable {
    let url: URL

    var t3CodeDraftURL: URL? {
        draftURL(scheme: "t3code", host: "new", queryItems: [promptItem])
    }

    func openCodeDraftURL(directory: URL) -> URL? {
        draftURL(scheme: "opencode", host: "new-session", queryItems: [
            URLQueryItem(name: "directory", value: directory.path),
            promptItem
        ])
    }

    private var promptItem: URLQueryItem {
        URLQueryItem(name: "prompt", value: "Regarding \(url.absoluteString), ")
    }

    private func draftURL(scheme: String, host: String, queryItems: [URLQueryItem]) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        components.queryItems = queryItems
        // URLSearchParams interprets a literal plus as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    func terminalCommand(assistant: AutomationAssistant, executable: URL, directory: URL, message: String) -> String? {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let prompt = url.absoluteString + "\n\n" + message
        let promptArguments = assistant == .opencode ? ["--prompt", prompt] : [prompt]
        let invocation = ([executable.path] + promptArguments).map(Self.shellQuote).joined(separator: " ")
        return "cd -- \(Self.shellQuote(directory.path)) && \(invocation)"
    }

    /// AppleScript strings have different escaping rules from JSON strings.
    static func appleScriptLiteral(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"" + escaped + "\""
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
