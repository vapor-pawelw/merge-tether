import Foundation
import MergeTetherRemote

@MainActor
final class MRDiscussionMarkdownCache {
    static func needsBackgroundFormatting(_ source: String) -> Bool { source.utf8.count > 2_048 }

    private struct Entry { let rendered: AttributedString? }
    private let capacity: Int
    private let maximumSourceBytes: Int
    private let renderSource: @Sendable (String) -> AttributedString?
    private var entries: [Data: Entry] = [:]
    private var accessOrder: [Data] = []
    private var retainedSourceBytes = 0

    init(capacity: Int = 128, maximumSourceBytes: Int = 2_097_152,
         render: @escaping @Sendable (String) -> AttributedString? = SafeMarkdown.render) {
        self.capacity = max(0, capacity)
        self.maximumSourceBytes = max(0, maximumSourceBytes)
        renderSource = render
    }

    /// Keep the first layout of short replies and two-line previews stable. Large bodies
    /// must never run the Markdown parser inside a scrolling view's layout pass.
    func immediateText(for input: MRMarkdownInput) -> AttributedString? {
        let large = Self.needsBackgroundFormatting(input.text)
        if large && input.text.utf8.count > maximumSourceBytes { return nil }
        let key = Data(input.text.utf8)
        if let hit = cached(key) { return input.display(hit.rendered) }
        guard !large else { return nil }
        let rendered = renderSource(input.text)
        remember(rendered, for: key)
        return input.display(rendered)
    }

    func render(_ source: String) async -> AttributedString? {
        guard !Task.isCancelled else { return nil }
        let key = Data(source.utf8)
        if let hit = cached(key) { return hit.rendered }
        let rendered = await Self.format(source, using: renderSource)
        guard !Task.isCancelled else { return nil }
        remember(rendered, for: key)
        return rendered
    }

    @concurrent private static func format(_ source: String, using render: @Sendable (String) -> AttributedString?) async -> AttributedString? {
        guard !Task.isCancelled else { return nil }
        return render(source)
    }

    private func cached(_ key: Data) -> Entry? {
        guard let entry = entries[key] else { return nil }
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
        return entry
    }

    private func remember(_ rendered: AttributedString?, for key: Data) {
        guard entries[key] == nil, capacity > 0, maximumSourceBytes > 0, key.count <= maximumSourceBytes else { return }
        while entries.count >= capacity || retainedSourceBytes + key.count > maximumSourceBytes {
            let oldest = accessOrder.removeFirst()
            entries.removeValue(forKey: oldest)
            retainedSourceBytes -= oldest.count
        }
        entries[key] = Entry(rendered: rendered)
        accessOrder.append(key)
        retainedSourceBytes += key.count
    }
}
