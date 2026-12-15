# Connecting GitHub and GitLab

MergeTether uses the signed-in CLIs on the Mac. You can connect one GitHub account and one GitLab account at the same time. The accounts can have different usernames. They must use distinct hosts.

## Set up an account

1. Choose either service or both during onboarding or open **Settings → Connections**. **Skip** on the first step leaves both off. **Skip** on the sign-in step keeps the accounts that signed in successfully. An empty board links back to Connections.
2. Both screens show whether the app found each CLI before you connect. If needed, install `gh` with `brew install gh` or `glab` with `brew install glab`, then choose **Re-check**.
3. GitHub defaults to `github.com`, including for Enterprise accounts hosted there. If you use another domain, select **GitHub Enterprise with a custom domain** and enter the hostname of the web interface, for example `github.example.org`. An existing custom domain selects the checkbox automatically. For an active connection, choose **Apply domain** or clear the checkbox and choose **Switch to github.com** to confirm the change. GitLab uses the default host in `glab`.
4. Enabling a service checks your login. Choose **Sign in with Terminal** to start `gh auth login --hostname github.com` (or your chosen domain) or `glab auth login` in macOS Terminal. You can also copy the command. MergeTether rechecks pending sign-ins when you return. Use **Re-check** to check manually.
5. Check that the host and username are the ones you want. If a repository is missing, verify that this account can read it. GitHub notifications, review writes and Actions reruns require the corresponding access on the server.

Changing a host or switching a service off ends its session in MergeTether. This leaves the CLI login intact. Upgrading preserves the existing GitLab setup. A temporary read error retains the last confirmed board. The status banner lets you retry.

## Use the board

The filter selects all services, GitHub or GitLab. GitHub uses `#123` for pull requests and GitLab uses `!123` for merge requests. You can paste a pull request or merge request URL to track it. With both services connected, a repository name or numeric ID also needs a service selection. Inbox actions, manual order, pins, drafts, activity and jobs stay with their originating account.

The phone has its own filter. On the combined board, select a single service to regenerate a batch of drafts. The phone sends commands to the Mac. A login change invalidates commands issued for an earlier account.

## Automation

Both adapters implement `CodeHostProvider`. A `CodeHostService` binds an adapter to a single login and executable. `CodeHostConnections` shares one settings store and job scheduler between sessions. Filtering the board never pauses background work. The lookup control in Settings selects where to search for repositories and people. Profiles, per-project rules, push permissions and publication checks apply to both services. See [Automation and permissions](automation.md).

- GitHub notifications map to inbox items. A thread can be reused for a newer event. MergeTether checks the event again before marking it read. Missing or ambiguous sender information cannot grant author trust.
- GitHub review requests, approvals, conversations and pending reviews use native PR data. Private replies to line comments stay on their original threads. GitHub provides one summary per pending review. If it is occupied, MergeTether preserves it and declines to overwrite it with another general draft.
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
