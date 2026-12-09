import Foundation

/// The deterministic floor for messages written to the signed-in user personally. The comment's AI check
/// judges intent in any language; a mention of the user's own handle holds the reply even if that check disagrees.
enum PersonalMessageSignal {
    static func mentionsUser(_ body: String?, username: String) -> Bool {
        guard let body, !body.isEmpty, !username.isEmpty else { return false }
        let escaped = NSRegularExpression.escapedPattern(for: username)
        return ownText(body).range(of: "(?<![\\p{L}\\p{N}_.-])@" + escaped + "(?![\\p{L}\\p{N}_-])",
                                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// The comment's own words: quotations, code and links are someone else's text.
    static func ownText(_ body: String) -> String {
        var result: [String] = []
        var fence: String?
        for line in body.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.hasPrefix(marker) { fence = nil }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                continue
            }
            guard !trimmed.hasPrefix(">"), !line.hasPrefix("    "), !line.hasPrefix("\t") else { continue }
            result.append(line)
        }
        return result.joined(separator: "\n")
            .replacingOccurrences(of: "`[^`\n]*`", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\]\\([^)\\s]*\\)", with: "]", options: .regularExpression)
            .replacingOccurrences(of: "https?://\\S+", with: " ", options: .regularExpression)
    }
}
