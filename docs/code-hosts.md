# Connecting GitHub and GitLab

MergeTether uses the signed-in CLIs on the Mac. You can connect one GitHub account and one GitLab account at the same time. The accounts can have different usernames. They must use distinct hosts.

## Set up an account

1. Choose either service or both during onboarding or open **Settings → Connections**. **Skip** on the first step leaves both off. **Skip** on the sign-in step keeps the accounts that signed in successfully. An empty board links back to Connections.
2. Both screens show whether the app found the CLI for each enabled service. If needed, install `gh` with `brew install gh` or `glab` with `brew install glab`, then choose **Re-check**.
3. GitHub defaults to `github.com`, including for Enterprise accounts hosted there. If you use another domain, select **GitHub Enterprise with a custom domain** and enter the hostname of the web interface, for example `github.example.org`. An existing custom domain selects the checkbox automatically. For an active connection, choose **Apply domain** or clear the checkbox and choose **Switch to github.com** to confirm the change. GitLab uses the default host in `glab`.
4. Enabling a service checks your login. Choose **Sign in with Terminal** to start `gh auth login --hostname github.com` (or your chosen domain) or `glab auth login` in macOS Terminal. You can also copy the command. MergeTether rechecks pending sign-ins when you return. Use **Re-check** to check manually.
5. Check that the host and username are the ones you want. If a repository is missing, verify that this account can read it. GitHub notifications, review writes and Actions reruns require the corresponding access on the server.
6. Choose board sources for one or both accounts, then continue setup. In **Settings → Connections**, choose **Apply** at the bottom of the window to confirm changes together.

Changing a host or switching a service off ends its session in MergeTether. This leaves the CLI login intact. A temporary read error retains the last confirmed board. The status banner lets you retry.

## Choose board sources

When you upgrade, existing connected accounts keep **Everything**. New accounts start with no sources selected, even when they use the same host as a previous login. Before you confirm a new selection, MergeTether checks sign-in and lists memberships. It can still recover private drafts interrupted during publication. It waits to load board data until you select a source and finish setup or choose **Apply**. The choice is saved separately for each service, hostname and numeric account ID.

- **My repositories** covers the account’s own namespace, including private repositories. A pull request you authored in another owner’s repository belongs to that owner.
- Select any combination of personal projects, GitHub organizations and GitLab groups. A GitLab group includes its subgroups. The refresh button beside a service reloads the memberships visible to the signed-in CLI. A failed membership lookup keeps the saved selection.
- **Everything** replaces the individual selections and includes work shared directly by other owners and future memberships. Selecting an individual row clears **Everything**.
- To pause an account, clear all its sources and choose **Apply**. The Mac and phone stop showing its cards. Previously saved history, private drafts and automation preferences remain available.

MergeTether uses owner-qualified GitHub searches and group-scoped GitLab listings. With personal GitLab projects selected it filters the account’s role listings locally. Both providers return a shared notification feed, which MergeTether filters before loading event details. An empty selection makes no board listing or notification requests.

For individually selected GitHub organizations, the Mac checks whether GitHub CLI can read the organization. If GitHub requires SSO, open the organization’s sign-in from the notice, then sign in again with **Sign in with Terminal**. If GitHub blocks the current IP address, open **Network Settings** and connect through an organization-approved network or VPN. Previously loaded items remain available. MergeTether checks access when you return to the app. You can also choose **Check access**.

Choose **Copy GitHub diagnostics** on the notice to see the last check time, how many organizations were checked and which restriction GitHub confirmed. An unconfirmed recheck keeps the last known block until GitHub confirms access. The report includes the GitHub host and omits organization names, IP addresses, account identities and response bodies. **Everything** and personal repositories alone do not trigger an organization check.

GitLab commit to-dos follow the source selection for their project. Group and account to-dos without a project, such as group epics and SSH key reminders, stay in GitLab even when you select **Everything**. MergeTether keeps their pending IDs during refresh and leaves these to-dos untouched.

## Use the board

The board’s actions menu also includes **Copy GitHub diagnostics** when GitHub is enabled. If a private draft read still has mismatched counts after a retry, **Latest PR refresh results** identifies the affected list of pending reviews, review threads or thread comments. The report shows the expected and received item counts and the number of pages in that attempt. The final count in parentheses is the number of matching failures in the refresh.

