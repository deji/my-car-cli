# Agent workflow reference

This reference is managed by agent-workflow-kit — do not edit it, because
`agent-workflow-migrate upgrade` rewrites it — and orchestration (models, quota,
effort, review pairing, and the closeout guard) lives in the harness skills
(`t3-cheap-workers` in T3 Code, `orca-cheap-workers` in Orca), not here.

## Issue triage (stage 0)

Open issues may be triaged beforehand using the global `issue-triage` skill and
`scripts/gh-triage.py` (comments and labels only, never code or deploys):

- `ready`: posts a `## [PLAN]` through `scripts/gh-issue-workflow.sh comment <n> plan`,
  which becomes the `[PLAN]` stage below; the coordinator reviews it at the plan
  gate instead of re-planning.
- `needs-info` (plus `rfc` when a design choice is required), `duplicate`, or
  `wontfix`: posts an attributed `## [TRIAGE] <outcome>` comment (not a lifecycle
  stage), updates labels, and closes duplicates/wontfix issues as not planned.
- Optional `.agent-workflow.conf` keys: `TRIAGE_LIMIT` (default `3`) and
  `TRIAGE_MIN_AGE_MINUTES` (default `15`).
- `parked`: the owner parks with the `parked` label and triage skips it. The
  parking comment says `Unpark when: <condition>` (convention, not enforced).
  `./scripts/gh-triage.py parked` lists open parked issues read-only;
  `--repos-file <path>` runs over a list and `--json` prints rows. Unparking
  stays the owner's call: remove the label.

## The Issue-First loop

Every bug or feature follows the GitHub Issue-First Workflow enforced by
`scripts/gh-issue-workflow.sh` and `.githooks/commit-msg`:

```bash
# 0. Create the GitHub Issue FIRST (scrubbed for secret/PII hygiene automatically)
./scripts/gh-issue-workflow.sh create "<title>" "<problem-and-scope>" "enhancement"

# Before planning a shared skill, template, or any file another session may be
# editing, list the open PRs and issues that touch it.
./scripts/gh-issue-workflow.sh overlaps --exclude <issue-number> <path>...

# 1. Record the plan (Gate 1 — plan review BEFORE implementation). The plan
#    names Files, Order, Risks and Proof in markdown headings (levels 2-4).
./scripts/gh-issue-workflow.sh comment <issue-number> plan "<plan-and-gate1-review-markdown-or-@file>" \
  --agent <planner-agent> --model <planner-model> --effort high

# 2. Dispatch implement/review per your harness skill, then record
#    Implementation and Testing on the issue.
./scripts/gh-issue-workflow.sh comment <issue-number> implementation "<summary-of-changes>" \
  --agent <implementer-agent> --model <implementer-model> --effort high
./scripts/gh-issue-workflow.sh comment <issue-number> testing "<verify-output>" \
  --agent <implementer-agent> --model <implementer-model> --effort high

# 3. Record the verdict from the read-only, non-author reviewer. The comment
#    ends with a Verdict line and a tally line (see docs/review-rubric.md).
./scripts/gh-issue-workflow.sh comment <issue-number> review "Verdict: APPROVED
Important: 0 · Nits: <n>" \
  --agent <reviewer-agent> --model <reviewer-model> --effort medium

# 4. Record the lessons stage: one encoded guard per lesson (script/test/lint/
#    hook/ci first, then skill, then docs/memory; memory alone is refused), or
#    "No new lessons: <reason>".
./scripts/gh-issue-workflow.sh comment <issue-number> lessons "<what the issue taught, and where each lesson is now encoded>" \
  --agent <coordinator-agent> --model <coordinator-model> --effort high

# 5. Verify all five stages exist in order (plan before the first Refs commit),
#    the latest review is APPROVED with Important: 0 from a non-author model,
#    then close.
./scripts/gh-issue-workflow.sh verify <issue-number>
./scripts/gh-issue-workflow.sh close <issue-number>
```

The commands are the shape, not a fixed assignment: the harness skill picks the
model for each stage, and the repository's `docs/workers.md` names anything else
specific to it.

### Plan standard

A `[PLAN]` passes the cold-reader bar: a worker who never saw the conversation
must be able to implement from it alone. Unless posted with `--human`, the body
needs markdown headings (levels 2-4, case-insensitive, extra words allowed) for
**Files**, **Order**, **Risks** and **Proof**; `comment` refuses missing ones.
When implementation departs from the plan, post an amended `[PLAN]` before
review.

### Review rubric and the APPROVED gate

Every `[REVIEW]` passes the three passes in `docs/review-rubric.md`: Bugs,
Security, and Compliance with the `[PLAN]`. Do not report what CI, hooks or
linters enforce, or generated paths. Unless posted with `--human`, include
`Verdict: APPROVED` or `Verdict: CHANGES REQUESTED` and
`Important: <n> · Nits: <m>` (`|`, `,`, `;` and markdown emphasis tolerated).
`Verdict: APPROVED` is refused when Important is greater than 0; `verify` and
`close` require the latest `[REVIEW]` to be APPROVED with `Important: 0` from a
model different from the latest `[IMPLEMENTATION]` contributor's (either side
`--human` exempt). The refusal names what to post.

