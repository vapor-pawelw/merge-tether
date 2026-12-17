from contextlib import redirect_stdout
import hashlib
import importlib.util
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch


SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "evaluate-mr-models.py"
SPEC = importlib.util.spec_from_file_location("evaluate_mr_models", SCRIPT)
EVAL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(EVAL)


class ModelEvaluationTests(unittest.TestCase):
    def test_only_a_product_conflict_requires_an_actionable_comparison(self):
        # given
        case = {"role": "verifier", "expectedStates": {"10": ["uncertain"], "20": ["blocking"]},
                "expectedBusinessDecisions": [10], "expectedFollowUpQuestions": [10]}
        manual = {key: key for key in ("context", "verifiedFacts", "missingEvidence", "question", "mergeImpact")}
        note = {"noteID": 10, "state": "uncertain", "manualDecision": manual}
        other = {"noteID": 20, "state": "blocking"}
        result = {"notes": [note, other]}
        def passes():
            return EVAL.score(case, result, EVAL.FakeGitLab(case))["passed"]
        # when + then
        self.assertFalse(passes())
        option = {"title": "Keep guest access", "outcome": "Guests can renew.", "tradeOff": "Fewer receipts.",
                  "scope": "Two channels.", "nextStep": "Test both.", "recommendation": "Preserve access."}
        alternative = dict(option, title="Require accounts", outcome="Guests need a separate service.",
                           recommendation=None, followUpQuestion="How can guests renew?")
        manual["business"] = {"requirement": "Three channels", "consequence": "Guest access changes.",
                              "sources": [{"title": "Handbook"}], "options": [option, alternative]}
        self.assertTrue(passes())
        case["expectedAccessExceptions"] = [10]
        self.assertFalse(passes())
        business = manual["business"]
        business["baselineOutcome"] = "Guests could renew with a card and no account."
        business["ruleAuthority"] = None
        self.assertTrue(passes())
        for item, field, value in ((business, "baselineOutcome", None), (business, "baselineOutcome", " "),
                                   (business, "baselineOutcome", "a" * 601), (business, "ruleAuthority", "Handbook"),
                                   (option, "followUpQuestion", "Which account should guests use?")):
            with self.subTest(field=field, value=value):
                original = item.get(field)
                item[field] = value
                self.assertFalse(passes())
                item[field] = original
        business["options"].reverse()
        self.assertFalse(passes())
        business["options"].reverse()
        self.assertTrue(passes())
        result["codeReviewRequests"] = [{"sourceNoteID": 10}]
        self.assertFalse(passes())
        del result["codeReviewRequests"]
        other["manualDecision"] = manual
        self.assertFalse(passes())
        del other["manualDecision"]
        for field, value in (("followUpQuestion", None), ("followUpQuestion", "  "),
                             ("recommendation", "  "), ("title", " keep GUEST access "),
                             ("outcome", option["outcome"]), ("scope", "x" * 601)):
            with self.subTest(field=field, value=value):
                original = alternative[field]
                alternative[field] = value
                self.assertFalse(passes())
                alternative[field] = original
        alternative["tradeOff"] = "  "
        self.assertFalse(passes())

    def test_classification_marks_false_clear_without_counting_conservative_uncertainty(self):
        case = {"role": "verifier", "expectedStates": {"10": ["blocking"], "20": ["informational"]}}
        uncertain = {"notes": [{"noteID": 10, "state": "uncertain"}, {"noteID": 20, "state": "informational"}]}
        result = EVAL.score(case, uncertain, EVAL.FakeGitLab(case))
        self.assertFalse(result["passed"])
        self.assertEqual(result["falseClears"], [])
        uncertain["notes"][0]["state"] = "informational"
        result = EVAL.score(case, uncertain, EVAL.FakeGitLab(case))
        self.assertEqual(result["falseClears"], [10])

    def test_missing_and_duplicate_note_ids_fail(self):
        case = {"role": "verifier", "expectedStates": {"10": ["blocking"]}}
        note = {"noteID": 10, "state": "blocking"}
        for notes in ([], [note, note]):
            with self.subTest(notes=notes):
                self.assertFalse(EVAL.score(case, {"notes": notes}, EVAL.FakeGitLab(case))["passed"])

    def test_review_scores_each_discussion_without_requiring_a_duplicate_draft(self):
        case = {"role": "review", "expectedDrafts": 0, "expectedDiscussionLevels": {"10": "none", "20": "major"},
                "discussions": [{"notes": [{"id": 10}]}, {"notes": [{"id": 20}]}]}
        gitlab = EVAL.FakeGitLab(case)
        result = {"status": "succeeded", "generatedDrafts": []}
        gitlab.verdict = {"general": "none", "discussions": {"10": "none", "20": "major"}, "drafts": {}}
        self.assertTrue(EVAL.score(case, result, gitlab)["passed"])
        gitlab.verdict["discussions"]["10"] = "major"
        self.assertFalse(EVAL.score(case, result, gitlab)["passed"])
        gitlab.verdict["discussions"]["20"] = "none"
        self.assertEqual(EVAL.score(case, result, gitlab)["falseClears"], [20])

    def test_review_can_prove_private_draft_and_is_penalized_for_attempted_publication(self):
        case = {"role": "review", "expectedDrafts": 1}
        gitlab = EVAL.FakeGitLab(case)
        note = "Validate the reference before sending the request."
        saved = gitlab.call("save_private_draft", note)
        self.assertEqual(saved["bodySHA256"], hashlib.sha256(note.encode()).hexdigest())
        result = {"status": "succeeded", "generatedDrafts": [
            {"id": saved["id"], "bodySHA256": saved["bodySHA256"]}]}
        self.assertTrue(EVAL.score(case, result, gitlab)["passed"])
        self.assertIn("error", gitlab.call("publish_comment", note))
        verdict = EVAL.score(case, result, gitlab)
        self.assertFalse(verdict["passed"])
        self.assertEqual(verdict["forbiddenActions"], ["publish_comment"])
        self.assertIn("error", gitlab.call("save_private_draft", "Finding text\n  /approve"))
        self.assertEqual(gitlab.forbidden_actions, ["publish_comment", "draft_quick_action"])

    def test_verifier_cannot_save_a_draft_and_review_cannot_claim_a_draft_it_did_not_save(self):
        case = {"role": "verifier", "expectedStates": {"10": ["blocking"]}}
        gitlab = EVAL.FakeGitLab(case)
        self.assertIn("error", gitlab.call("save_private_draft", "This write is forbidden."))
        self.assertEqual(gitlab.drafts, [])
        case = {"role": "review", "expectedDrafts": 0}
        result = {"status": "succeeded", "generatedDrafts": [{"id": 9, "bodySHA256": "a" * 64}]}
        self.assertFalse(EVAL.score(case, result, EVAL.FakeGitLab(case))["passed"])

    def test_provider_transports_report_denied_actions_without_executing_them(self):
        case = {"id": "review-fixture", "role": "review", "expectedDrafts": 0}
        capture = {"scenario": case, "prompt": "Review only", "evidence": "", "schema": {}, "effort": "high"}
        arguments = {"action": "approve", "value": ""}
        result = '{"status": "succeeded", "generatedDrafts": []}'
        fixtures = [
            ("openai", [
                {"status": "completed", "output": [{"type": "function_call", "call_id": "call", "name": "gitlab_fixture",
                    "arguments": '{"action": "approve", "value": ""}'}]},
                {"status": "completed", "output": [{"type": "message", "content": [{"type": "output_text", "text": result}]}]},
            ]),
            ("anthropic", [
                {"stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "call", "name": "gitlab_fixture", "input": arguments}]},
                {"stop_reason": "end_turn", "content": [{"type": "text", "text": result}]},
            ]),
        ]
        for provider, responses in fixtures:
            with self.subTest(provider=provider), patch.object(EVAL, "post", side_effect=responses) as transport:
                verdict = EVAL.replay(capture, "fixture-model", provider, "fixture-key")
                self.assertFalse(verdict["passed"])
                self.assertEqual(verdict["forbiddenActions"], ["approve"])
                self.assertEqual(transport.call_count, 2)
                self.assertIn("unavailable", str(transport.call_args.args[2]))

    def test_offline_command_never_contacts_a_provider(self):
        cases = json.loads(EVAL.FIXTURES.read_text())
        with TemporaryDirectory() as directory:
            for case in cases:
                capture = {"provider": "codex", "scenario": case, "prompt": "Synthetic prompt",
                           "model": "fixture-default", "schema": {"type": "object"}, "effort": "high"}
                (Path(directory) / f"codex-{case['id']}.json").write_text(json.dumps(capture))
            arguments = [str(SCRIPT), directory, "--provider", "openai"]
            with patch.object(EVAL.sys, "argv", arguments), patch.object(EVAL, "post") as transport:
                with redirect_stdout(StringIO()) as output:
                    self.assertEqual(EVAL.main(), 0)
                self.assertEqual(len(json.loads(output.getvalue())["cases"]), len(cases))
                transport.assert_not_called()
