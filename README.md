<div align="center">

<img src="docs/images/mergetether-icon.png" alt="MergeTether owl holding a page of code" width="128"/>

# MergeTether

**A native macOS board for GitHub pull requests and GitLab merge requests.**

See which reviews need you, what’s blocking your merges, and what Codex, Claude or OpenCode can take off your plate.

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)](#get-started)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue)](LICENSE)

</div>

## One board for both services

- **Triage in one place.** See your changes and the ones you review. Filter by GitHub or GitLab, or keep both visible. The inbox brings together unread GitHub notifications, GitLab to-dos and changes that need a look.
- **See what’s blocking a merge.** Check pipelines, approvals, open discussions, and merge dependencies, including stacked MRs, from the card. Open the MR for the discussion, private drafts, and activity history.
- **Catch the decisions that need you.** The menu bar owl opens its eyes and turns orange when a reply draft is ready to publish, an automation run needs a retry, or another decision needs your input. Optional macOS notifications surface the same decisions.

The board defaults to manual ordering. With automation turned off in Settings, each column lists ready requests first and groups drafts under **Drafts**. Drag a card above, between, or below cards in the same column, section, and pin group. On a paired iPhone, touch and hold a card to reorder it on both devices. Choose automatic ordering or turn off attention-based promotion in **Settings → Merge requests**.

## Get started

MergeTether runs on **macOS 14+**. Connect GitHub, GitLab or both during setup. You can also choose **Skip** and use **Settings → Connections** later. When no service is connected, the button on the empty board takes you directly there.

| Service | Install | Sign in |
| --- | --- | --- |
| GitHub.com | `brew install gh` | `gh auth login --hostname github.com` |
| GitHub Enterprise with a custom domain | `brew install gh` | `gh auth login --hostname github.example.org` |
| GitLab.com or self-managed GitLab | `brew install glab` | `glab auth login` |

Setup and **Connections** show whether MergeTether found a service’s CLI once you enable that service. GitHub defaults to `github.com`. If you open GitHub on another domain, select **GitHub Enterprise with a custom domain** and enter that domain without a scheme or path. GitLab uses the default host in `glab`.

Enable the service to check its account. If necessary, choose **Sign in with Terminal** to run the appropriate command above. MergeTether checks again when you return. Each service supports one active host, with a different hostname for each.

Choose **My repositories**, individual GitHub organizations or GitLab groups, or **Everything** for each account. Existing connected accounts keep **Everything** when you upgrade. New accounts start empty. Confirm your selection during setup or choose **Apply** in **Settings → Connections**. [Connection and recovery details](docs/code-hosts.md)

This README describes the current source tree. To run it, install **Xcode 26+** and `mise`, then run these commands from the checkout.

```sh
mise install
mise exec -- tuist generate --no-open
open MergeTether.xcworkspace
```

Run the `MergeTether` scheme in Xcode. For downloadable builds, check the features listed in their release notes. [Build guide](docs/building.md) · [GitHub Releases](https://github.com/vapor-pawelw/merge-tether/releases)

GitHub Releases and Homebrew distribute the Mac app. The public build runs the board and inbox on the Mac. For iPhone or iPad pairing, build both apps with your own relay.

The board works without a coding agent. To run agent actions or automation, select **Codex**, **Claude** or **OpenCode** during onboarding or in **Settings → Agent**. OpenCode uses the provider you connect in OpenCode Desktop or its CLI and the model you select in MergeTether. [CLI setup](docs/automation.md#cli-setup-and-execution)

## Delegate a review or a follow-up

- **When you’re reviewing**, the agent can review the diff, save findings as private review drafts, and revisit them when new commits or replies arrive. Open the drafts alongside the original discussion and publish the comments you choose.
- **When it’s your MR**, the agent can implement and test a fix in an isolated Git worktree. If push is enabled, it checks that the expected code is on the remote branch before drafting a reply that says the fix is in. Failed pipelines and merge conflicts can also become agent tasks.
- **When you want to reply yourself**, turn off **Enable agent comments** under **Automation → Comments**. The agent can still verify and fix feedback. Findings stay in the run summary. When a reply is due, open the feedback, respond and choose **I’ve replied. Continue**. [Comment settings and account rules](docs/automation.md#the-human-checkpoint).
- **When a fix needs a product decision**, choose **Compare options** on the MR card or in Details on your Mac, iPhone or iPad. Save your answer immediately. If an agent is already working on that MR, choose whether to restart it with your decision or let it finish. MergeTether queues verification and any necessary follow-up in the background. [How business decisions work](docs/automation.md#business-decisions).

Turn on **Enable merge request automation** in Settings, choose a profile as a starting point, then set the scope for your repositories and individual MRs. The profile and permissions apply to both services. Only selected board sources trigger new automation and notifications. The service filter in the toolbar changes the view without pausing background work. With automation off you can still start reviews and take actions manually.

| Profile | What it handles |
| --- | --- |
| **Safe** | Automate analysis and preparation, including private drafts. Public actions stay manual. |
| **Trusted** | Allow verified follow-ups and delivery, including pushes, approvals, and publication of eligible replies to AI or bot feedback. You decide when to merge. |
| **Max** | Allow eligible automatic publication and merging. Auto-merge checks the current source commit, pipeline, approvals, discussions, and dependencies. |

Agent progress, results, and failures are visible on the Mac. Permissions for publishing, approving, pushing, and merging are individually configurable. [Automation and permissions](docs/automation.md)

## How it runs

MergeTether is built with **Swift 6 and SwiftUI**. The Mac app talks to GitHub through `gh` and GitLab through `glab`, starts the selected agent CLI in the background, and keeps settings and run history locally. Agent processes have file, command, and network access. The data they read can reach the selected provider. [Agent data and access](docs/automation.md#what-the-agent-sees)

### iPhone and iPad companion

The companion is available in this repository for **iOS 17+**. It mirrors the board and sends confirmed MR actions through a paired, online Mac. Both apps need the same relay address. The Mac handles both services and keeps your credentials. [Companion architecture](docs/remote.md)

1. Deploy the relay to your own Cloudflare account and keep its HTTPS URL and access token. [Relay deployment guide](docs/byo-relay.md#deploy-your-instance)
2. From your checkout, run `./scripts/setup-relay.sh` and enter the URL and token. Then run `mise exec -- tuist generate --no-open` and build the `MergeTether` scheme in Xcode. The URL is embedded in both local builds. The token stays in private storage on your Mac. [Relay configuration](docs/byo-relay.md#interactive-setup-for-an-existing-relay)
3. Run `./scripts/build-ios-ipa.sh` and sign and install the IPA on your iPhone or iPad. Open your locally built Mac app, choose **Enable phone access**, and scan its QR code with the companion. [Build an iOS IPA](docs/building.md#build-an-ios-ipa) · [Pair the apps](docs/byo-relay.md#pair-and-confirm-ownership)

## Contributing

Use the Tuist version pinned in `mise.toml` to generate the project. [Build and test guide](docs/building.md) · [Contributor notes](docs/contributing.md) · [Changelog](CHANGELOG.md)

MergeTether is [MIT-licensed](LICENSE).
