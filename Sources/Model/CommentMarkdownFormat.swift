import Foundation

enum CommentMarkdownFormat: CaseIterable {
    case bold, italic, inlineCode, codeBlock, list, quote, link

    struct Edit {
        let range: NSRange
        let replacement: String
        let selection: NSRange
    }

    func edit(_ text: String, selection: NSRange) -> Edit? {
        guard let range = Range(selection, in: text) else { return nil }
        let selected = String(text[range])
        var prefix: String
        var suffix: String
        switch self {
        case .bold: (prefix, suffix) = ("**", "**")
        case .italic: (prefix, suffix) = ("*", "*")
        case .inlineCode:
            let delimiter = backticks(for: selected, minimum: 1)
            let needsPadding = selected.first == "`" || selected.last == "`"
                || (selected.first == " " && selected.last == " " && selected.contains { $0 != " " })
            let padding = needsPadding ? " " : ""
            (prefix, suffix) = (delimiter + padding, padding + delimiter)
        case .codeBlock:
            let delimiter = backticks(for: selected, minimum: 3)
            let before = text[..<range.lowerBound].last
            let after = text[range.upperBound...].first
            prefix = (before?.isNewline == false ? "\n" : "") + delimiter + "\n"
            suffix = (selected.last?.isNewline == true ? "" : "\n") + delimiter
                + (after?.isNewline == false ? "\n" : "")
        case .list: return prefixLines(in: text, selection: selection, with: "- ")
        case .quote: return prefixLines(in: text, selection: selection, with: "> ")
        case .link:
            let address = "https://"
            let start = selection.location + selected.utf16.count + 3
            return Edit(range: selection, replacement: "[\(selected)](\(address))",
                        selection: selected.isEmpty ? NSRange(location: selection.location + 1, length: 0)
                            : NSRange(location: start, length: address.utf16.count))
        }
        return Edit(range: selection, replacement: prefix + selected + suffix,
                    selection: NSRange(location: selection.location + prefix.utf16.count, length: selection.length))
    }

    private func backticks(for text: String, minimum: Int) -> String {
        let longestRun = text.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
        return String(repeating: "`", count: max(minimum, longestRun + 1))
    }

    private func prefixLines(in text: String, selection: NSRange, with prefix: String) -> Edit {
        let source = text as NSString
        var start = 0, end = 0
        source.getLineStart(&start, end: nil, contentsEnd: &end, for: selection)
        let range = NSRange(location: start, length: end - start)
        let lines = source.substring(with: range)
        let replacement = lines.isEmpty ? prefix
            : lines.replacingOccurrences(of: "(?m)^", with: prefix, options: .regularExpression)
        let selected = selection.length == 0
            ? NSRange(location: selection.location + prefix.utf16.count, length: 0)
            : NSRange(location: start, length: replacement.utf16.count)
        return Edit(range: range, replacement: replacement, selection: selected)
    }
}
