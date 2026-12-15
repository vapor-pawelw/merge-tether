import MergeTetherRemote
import SwiftUI

struct CodeHostGlyph: View {
    let service: CodeHost
    @ScaledMetric(relativeTo: .caption) private var size = 14.0

    var body: some View {
        Self.image(for: service)
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .alignmentGuide(.firstTextBaseline) { $0.height * 0.8 }
            .accessibilityLabel(Text(verbatim: service.name))
    }

    static func image(for service: CodeHost) -> Image {
        // The catalog contains the light and dark marks from the GitHub Brand Toolkit
        // and the GitLab press kit.
        Image(service == .gitHub ? "GitHubGlyph" : "GitLabGlyph").renderingMode(.original)
    }

    static func repositoryAccessibilityLabel(_ repository: String, service: CodeHost?) -> Text {
        Text(verbatim: service.map { "\($0.name), \(repository)" } ?? repository)
    }
}
