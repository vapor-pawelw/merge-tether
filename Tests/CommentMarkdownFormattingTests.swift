import Foundation
import Testing
@testable import MergeTether

struct CommentMarkdownFormattingTests {
    @Test func wrapsSelectedUnicodeTextAndKeepsItSelected() throws {
        let text = "Kod 👩🏽‍💻: żółć"
        let range = (text as NSString).range(of: "👩🏽‍💻")
        let edit = try #require(CommentMarkdownFormat.inlineCode.edit(text, selection: range))

        #expect((text as NSString).replacingCharacters(in: edit.range, with: edit.replacement) == "Kod `👩🏽‍💻`: żółć")
        #expect(edit.selection == NSRange(location: range.location + 1, length: range.length))
    }

    @Test func insertsAnEmptyFenceWithTheCaretInside() throws {
        let edit = try #require(CommentMarkdownFormat.codeBlock.edit("", selection: NSRange(location: 0, length: 0)))

        #expect(edit.replacement == "```\n\n```")
        #expect(edit.selection == NSRange(location: 4, length: 0))
    }

    @Test func placesFencesOnTheirOwnLinesAndPreservesEmbeddedBackticks() throws {
        let text = "Before let fence = \"```\" after"
        let range = (text as NSString).range(of: "let fence = \"```\"")
        let edit = try #require(CommentMarkdownFormat.codeBlock.edit(text, selection: range))

        #expect((text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
            == "Before \n````\nlet fence = \"```\"\n````\n after")
    }

    @Test func formatsEverySelectedLineAsAListItem() throws {
        let text = "One\nTwo\nThree"
        let edit = try #require(CommentMarkdownFormat.list.edit(text, selection: NSRange(location: 1, length: 7)))

        #expect((text as NSString).replacingCharacters(in: edit.range, with: edit.replacement) == "- One\n- Two\nThree")
    }
}
