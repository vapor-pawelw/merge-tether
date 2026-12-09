import Testing
@testable import MergeTether

struct PersonalMessageSignalTests {
    private func mentioned(_ body: String) -> Bool {
        PersonalMessageSignal.mentionsUser(body, username: "pawel.example")
    }

    @Test(arguments: [
        "@pawel.example can you take a look?",
        "Thanks @Pawel.Example, one more question.",
        "(@pawel.example) czemu tak?",
    ])
    func aMentionOfTheUsersHandleIsPersonal(_ body: String) {
        #expect(mentioned(body))
    }

    /// Intent without a mention is the AI check's call, in any language.
    @Test(arguments: [
        "Pawle, dlaczego wybrałeś tutaj globalny cache?",
        "Why did you choose a global cache?",
        "> @pawel.example wrote this earlier\n\nThe cache is shared across sessions.",
        "```\n@pawel.example\n```\nThe snippet above is outdated.",
        "See `@pawel.example` in the config.",
        "See https://example.org/@pawel.example for background.",
        "Mention @pawel.examples is a different account.",
        "Mail pawel.example@example.org instead.",
    ])
    func quotesCodeLinksOtherHandlesAndPlainWordsAreNotMentions(_ body: String) {
        #expect(!mentioned(body))
    }
}
