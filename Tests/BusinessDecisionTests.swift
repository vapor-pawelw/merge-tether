import Foundation
import Testing
@testable import MergeTether

@Suite("Product choices on author feedback")
struct BusinessDecisionTests {
    @Test func evidenceSeparatesThePreviousOutcomeFromTheAuthorityForChangingIt() throws {
        // given
        var fields = try #require(BusinessDecisionFixture.question as? [String: Any])
        var business = try #require(fields["business"] as? [String: Any])
        business["baselineOutcome"] = "At the kiosk the guest card alone completed a renewal."
        business["ruleAuthority"] = "The new signed agreement requires accounts for overnight renewals."
        fields["business"] = business
        // when
        let question = try JSONDecoder().decode(BusinessDecisionRecord.Question.self,
            from: JSONSerialization.data(withJSONObject: fields))
        let stored = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(question.redacted)) as? [String: Any])
        // then
        let restored = try #require(stored["business"] as? [String: Any])
        #expect(restored["baselineOutcome"] as? String == business["baselineOutcome"] as? String)
        #expect(restored["ruleAuthority"] as? String == business["ruleAuthority"] as? String)
        #expect(question.isValid)
        #expect(question.business?.availableOptions.count == 2)
    }

    @Test(arguments: ["baselineOutcome", "ruleAuthority"])
    func scopeEvidenceRespectsTheStorageLimit(_ field: String) throws {
        var fields = try #require(BusinessDecisionFixture.question as? [String: Any])
        var business = try #require(fields["business"] as? [String: Any])
        business[field] = String(repeating: "g", count: 601)
        fields["business"] = business
        let question = try JSONDecoder().decode(BusinessDecisionRecord.Question.self,
            from: JSONSerialization.data(withJSONObject: fields))
        #expect(!question.isValid)
        #expect(question.business?.availableOptions == [])
    }

    @Test(arguments: [0, 1])
    func aWrittenDecisionNeedsNoSelectionWhenThereIsNothingToCompare(_ count: Int) throws {
        // given
        let template = try #require(try BusinessDecisionFixture.note().manualDecision?.business)
        let decision = BusinessDecision(requirement: template.requirement, consequence: template.consequence,
            options: Array(template.options.prefix(count)), sources: template.sources)
        var selection = BusinessDecision.Selection()
        // when + then
        #expect(selection.choice == nil)
        #expect(selection.answer(for: decision) == nil)
        selection.text = "   "
        #expect(selection.answer(for: decision) == nil)
        selection.text = "  Preserve guest access and exempt the kiosk.  "
        let answer = try #require(selection.answer(for: decision))
        #expect(answer.option == nil)
        #expect(answer.detail == "Preserve guest access and exempt the kiosk.")
        #expect(selection.choice == nil)
        #expect(selection.answer(for: template) == nil)
        selection.choice = .option(0)
        #expect(selection.answer(for: decision) == nil)
    }

    @Test(arguments: ["", " ", "\n\t", "   A paper receipt at the desk.   "])
    func optionsNeverSupplyAChoiceOrAnAnswerForTheOwner(_ text: String) throws {
        // given
        let question = try #require(try BusinessDecisionFixture.note().manualDecision?.business)
        var selection = BusinessDecision.Selection()
        // when + then
        #expect(selection.answer(for: question) == nil)
        selection.choice = .option(0)
        #expect(selection.answer(for: question)?.option?.title == "Keep guest renewals")
        selection.choice = .option(1)
        #expect(selection.answer(for: question) == nil)
        selection.text = text
        let expected = text.contains("paper") ? "A paper receipt at the desk." : nil
        #expect(selection.answer(for: question)?.detail == expected)
        #expect((selection.answer(for: question) != nil) == (expected != nil))
        selection.choice = .custom
        #expect(selection.text.isEmpty)
        #expect(selection.answer(for: question) == nil)
        selection.text = text
        #expect(selection.answer(for: question)?.detail == expected)
        selection.choice = .option(1)
        #expect(selection.text == text)
        selection.choice = .option(0)
        #expect(selection.answer(for: question)?.detail == nil)
        selection.choice = .option(7)
        #expect(selection.answer(for: question) == nil)
    }

    @Test func incompleteOrObsoletePersistedAnswersRequireARealChoice() throws {
        let decision = try #require(try BusinessDecisionFixture.note().manualDecision?.business)
        let conditional = decision.options[1]
        var old = decision.options[0]
        old.recommendation = "An old rule applied to a different channel."
        #expect(!BusinessDecision.Answer(option: old, detail: nil).isComplete(for: decision))
        #expect(!BusinessDecision.Answer(option: conditional, detail: nil).isComplete(for: decision))
        #expect(!BusinessDecision.Answer(option: conditional, detail: "  ").isComplete(for: decision))
        #expect(!BusinessDecision.Answer(option: nil, detail: nil).isComplete(for: decision))
        #expect(!BusinessDecision.Answer(option: nil, detail: String(repeating: "a", count: 2_001)).isComplete(for: decision))
        #expect(BusinessDecision.Answer(option: conditional, detail: "Offer desk service.").isComplete(for: decision))
    }

    @Test func aComparisonIsAvailableOnlyForDistinctCompleteOptionsAndOneRecommendation() throws {
        // given
        let decision = try #require(try BusinessDecisionFixture.note().manualDecision?.business)
        let recommended = decision.options[0]
        var alternative = decision.options[1]
        // when + then
        #expect(decision.availableOptions == [recommended, alternative])
        #expect(decision.sources.first?.link?.host == "gitlab.example.org")
        #expect(BusinessDecision.Source(title: "Private", url: "file:///tmp/fixture").link == nil)
        #expect(BusinessDecision.Source(title: "Unsafe", url: "https://name@example.org/").link == nil)
        let relabeled = BusinessDecision.Option(title: "An alternative", outcome: recommended.outcome,
            tradeOff: recommended.tradeOff, scope: recommended.scope, nextStep: alternative.nextStep)
        alternative.followUpQuestion = "   "
        for options in [[recommended], [recommended, recommended], [recommended, relabeled], [recommended, alternative], []] {
            let incomplete = BusinessDecision(requirement: decision.requirement, consequence: decision.consequence,
                options: options, sources: decision.sources)
            #expect(incomplete.availableOptions.isEmpty)
        }
    }

    @Test func onlyAnAuthorWorkerCanReportChoicesForItsSelectedNotes() throws {
        // given
        let schema = try AssistantJobResult.schema(for: [17, 12])
        // when
        let json = try #require(JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any])
        let properties = try #require(json["properties"] as? [String: Any])
        let array = try #require(properties["businessDecisions"] as? [String: Any])
        let item = try #require(array["items"] as? [String: Any])
        let fields = try #require(item["properties"] as? [String: [String: Any]])
        // then
        #expect(fields["noteID"]?["enum"] as? [Int] == [12, 17])
        let decision = try #require(fields["decision"]?["properties"] as? [String: [String: Any]])
        let business = try #require(decision["business"]?["properties"] as? [String: [String: Any]])
        #expect(business["options"]?["minItems"] as? Int == 2)
        #expect((json["required"] as? [String])?.contains("businessDecisions") == true)
        #expect(try AssistantJobResult.schema(for: []) == AssistantJobResult.schema)
        #expect(!AssistantJobResult.schema.contains("businessDecisions"))
    }

    @Test(arguments: [false, true])
    func partialOptionsKeepKnownFactsWithoutInventingAnAnswer(_ explicitNull: Bool) throws {
        // given
        var fields = try #require(BusinessDecisionFixture.question as? [String: Any])
        var partial: [String: Any] = ["requirement": "Three channels", "consequence": "Guests lose access."]
        if explicitNull {
            partial["baselineOutcome"] = NSNull()
            partial["ruleAuthority"] = NSNull()
            partial["options"] = NSNull()
            partial["sources"] = [["title": "Current kiosk requirements"]]
        }
        fields["business"] = partial
        // when
        let question = try JSONDecoder().decode(ReReviewAssessment.Note.ManualDecision.self,
            from: JSONSerialization.data(withJSONObject: fields))
        // then
        #expect(question.isValid)
        #expect(question.verifiedFacts.contains("Guests can renew"))
        #expect(question.business?.availableOptions == [])
        #expect(question.business?.sources.count == (explicitNull ? 1 : 0))
    }

    @Test func aProductChoiceKeepsBothOutcomesAndBlocksOnlyItsOwnNoteAcrossRestart() throws {
        // given
        let question = try BusinessDecisionFixture.note()
        let other = ReReviewAssessment.Note(noteID: 20, state: .blocking, reason: "Fix an independent label.")
        let original = ReReviewAssessment(notes: [question, other])
        // when
        let restored = try JSONDecoder().decode(ReReviewAssessment.self, from: JSONEncoder().encode(original))
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(restored.notes[0])) as? NSDictionary)
        // then
        #expect(restored.automaticWorkNoteIDs == [20])
        #expect(restored.readinessBlockers.map(\.noteID) == [20, 10])
        #expect(wire["manualDecision"] as? NSDictionary == BusinessDecisionFixture.question)
    }

    @Test func aLateDecisionFromTheWorkerKeepsTheSourceAndCannotBeReportedAsSuccess() throws {
        // given
        let decision: [String: Any] = ["noteID": 10, "decision": BusinessDecisionFixture.question]
        let payload: [String: Any] = ["status": "blocked", "summary": "Skipped the kiosk rule.",
                                      "businessDecisions": [decision]]
        // when
        let result = try AssistantJobResult.codex(JSONSerialization.data(withJSONObject: payload))
        let wire = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(result)) as? NSDictionary)
        // then
        #expect(wire["businessDecisions"] as? [NSDictionary] == [decision as NSDictionary])
        let invalid: [[String: Any]] = [
            ["status": "succeeded"],
            ["businessDecisions": [decision, decision]],
            ["businessDecisions": [["noteID": 0, "decision": BusinessDecisionFixture.question]]],
            ["recovery": ["kind": "manualSteps", "title": "Retry", "plan": "Continue."]]
        ]
        for update in invalid {
            let data = try JSONSerialization.data(withJSONObject: payload.merging(update) { _, value in value })
            #expect(throws: AssistantJobResult.Error.self) { try AssistantJobResult.codex(data) }
        }
    }
}