### Factory stats

`./scripts/gh-issue-workflow.sh stats [--repo <owner/name>] [--limit <n>] [--json]` is read-only over
the 50 most recently closed issues with a `[PLAN]`; `--repo` reads another
repository (passed to gh as `-R`). Each `--json` row also carries
`implementer_effort`, `reviewer_model`, `self_review`, `chore`,
`rounds_from_text`, `round1_verdict` and `review_unclear`; a field with no evidence is `null`
(`false` for `self_review`, `chore` and `review_unclear`). Any `gh` failure exits 1 and prints no
partial table.

`overlaps` prints one line per open pull request or issue that touches a path
(an exact file or a directory prefix), exits 2 when it found any, and exits 1 on
a `gh` failure.

Set `FORBID_COMMIT_HASHES="true"` in `.agent-workflow.conf` for a rewritten
history: `comment` then refuses bodies citing a commit hash that resolves
locally; describe the change in prose instead.

`COORDINATOR_MODELS` in `.agent-workflow.conf` lists space-separated shell
globs of models that plan, delegate and review rather than implement. `comment`
and `verify` refuse an `[IMPLEMENTATION]` stage from one of them unless the body
carries `Coordinator-implemented: <reason>` (`--human` is exempt; an empty value
disables the guard).

### UI evidence

UI screenshots are opt-in. With `UI_EVIDENCE_ENABLED="true"` and a
`UI_PATH_REGEX`, each plan comment must contain exactly one line, either
`UI evidence: before-and-after` or `UI evidence: none`. For a before-and-after
plan, capture the pre-change shot first:

```bash
./scripts/gh-issue-workflow.sh before-shot <issue-number> --attach "$TMPDIR/before.png#Before: previous screen"
```

`.githooks/commit-msg` refuses a UI commit until that receipt is registered, and
the testing comment attaches the Before shot and the After shot. A testing
comment for work that never opened a UI includes the exact sentence
`No emulator UI was exercised.` While UI evidence is disabled (the default),
none of this is required and `before-shot` refuses to run.

### Attribution, agent commits, and titles

Every stage comment opens with an attributed contributor line:

```markdown
## [IMPLEMENTATION]

_Contributor: `<agent>` (`<model>`, effort: `<effort>`)_
```

Agents commit through `scripts/agent-commit.sh`:

```bash
./scripts/agent-commit.sh --author-name "T3 Code" --author-email "t3-code@bots.invalid" \
  -m "feat: ..." -m "Refs #<number>"
```

It requires a `.invalid` bot identity (never a GitHub noreply address), appends
`Co-authored-by: <owner> <id+login@users.noreply.github.com>` (resolved through
`gh api users/<login>` when `OWNER_LOGIN` is set, `gh api user` otherwise, or
`AWK_CO_AUTHOR_EMAIL`), unsets the skip variables, and validates the composed
message with `.githooks/commit-msg` before committing through
`git -c core.hooksPath=<repo>/.githooks commit`. Logins listed in
`AGENT_LOGINS` are treated as machine bot identities: they are refused as owner
co-authors, refused on direct non-merge commits, make PRs/issues
agent-authored in `scripts/check-title.sh`, and are trusted as issue authors
in `scripts/gh-triage.py` (sorting as agent-filed rather than owner-filed).

`.githooks/commit-msg` enforces no secrets, PII, or local home paths; a
`Refs #<n>` line once `origin` exists (or with `AWK_REQUIRE_ISSUE_REF=1`); no
GitHub auto-closing keywords (even on merges, and even with
`AWK_SKIP_ISSUE_REF=1`); a non-bot `Co-authored-by:` trailer whenever the author
or committer is bot-shaped; and the UI before-shot receipt when UI evidence is
enabled.

The repository's own `.githooks/commit-msg.d/` checks run after the kit's, with
the message path as `$1`, covering commits, pushed commits, and every issue
title, body, label and comment the workflow scripts post; an entry that can't
run or exits non-zero refuses the text. `.githooks/pre-push.d/` checks run on
`git push` after the kit's range audit and `pre-commit`, with the remote
name/URL as arguments and pushed ref lines on stdin. The kit never writes there.

Titles and pull requests:

- `scripts/check-title.sh` runs locally and in CI
  (`.github/workflows/title-check.yml`). Agent PR titles read
  `[<agent> <model> <effort>] <summary>`; agent issue titles read
  `[<agent>] <summary>` or `[<agent> <model> <effort>] <summary>`. On PRs it
  also rejects auto-closing keywords in the PR body and `base..head` commits
  (even on human PRs) while leaving human titles untouched.
- PRs use `.github/pull_request_template.md`: a `Refs #N` plan line, a
  `Models: plan: … · build: … · review: …` line, the verification output block,
  and the `Opened by <Agent>, <owner>'s build agent.` footer — agents replace
  `<Agent>` with their own name (since `scripts/check-title.sh` ignores an
  untouched literal `<Agent>` placeholder).
- `./scripts/test-workflow.sh` is the offline gate for all of the above (stub
  `gh`, no network) and belongs in the repository's own verification command.