The filter selects all services, GitHub or GitLab. GitHub uses `#123` for pull requests and GitLab uses `!123` for merge requests. You can paste a pull request or merge request URL to track it. With both services connected, a repository name or numeric ID also needs a service selection. Inbox actions, manual order, pins, drafts, activity and jobs stay with their originating account.

The phone has its own service filter within the sources selected on the Mac. On the combined board, select a single service to regenerate a batch of drafts. The phone sends commands to the Mac. Changing a login or board sources invalidates commands issued for an earlier selection.

## Automation

Both adapters implement `CodeHostProvider`. A `CodeHostService` binds an adapter to a single login and executable. `CodeHostConnections` shares one settings store and job scheduler between sessions. Board sources limit notifications and new automation. The toolbar’s service filter only changes the view. The lookup control in Settings selects where to search for repositories and people. Profiles, per-project rules, push permissions and publication checks apply to both services. See [Automation and permissions](automation.md).

- GitHub notifications map to inbox items. A thread can be reused for a newer event. MergeTether checks the event again before marking it read. Missing or ambiguous sender information cannot grant author trust.
- GitHub review requests, approvals, conversations and pending reviews use native PR data. Private replies to line comments stay on their original threads. GitHub provides one summary per pending review. If it is occupied, MergeTether preserves it and declines to overwrite it with another general draft.
- If an empty pending review blocks approval, choose **Open in GitHub** in the Mac pull request details. Check your drafts there, then choose **Submit review → Discard review** if you want to clear it. Refresh Details to check whether approval is available.
- GitHub commit checks and commit statuses feed CI readiness. An automatic infrastructure retry must match a stale GitHub Actions check to a verified job on the current commit. An external status, timeout or failing script alone cannot authorize a rerun.
- GitHub branch stacks, merge readiness, auto-merge and merge queue membership feed the common merge checks. GitLab-specific dependency links, merge train recovery and quick actions apply only on GitLab. Missing evidence leaves the relevant operation pending.
- A GitHub worker reads normalized evidence and saves private drafts through the Mac's run-scoped provider command. Draft proof uses MergeTether IDs. The worker must still verify the current account, head and file contents before saving a completion reply. The worker command has no publication operation.

Custom scripts can read `MERGETETHER_CODE_HOST` (`gitHub` or `gitLab`), `MERGETETHER_PROJECT_PATH`, `MERGETETHER_REQUEST_NUMBER`, `MERGETETHER_REQUEST_URL`, `MERGETETHER_REQUEST_TITLE`, `MERGETETHER_REQUEST_AUTHOR`, `MERGETETHER_TODO_ID`, `MERGETETHER_TODO_EVENT`, `MERGETETHER_TODO_ACTOR`, `MERGETETHER_TODO_ACTOR_USERNAME` and `MERGETETHER_TASK_TITLE`. GitLab runs keep the existing `GITLAB_*` names. GitHub runs also expose `GITHUB_PR_*` and `GITHUB_TODO_*`. Check custom scripts and instructions that explicitly name one CLI before enabling the other service.

## Selective publication and recovery

GitLab accepts an individual draft ID. [GitHub submits an entire pending review](https://docs.github.com/en/rest/pulls/reviews#submit-a-review-for-a-pull-request). To send only the selected GitHub comments, MergeTether does the following.

1. Re-read the review, account, commit, base branch and exact selected drafts. Stop before making changes if a parked draft cannot be recreated at its original location.
2. Write the private draft bodies, anchors, thread references and IDs to a local recovery file. Replace the file atomically and sync it before removing a draft remotely.
3. Temporarily remove each unselected comment, checking the live review before each change. Submit only after the remaining IDs, bodies, positions and discussion match the selection.
4. Restore the parked comments immediately, even if the operation was cancelled. A one-time marker identifies a private draft if the response to its creation is lost. MergeTether saves the mapping to the original draft ID, removes the marker and verifies the result. Stored selections and verification files continue to use the original ID.

If the Mac app stops, reconnect the same account. Startup and refresh resume restoration without resubmitting the review. An outstanding request may briefly delay recovery. If the branch changes, access is lost or the server cannot confirm the restored text, keep the backup and use the recovery banner to retry or reveal the private files in Finder. They contain comment text and are stored under **GitHub Drafts** in this installation’s application support directory. Keep them private.

Avoid submitting or editing the same review in another client during this operation. The final read and GitHub's submission are separate server requests. A concurrent change in that interval cannot be excluded atomically.