enum BusinessDecisionFixture {
    static let userDecision = UserBusinessDecision(sourceNoteID: 88, question: "Which door should guests use?",
        requirement: "Keep guest access.", chosenOption: nil, outcome: nil, scope: nil,
        followUpQuestion: nil, userAnswer: "Keep the west door open.")

    static func comparedNote(_ id: Int = 10) throws -> ReReviewAssessment.Note {
        var note = try note(id)
        note.manualDecision?.business?.baselineOutcome = "Guests could renew with a card and no account at the kiosk."
        return note
    }

    static func writtenNote(_ id: Int = 10) throws -> ReReviewAssessment.Note {
        var note = try note(id)
        let detail = try #require(note.manualDecision)
        let business = try #require(detail.business)
        note.manualDecision = .init(context: detail.context, verifiedFacts: detail.verifiedFacts,
            missingEvidence: detail.missingEvidence, question: "How should guests get a receipt without an account?",
            mergeImpact: detail.mergeImpact, business: .init(requirement: business.requirement,
                consequence: business.consequence, options: [], sources: Array(business.sources.prefix(1))))
        return note
    }

    static var question: NSDictionary {
        [
            "context": "The handbook describes an account at the library kiosk. Guest cards work there without an account.",
            "verifiedFacts": "Guests can renew with a card. The app and website already require an account.",
            "missingEvidence": "The number of guest renewals is unknown.",
            "question": "Should kiosk renewals require a library account?",
            "mergeImpact": "The kiosk rule remains open before merge.",
            "business": [
                "requirement": "Send renewal receipts on the web, in the app and at the kiosk.",
                "consequence": "A mandatory account would prevent guests from renewing books at the kiosk.",
                "options": [
                    [
                        "title": "Keep guest renewals",
                        "outcome": "Guests can still renew with their cards.",
                        "tradeOff": "The handbook will need a correction.",
                        "scope": "Exempt the kiosk from the three-channel requirement.",
                        "nextStep": "Test receipts on the web and in the app, and verify guest renewals.",
                        "recommendation": "It preserves guest access."
                    ],
                    [
                        "title": "Require an account",
                        "outcome": "Only members could use the kiosk without an alternative.",
                        "tradeOff": "Guests need another way to renew.",
                        "scope": "Add a new access rule to all kiosks.",
                        "nextStep": "Check the alternative for guests before changing access.",
                        "followUpQuestion": "How should guests renew their books?"
                    ]
                ],
                "sources": [
                    ["title": "Receipt criteria", "url": "https://gitlab.example.org/library/app/-/issues/42"],
                    ["title": "Library handbook, chapter 2"]
                ]
            ]
        ]
    }

    static func note(_ id: Int = 10) throws -> ReReviewAssessment.Note {
        let wire: [String: Any] = ["noteID": id, "state": "uncertain", "reason": "The kiosk access rule needs a decision.",
                                  "manualDecision": question]
        return try JSONDecoder().decode(ReReviewAssessment.Note.self, from: JSONSerialization.data(withJSONObject: wire))
    }
}
