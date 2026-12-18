## Plan

Refs #N

<!--
Do not use GitHub auto-closing keywords (Closes, Fixes, Resolves, and their
variants) with an issue number in this PR, a commit message, or a comment.
Issues are closed only by `./scripts/gh-issue-workflow.sh close N` after the
five attributed stage comments (plan, implementation, testing, review, lessons)
are verified.
-->

## What changed

<!-- One paragraph per behavioural change. Name the files, the commands, and
the docs updated in the same commit. -->

## Review

Models: plan: `<agent/model>` · build: `<agent/model>` · review: `<agent/model>`

<!-- Effort levels are part of the title: [<agent> <model> <effort>] <summary>. -->

## Test output

Paste the tail of each command:

- `uv run pytest`
- `./scripts/test-workflow.sh`

<!-- Required by CI: scripts/check-title.sh validates agent PR titles, and the
`Opened by ...` footer below is how it recognises an agent-opened PR. -->

---

Opened by <Agent>, Deji's build agent.
