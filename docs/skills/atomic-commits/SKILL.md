---
name: atomic-commits
description: Prepare focused Git commits when the user requests a commit or the repository requires one on completion. Use it to isolate one logical change in a shared working tree and verify what will be committed.
---

# Atomic commits

Each commit should deliver one self-contained change that can be reviewed and reverted as a unit. Include the implementation, tests, migration and documentation that the change needs. Split unrelated fixes or policy changes into their own commits. Keep dependent changes in an order that leaves each commit buildable.

- Inspect the working tree, index and recent history before staging. Identify edits already present and preserve them, including changes in files you also edited.
- Stage explicit files when they contain only the intended change. Select hunks or prepare an isolated patch when files are shared. When the index already contains someone else's work, use an isolated checkout or preserve that staging while assembling your commit.
- Review the complete staged diff and run the relevant checks against the staged change or an equivalent isolated snapshot. Use a message that describes the single outcome and follows the repository's conventions.
- Check the resulting commit and working tree. Push only when authorized, to the intended branch and remote.
