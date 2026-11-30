# Contributor notes

Use [the build guide](building.md) for setup and verification, and read
[automation behavior and permissions](automation.md) before changing workflows.
Keep public examples synthetic; never commit live GitLab payloads, credentials,
customer screenshots or personal agent configuration.

## Merge request layouts

Use the same reading order for shared MR metadata on Mac, iPhone and iPad.
Place the author and assignees at the top left and the available header actions
at the top right. Put the repository and MR number 8 pt below that row, with
Draft immediately after the number. Put the title 4 pt below the reference and
left-align the badges beneath the title. Approvals come first, followed by the
issue tag and any remaining badges. Hidden reviews fit their read-only approvals
at the trailing end of the reference row. Details follows the header with
branches, description and the information needed for decisions.

When changing a shared field, check the corresponding views together.

| Surface | macOS | iOS |
| --- | --- | --- |
| Board | [MR card](../Sources/Views/CommandCenterMRCard.swift) | [Remote card, compact content](../iOS/RemoteBoardView.swift) |
| Inbox | [Inbox card dispatch](../Sources/Views/CommandCenterInboxView.swift) | [Inbox, using the compact remote card](../iOS/RemoteInboxView.swift) |
| Hidden | [Hidden assignment card](../Sources/Views/BoardHiddenReviewCard.swift) | [Hidden review card](../iOS/RemoteHiddenReviewCard.swift) |
| Details | [MR detail header](../Sources/Views/CommandCenterMRDetail.swift) | [Remote detail](../iOS/RemoteCardDetail.swift) and [remote card, expanded header](../iOS/RemoteBoardView.swift) |

The board, Hidden and Details use the shared
[MR card metadata layout](../Sources/Views/MRCardMetadataLayout.swift) for
heading order and spacing. [The shared issue tag](../Sources/Views/MRIssueTag.swift)
renders the verifier's ranking on both platforms.

## Why the agent instructions are short

`AGENTS.md` contains compatibility constraints, non-obvious failure modes and
verification boundaries. It deliberately omits a file map, a repeated tech-stack
summary and general coding advice. `CLAUDE.md` imports that same file, so the two
instruction formats cannot quietly diverge.

This is a maintenance choice, not a claim that every model needs the same number
of lines. Recent evidence is mixed: a July 2026 ablation on three repositories
found no measurable correctness change from context strategy within its sample;
a November 2026 study found divergent guidance in 16.1% of manually examined
corresponding sections across instruction-file pairs. Neither result justifies
replacing executable checks with prose. The remote-proof publication gate is
therefore enforced by code and tests as well as documented in prompts.

Sources checked on 6 November 2026:

- [Do Context Files Help Coding Agents?](https://arxiv.org/abs/2607.27250), 28 July 2026 — controlled two-agent ablation; limited task/repository sample.
- [Toward an Evidence-Based Template for Agent Instruction Files](https://arxiv.org/abs/2611.02383), 2 November 2026 — adoption, divergence and maintenance across formats.
- [Iterating Development Workflows with Codex](https://developers.openai.com/cookbook/examples/codex/iterating-development-workflows-with-codex), 3 August 2026 — persistent guidance and optional workflow conventions.

Add a root instruction only when it addresses a recurring, consequential mistake
and is not readily discoverable in code. Put a procedure beside the documentation
for that task. Verify the actual behavior after changing an instruction: a longer
file is not evidence that an agent followed it.
