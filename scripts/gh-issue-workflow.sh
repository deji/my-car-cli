#!/usr/bin/env bash
set -euo pipefail

# Enforce the GitHub Issue-First Workflow:
# 1. Every bug or feature MUST be created as a GitHub Issue first.
# 2. All 5 lifecycle stages MUST be posted as attributed comments on the issue:
#    - ## [PLAN]
#    - ## [IMPLEMENTATION]
#    - ## [TESTING]
#    - ## [REVIEW]
#    - ## [LESSONS]
#    The [LESSONS] comment records each lesson as a guardrail, as far left as it
#    will go (script/test/lint/hook/ci, then skill, then docs/memory; a harness's
#    private memory alone is never enough), or says
#    "No new lessons: <reason>". `verify` refuses a close without it unless
#    LESSONS_REQUIRED="false" opts the repository out.
# 3. Every outgoing issue title/body/comment is scrubbed by .githooks/commit-msg
#    before calling `gh` so secrets, tokens, or /Users/... paths can never be
#    posted publicly. GitHub auto-closing keywords are rejected there too: an
#    issue closes only through `close`, after `verify` sees every stage in
#    order, with the [PLAN] posted before any `Refs #<n>` commit.
# 4. `comment` is idempotent: it never posts the same composed body twice, so a
#    retry after a GitHub 5xx that did post cannot double-post a stage.
#
# Attribution defaults come from AWK_AGENT/AWK_MODEL/AWK_EFFORT; `--human`
# records a human contribution instead. Agent-opened issue titles are checked by
# scripts/check-title.sh.
#
# UI evidence is opt-in. `.agent-workflow.conf` enables it with
# UI_EVIDENCE_ENABLED="true" plus a UI_PATH_REGEX; while it is disabled the plan
# does not need a UI evidence line and before-shot refuses to run.
#
# `overlaps` lists the open pull requests and issues that touch the given paths,
# so a change to a shared file is planned against what else is already in flight.
#
# A repository whose history was rewritten can set FORBID_COMMIT_HASHES="true":
# `comment` then refuses a body that cites a commit hash which resolves locally,
# because that hash will go stale.
#
# Coordinator models (COORDINATOR_MODELS, space-separated shell globs) delegate
# implementation to a worker tier; they do not implement an issue themselves.
# `comment` and `verify` refuse an [IMPLEMENTATION] stage from one of those
# models unless the body carries a "Coordinator-implemented: <reason>" line.
# `--human` is exempt, and an empty COORDINATOR_MODELS disables the guard.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$REPO_ROOT"

CONF_FILE="$REPO_ROOT/.agent-workflow.conf"
CHECK_TITLE="$REPO_ROOT/scripts/check-title.sh"
COMMENT_JSON_TMP=""

# Read one KEY="VALUE" pair from .agent-workflow.conf. The file is data only
# and is never sourced, so a value can never execute code.
conf_get() {
  local conf_key="$1"
  local conf_default="${2:-}"
  local conf_value
  if [[ ! -f "$CONF_FILE" ]]; then
    printf '%s' "$conf_default"
    return 0
  fi
  if ! grep -Eq "^[[:space:]]*${conf_key}[[:space:]]*=" "$CONF_FILE"; then
    printf '%s' "$conf_default"
    return 0
  fi
  conf_value="$(sed -n "s/^[[:space:]]*${conf_key}[[:space:]]*=[[:space:]]*//p" "$CONF_FILE" | tail -n 1)"
  case "$conf_value" in
    \"*\")
      conf_value="${conf_value#\"}"
      conf_value="${conf_value%\"}"
      ;;
    \'*\')
      conf_value="${conf_value#\'}"
      conf_value="${conf_value%\'}"
      ;;
  esac
  printf '%s' "$conf_value"
}

UI_EVIDENCE_ENABLED="${AWK_UI_EVIDENCE_ENABLED:-}"
if [[ -z "$UI_EVIDENCE_ENABLED" ]]; then
  UI_EVIDENCE_ENABLED="$(conf_get UI_EVIDENCE_ENABLED "false")"
fi
UI_PATH_REGEX="${AWK_UI_PATH_REGEX:-}"
if [[ -z "$UI_PATH_REGEX" ]]; then
  UI_PATH_REGEX="$(conf_get UI_PATH_REGEX "")"
fi

# The [LESSONS] stage is required unless the repository opts out. Read as data:
# the conf file is never sourced, and anything but an explicit "false" keeps the
# gate on so a typo cannot silently disable it.
LESSONS_REQUIRED="${AWK_LESSONS_REQUIRED:-}"
if [[ -z "$LESSONS_REQUIRED" ]]; then
  LESSONS_REQUIRED="$(conf_get LESSONS_REQUIRED "true")"
fi
if [[ "$LESSONS_REQUIRED" != "false" ]]; then
  LESSONS_REQUIRED="true"
fi

# A repository whose history was rewritten may forbid citing commit hashes in
# issue comments, where they would go stale. Read as data like the lessons gate:
# only exactly "true" turns the check on, so a typo cannot enable it by accident.
FORBID_COMMIT_HASHES="${AWK_FORBID_COMMIT_HASHES:-}"
if [[ -z "$FORBID_COMMIT_HASHES" ]]; then
  FORBID_COMMIT_HASHES="$(conf_get FORBID_COMMIT_HASHES "false")"
fi
if [[ "$FORBID_COMMIT_HASHES" != "true" ]]; then
  FORBID_COMMIT_HASHES="false"
fi

# One canonical model identity for the verify non-author check and stats
# grouping: lowercase, any provider prefix stripped, and a trailing effort
# suffix stripped. Both python blocks exec this exact function.
MODEL_NORMALISER_PY='
def normalise_model(value):
    if not value:
        return None
    name = str(value).strip().lower().rsplit("/", 1)[-1]
    name = re.sub(r"-(?:low|medium|high|xhigh)$", "", name)
    return name or None
'

# Models that coordinate and delegate instead of implementing. Space-separated
# shell globs, read as data like the other settings.
# A missing key keeps the kit default; an explicit empty value disables the tripwire.
if [[ "${AWK_COORDINATOR_MODELS+set}" == "set" ]]; then
  COORDINATOR_MODELS="$AWK_COORDINATOR_MODELS"
else
  COORDINATOR_MODELS="$(conf_get COORDINATOR_MODELS "claude-opus-* gemini-4-neon*")"
fi

# True when the model is one of those coordinator tiers. Model and patterns are
# compared lowercased, and pathname expansion is off for the loop so a pattern
# can never match a file in the working tree.
is_coordinator_model() {
  local model
  local pattern
  local had_noglob=0
  [[ -n "$COORDINATOR_MODELS" ]] || return 1
  model="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$-" in
    *f*) had_noglob=1 ;;
  esac
  set -f
  for pattern in $COORDINATOR_MODELS; do
    if [[ -z "$pattern" ]]; then
      continue
    fi
    pattern="$(printf '%s' "$pattern" | tr '[:upper:]' '[:lower:]')"
    case "$model" in
      $pattern)
        [[ "$had_noglob" -eq 1 ]] || set +f
        return 0
        ;;
    esac
  done
  [[ "$had_noglob" -eq 1 ]] || set +f
  return 1
}

# An [IMPLEMENTATION] stage from a coordinator model must say on its own line
# why the coordinator implemented, with a non-empty reason.
has_coordinator_implemented_line() {
  printf '%s\n' "$1" | grep -Eq '^Coordinator-implemented:[[:blank:]]+[^[:space:]]'
}

# Print the comma-separated plan headings missing from the body. A plan names
# Files, Order, Risks and Proof in markdown headings (levels 2-4), and extra
# words after the required word are fine ("### Files that change"). Exits
# non-zero when the body cannot be parsed.
plan_missing_headings() {
  python3 - "$1" <<'PY'
import re
import sys

body = sys.argv[1]
heading_re = re.compile(r"^[ \t]{0,3}#{2,4}[ \t]+(.+?)[ \t]*#*[ \t]*$")
headings = []
for line in body.replace("\r\n", "\n").splitlines():
    match = heading_re.match(line)
    if match:
        headings.append(match.group(1).lower())
required = ("files", "order", "risks", "proof")
missing = []
for name in required:
    pattern = re.compile(r"(?<![a-z0-9])" + name + r"(?![a-z0-9])")
    if not any(pattern.search(heading) for heading in headings):
        missing.append(name.capitalize())
print(", ".join(missing))
PY
}

# Refuse an unattributed [REVIEW] body without a verdict line and a tally line,
# or one that approves while still reporting Important findings.
check_review_body() {
  python3 - "$1" <<'PY' >&2
import re
import sys

body = sys.argv[1]
markdown_re = re.compile(r"[*_`]+")
plain_lines = [
    markdown_re.sub("", line)
    for line in body.replace("\r\n", "\n").splitlines()
]
verdict_re = re.compile(
    r"^\s*Verdict\s*:\s*(APPROVED|CHANGES REQUESTED)\s*$", re.IGNORECASE
)
tally_re = re.compile(
    r"^\s*Important\s*:\s*(\d+)\s*(?:\u00b7|\||,|;)\s*Nits\s*:\s*(\d+)\s*$",
    re.IGNORECASE,
)
verdicts = []
tally = None
for line in plain_lines:
    match = verdict_re.match(line)
    if match:
        verdicts.append(match.group(1).upper())
    count = tally_re.match(line)
    if count:
        tally = (int(count.group(1)), int(count.group(2)))
if not verdicts:
    print(
        "ERROR: A [REVIEW] comment must include a line 'Verdict: APPROVED' or "
        "'Verdict: CHANGES REQUESTED' (see docs/review-rubric.md)."
    )
    sys.exit(1)
if tally is None:
    print(
        "ERROR: A [REVIEW] comment must include a tally line "
        "'Important: <n> \u00b7 Nits: <m>' (see docs/review-rubric.md)."
    )
    sys.exit(1)
verdict = verdicts[-1]
important, _nits = tally
if verdict == "APPROVED" and important > 0:
    print(
        "ERROR: A [REVIEW] verdict of APPROVED cannot report Important: %d. "
        "Resolve every Important finding and post a fresh review, or post "
        "'Verdict: CHANGES REQUESTED'." % important
    )
    sys.exit(1)
PY
}

# Fail closed on an invalid ERE: grep exits 2 for a broken pattern, and treating
# that as "no match" would silently disable UI evidence.
if [[ -n "$UI_PATH_REGEX" ]]; then
  ui_regex_status=0
  printf '' | grep -Eq -e "$UI_PATH_REGEX" || ui_regex_status=$?
  if [[ "$ui_regex_status" -ge 2 ]]; then
    echo "ERROR: UI_PATH_REGEX is not a valid extended regular expression." >&2
    exit 1
  fi
fi

UI_EVIDENCE_ACTIVE=0
if [[ "$UI_EVIDENCE_ENABLED" == "true" && -n "$UI_PATH_REGEX" ]]; then
  UI_EVIDENCE_ACTIVE=1
fi

check_hygiene_text() {
  local text="$1"
  local tmp_file
  local status=0
  tmp_file="$(mktemp)"
  printf '%s\n' "$text" > "$tmp_file"
  AWK_SKIP_ISSUE_REF=1 AWK_SKIP_ATTRIBUTION=1 \
    sh "$REPO_ROOT/.githooks/commit-msg" "$tmp_file" || status=$?
  rm -f "$tmp_file"
  return "$status"
}

# Refuse a comment body that cites a commit hash while the repository forbids it.
# Only a token that resolves to a commit object counts, so a 64-char sha256 or a
# hex word such as deadbee still passes. The body is passed as an argument, never
# spliced into the program text.
check_commit_hashes() {
  local text="$1"
  local found
  found="$(python3 - "$REPO_ROOT" "$text" <<'PY'
import re
import subprocess
import sys

repo_root = sys.argv[1]
text = sys.argv[2]
tokens = sorted({
    token.lower()
    for token in re.findall(r"(?<![0-9A-Za-z])[0-9a-fA-F]{7,40}(?![0-9A-Za-z])", text)
})
found = []
for token in tokens:
    result = subprocess.run(
        ["git", "-C", repo_root, "cat-file", "-e", token + "^{commit}"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if result.returncode == 0:
        found.append(token)
print(" ".join(found))
PY
)"
  if [[ -n "$found" ]]; then
    echo "ERROR: This repository forbids commit hashes in issue comments (FORBID_COMMIT_HASHES=\"true\"). Found: $found. Describe the change in prose instead." >&2
    exit 1
  fi
}

EVIDENCE_ROOT="${AWK_UI_EVIDENCE_ROOT:-$REPO_ROOT}"
EVIDENCE_ROOT="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$EVIDENCE_ROOT")"
PLAN_OVERRIDE="${AWK_UI_EVIDENCE_PLAN:-}"

# Visual UI paths. A commit that touches one of these is a UI change.
is_ui_path() {
  [[ -n "$UI_PATH_REGEX" ]] || return 1
  printf '%s\n' "$1" | grep -Eq -e "$UI_PATH_REGEX"
}

ui_changes_since_clean() {
  local path base default_branch candidate ref
  {
    git -C "$EVIDENCE_ROOT" diff --name-only
    git -C "$EVIDENCE_ROOT" diff --cached --name-only
    git -C "$EVIDENCE_ROOT" ls-files --others --exclude-standard
    default_branch="$(git -C "$EVIDENCE_ROOT" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    default_branch="${default_branch#origin/}"
    base=""
    for candidate in "$default_branch" main master trunk develop; do
      [[ -n "$candidate" ]] || continue
      for ref in "$candidate" "origin/$candidate"; do
        if git -C "$EVIDENCE_ROOT" rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1; then
          base="$(git -C "$EVIDENCE_ROOT" merge-base HEAD "$ref" 2>/dev/null || true)"
          if [[ -n "$base" ]]; then
            break 2
          fi
        fi
      done
    done
    if [[ -n "$base" ]]; then
      git -C "$EVIDENCE_ROOT" diff --name-only "$base" HEAD
    fi
  } | while IFS= read -r path; do
    if [[ -n "$path" ]] && is_ui_path "$path"; then
      printf '%s\n' "$path"
    fi
  done | awk '!seen[$0]++'
}

plan_evidence_mode() {
  local plan_text="$1"
  local before_count none_count
  before_count="$(printf '%s\n' "$plan_text" | grep -cx 'UI evidence: before-and-after' || true)"
  none_count="$(printf '%s\n' "$plan_text" | grep -cx 'UI evidence: none' || true)"
  if [[ "$before_count" -eq 1 && "$none_count" -eq 0 ]]; then
    printf '%s\n' "before-and-after"
    return 0
  fi
  if [[ "$none_count" -eq 1 && "$before_count" -eq 0 ]]; then
    printf '%s\n' "none"
    return 0
  fi
  return 1
}

latest_plan_text() {
  if [[ -n "$PLAN_OVERRIDE" ]]; then
    printf '%s\n' "$PLAN_OVERRIDE"
    return 0
  fi
  gh issue view "$1" --json comments --jq '[.comments[].body | select(startswith("## [PLAN]"))] | last // ""'
}

# Load the issue's existing comments into COMMENT_JSON_TMP so `comment` never
# posts the same stage twice. Returns non-zero when the list cannot be read; the
# caller then posts as before rather than blocking on a GitHub hiccup.
load_comment_json() {
  if [[ -z "$COMMENT_JSON_TMP" ]]; then
    COMMENT_JSON_TMP="$(mktemp)"
  fi
  gh issue view "$1" --json comments > "$COMMENT_JSON_TMP" 2>/dev/null
}

# Print the URL of an already-posted comment whose body equals "$1" once
# trailing whitespace is trimmed. Exits 0 when one matches, 1 when none does,
# and 2 when the comment list cannot be parsed.
posted_comment_url() {
  python3 - "$COMMENT_JSON_TMP" "$1" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8") as handle:
        raw = handle.read()
except OSError:
    sys.exit(2)
def normalise(text):
    # GitHub can return CRLF bodies; the script composes LF ones.
    return text.replace("\r\n", "\n").replace("\r", "\n").rstrip()


wanted = normalise(sys.argv[2])
try:
    data = json.loads(raw)
except ValueError:
    sys.exit(2)
if not isinstance(data, dict):
    sys.exit(2)
for comment in data.get("comments") or []:
    if not isinstance(comment, dict):
        continue
    if normalise(comment.get("body") or "") == wanted:
        print(comment.get("url") or "")
        sys.exit(0)
sys.exit(1)
PY
}

usage() {
  cat >&2 <<'EOF'
Usage:
  ./scripts/gh-issue-workflow.sh create "<title>" "<body>" [label1,label2]
  ./scripts/gh-issue-workflow.sh comment <issue-number> <plan|implementation|testing|review|lessons> \
      "<body-or-@filepath>" [--attach <image[#alt]>]... \
      [--agent <slug> --model <model>] [--effort <low|medium|high|xhigh|default>] [--human]
  ./scripts/gh-issue-workflow.sh before-shot <issue-number> --attach <image#Before: description>
  ./scripts/gh-issue-workflow.sh verify <issue-number>
  ./scripts/gh-issue-workflow.sh close <issue-number>
  ./scripts/gh-issue-workflow.sh overlaps [--exclude <issue-number>] <path>...
  ./scripts/gh-issue-workflow.sh stats [--repo <owner/name>] [--limit <n>] [--json]

A [PLAN] comment must name Files, Order, Risks and Proof in markdown headings
(levels 2-4, case-insensitive, extra words allowed) and pass the cold-reader
bar: a worker who never saw the conversation can implement from it alone.
A [REVIEW] comment must end with a verdict line ('Verdict: APPROVED' or
'Verdict: CHANGES REQUESTED') and a tally line ('Important: <n> · Nits: <m>');
APPROVED cannot report Important > 0. `verify` (and so `close`) requires the
latest review to be APPROVED with Important: 0 from a non-author model.
See docs/review-rubric.md.

`stats` is read-only: it summarises recently closed issues that have a [PLAN]
(median lead time from the first plan to close, review rounds, first-pass
approval rate overall and per implementer model, lesson kinds and the
shift-left share, and the count of 'No new lessons'). --limit defaults to 50;
--repo <owner/name> reads another repository (passed to gh as -R); --json prints
machine-readable rows and summary. Each --json row also carries
implementer_effort, reviewer_model, self_review, chore, rounds_from_text,
round1_verdict and review_unclear; a field with no evidence is null (false for self_review,
chore and review_unclear). A gh failure exits 1 and prints no partial table.

`overlaps` lists the open pull requests and issues that touch any of the given
paths (a file path or a directory prefix), so a change to a shared file is
planned against what else is in flight. It exits 2 when it printed hits, 0 when
nothing touches them, and 1 when a gh call fails.

Every stage comment is attributed. Pass --agent/--model/--effort (or set
AWK_AGENT/AWK_MODEL/AWK_EFFORT), or --human for a human note.

The fifth stage, [LESSONS], records what the issue taught and where that lesson
is now encoded. Lead with the lesson, then the guard that proves it:
  - Strict Mode calls updaters twice. Encoded: lint — viewer/eslint.config.js no-restricted-syntax
Kinds are script, test, lint, hook, ci, skill, docs, memory, or issue #<number>,
and several may be comma-separated. Push each lesson as far left as it will go:
script/test/lint/hook/ci first, then skill, then docs/memory. A lesson encoded
only in docs or memory must add "why not further left: <reason>", and a lesson
encoded only in memory is refused: a harness's private memory is invisible to
other agents, so also encode it in the repository. Work that taught nothing says
so with a reason:
  No new lessons: the fix was a one-line typo with no new failure mode.
A stage comment is never posted twice: an identical body already on the issue
makes `comment` print "Already posted: <url>" and exit 0.

UI screenshots are optional unless this repository enables them. When
UI_EVIDENCE_ENABLED="true" and UI_PATH_REGEX are set in .agent-workflow.conf,
every plan comment must contain exactly one of these lines:
  UI evidence: before-and-after
  UI evidence: none
When the plan says before-and-after, capture the before shot before editing UI
files. The commit hook rejects a UI commit until that shot is registered:
  ./scripts/gh-issue-workflow.sh before-shot <issue-number> --attach "$TMPDIR/before.png#Before: previous screen"
The testing comment then attaches that same before shot and the after shot:
  --attach "$TMPDIR/before.png#Before: previous screen"
  --attach "$TMPDIR/after.png#After: screen after the change"
Save captures outside the repo. The local path is not posted. A plan of
"UI evidence: none" does not require screenshots, and a testing comment for work
that never opened the UI must include this exact sentence instead:
  No emulator UI was exercised.

Use 'Refs #<number>' in commits and comments. GitHub auto-closing keywords
(Closes, Fixes, Resolves, ...) are rejected; the issue is closed only by
`./scripts/gh-issue-workflow.sh close <number>` after verify passes.

When .agent-workflow.conf sets FORBID_COMMIT_HASHES="true", `comment` refuses a
body that cites a commit hash which resolves locally: a rewritten history makes
that hash go stale, so describe the change in prose instead.

A coordinator model listed in COORDINATOR_MODELS (space-separated shell globs,
default "claude-opus-* gemini-4-neon*") delegates implementation to a worker
tier. `comment` refuses an implementation stage from one of those models, and
`verify` refuses it on the issue, unless the body carries a line:
  Coordinator-implemented: trivial, 12 lines
`--human` is exempt. An empty COORDINATOR_MODELS disables the guard.
EOF
  exit 1
}

CMD="${1:-}"
if [[ -z "$CMD" ]]; then
  usage
fi
shift

case "$CMD" in
  create)
    TITLE="${1:-}"
    BODY="${2:-}"
    LABELS="${3:-}"
    if [[ -z "$TITLE" || -z "$BODY" ]]; then
      usage
    fi
    if [[ "$BODY" == @* ]]; then
      BODY="$(cat "${BODY#@}")"
    fi
    check_hygiene_text "$TITLE"
    check_hygiene_text "$BODY"
    if [[ -n "$LABELS" ]]; then
      check_hygiene_text "$LABELS"
    fi
    if ! "$CHECK_TITLE" --event issues --title "$TITLE" --body "$BODY"; then
      echo "ERROR: Refusing to create the issue: an agent-authored issue title must read '[<agent>] <summary>' or '[<agent> <model> <effort>] <summary>'." >&2
      exit 1
    fi
    if [[ -n "$LABELS" ]]; then
      gh issue create --title "$TITLE" --body "$BODY" --label "$LABELS"
    else
      gh issue create --title "$TITLE" --body "$BODY"
    fi
    ;;

  overlaps)
    OVERLAP_EXCLUDE=""
    OVERLAP_PATHS=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --exclude)
          if [[ -z "${2:-}" ]]; then
            echo "ERROR: --exclude requires an issue number." >&2
            exit 1
          fi
          OVERLAP_EXCLUDE="$2"
          shift 2
          ;;
        --exclude=*)
          OVERLAP_EXCLUDE="${1#*=}"
          if [[ -z "$OVERLAP_EXCLUDE" ]]; then
            echo "ERROR: --exclude requires an issue number." >&2
            exit 1
          fi
          shift
          ;;
        -*)
          echo "ERROR: Unexpected argument '$1'. Use --exclude <issue-number> or a path." >&2
          exit 1
          ;;
        *)
          OVERLAP_PATHS+=("$1")
          shift
          ;;
      esac
    done
    if [[ ${#OVERLAP_PATHS[@]} -eq 0 ]]; then
      usage
    fi
    if [[ -n "$OVERLAP_EXCLUDE" ]] && ! [[ "$OVERLAP_EXCLUDE" =~ ^[0-9]+$ ]]; then
      echo "ERROR: Invalid issue number '$OVERLAP_EXCLUDE' (expected digits only)." >&2
      exit 1
    fi
    OVERLAP_NORMALISED=()
    for overlap_path in "${OVERLAP_PATHS[@]}"; do
      while [[ "$overlap_path" == ./* ]]; do
        overlap_path="${overlap_path#./}"
      done
      while [[ "$overlap_path" == */ ]]; do
        overlap_path="${overlap_path%/}"
      done
      if [[ -z "$overlap_path" || "$overlap_path" == "." ]]; then
        echo "ERROR: Invalid empty path. Pass a file path or a directory prefix." >&2
        exit 1
      fi
      OVERLAP_NORMALISED+=("$overlap_path")
    done
    OVERLAP_TMP="$(mktemp -d)"
    cleanup_overlaps() {
      rm -rf "$OVERLAP_TMP"
    }
    trap cleanup_overlaps EXIT
    # A failed gh call is never reported as "no overlaps": that would let a
    # shared file be edited in parallel with work that is already in flight.
    if ! gh pr list --state open --limit 200 --json number,title,url,headRefName,files \
      > "$OVERLAP_TMP/prs.json"; then
      echo "ERROR: Cannot list open pull requests." >&2
      exit 1
    fi
    overlap_index=0
    OVERLAP_ISSUE_FILES=()
    for overlap_path in "${OVERLAP_NORMALISED[@]}"; do
      overlap_index=$((overlap_index + 1))
      if ! gh issue list --state open --limit 50 \
        --search "\"${overlap_path}\" in:title,body,comments" --json number,title,url \
        > "$OVERLAP_TMP/issues-${overlap_index}.json"; then
        echo "ERROR: Cannot list open issues for '$overlap_path'." >&2
        exit 1
      fi
      OVERLAP_ISSUE_FILES+=("$overlap_path" "$OVERLAP_TMP/issues-${overlap_index}.json")
    done
    overlap_status=0
    python3 - "$OVERLAP_TMP/prs.json" "$OVERLAP_EXCLUDE" "${OVERLAP_ISSUE_FILES[@]}" \
      > "$OVERLAP_TMP/hits.txt" <<'PY' || overlap_status=$?
import json
import sys


def load(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, list) else None


prs_path = sys.argv[1]
exclude = sys.argv[2].strip()
rest = sys.argv[3:]
paths = rest[0::2]
issue_files = rest[1::2]

prs = load(prs_path)
if prs is None:
    print("ERROR: gh returned output that is not a JSON list of pull requests", file=sys.stderr)
    sys.exit(1)

hits = []
for pr in prs:
    if not isinstance(pr, dict):
        continue
    matched = []
    for item in pr.get("files") or []:
        file_path = item.get("path") if isinstance(item, dict) else None
        if not file_path:
            continue
        # A sibling such as t3-cheap-workers-extra/x must not match the prefix
        # t3-cheap-workers: only an exact path or a real child directory does.
        if any(file_path == want or file_path.startswith(want + "/") for want in paths):
            if file_path not in matched:
                matched.append(file_path)
    if matched:
        hits.append(
            "PR #%s %s [%s] touches %s %s"
            % (pr.get("number"), pr.get("title") or "", pr.get("headRefName") or "",
               ", ".join(matched), pr.get("url") or "")
        )

seen = set()
for path, issue_file in zip(paths, issue_files):
    issues = load(issue_file)
    if issues is None:
        print("ERROR: gh returned output that is not a JSON list of issues", file=sys.stderr)
        sys.exit(1)
    for issue in issues:
        if not isinstance(issue, dict):
            continue
        number = str(issue.get("number"))
        if exclude and number == exclude:
            continue
        if number in seen:
            continue
        seen.add(number)
        hits.append(
            "Issue #%s %s mentions %s %s"
            % (number, issue.get("title") or "", path, issue.get("url") or "")
        )

for line in hits:
    print(line)
sys.exit(2 if hits else 0)
PY
    if [[ "$overlap_status" -eq 0 ]]; then
      overlap_joined="$(python3 -c 'import sys; print(", ".join(sys.argv[1:]))' "${OVERLAP_NORMALISED[@]}")"
      echo "No open PRs or issues touch: $overlap_joined"
      exit 0
    fi
    if [[ "$overlap_status" -eq 2 ]]; then
      cat "$OVERLAP_TMP/hits.txt"
      exit 2
    fi
    echo "ERROR: Cannot read open pull requests or issues from gh." >&2
    exit 1
    ;;

  comment)
    ISSUE_NUM="${1:-}"
    STAGE_RAW="${2:-}"
    BODY="${3:-}"
    if [[ -z "$ISSUE_NUM" || -z "$STAGE_RAW" || -z "$BODY" ]]; then
      usage
    fi
    if ! [[ "$ISSUE_NUM" =~ ^[0-9]+$ ]]; then
      echo "ERROR: Invalid issue number '$ISSUE_NUM' (expected digits only)." >&2
      exit 1
    fi
    if [[ "$BODY" == @* ]]; then
      BODY="$(cat "${BODY#@}")"
    fi
    STAGE_UPPER="$(printf '%s' "$STAGE_RAW" | tr '[:lower:]' '[:upper:]')"
    case "$STAGE_UPPER" in
      PLAN|IMPLEMENTATION|TESTING|REVIEW|LESSONS)
        ;;
      *)
        echo "ERROR: Invalid stage '$STAGE_RAW'. Expected one of: plan, implementation, testing, review, lessons." >&2
        exit 1
        ;;
    esac
    shift 3
    ATTACH_FLAGS=()
    BEFORE_FLAGS=()
    AFTER_FLAGS=()
    OTHER_FLAGS=()
    BEFORE_SOURCE=""
    EVIDENCE_DIR=""
    HUMAN=0
    AGENT=""
    MODEL=""
    EFFORT=""
    cleanup_evidence() {
      if [[ -n "$EVIDENCE_DIR" && -d "$EVIDENCE_DIR" ]]; then
        rm -rf "$EVIDENCE_DIR"
      fi
      if [[ -n "$COMMENT_JSON_TMP" && -f "$COMMENT_JSON_TMP" ]]; then
        rm -f "$COMMENT_JSON_TMP"
      fi
    }
    trap cleanup_evidence EXIT
    evidence_n=0
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --human)
          HUMAN=1
          shift
          ;;
        --agent)
          if [[ -z "${2:-}" ]]; then
            echo "ERROR: --agent requires a value." >&2
            exit 1
          fi
          AGENT="$2"
          shift 2
          ;;
        --agent=*)
          AGENT="${1#*=}"
          shift
          ;;
        --model)
          if [[ -z "${2:-}" ]]; then
            echo "ERROR: --model requires a value." >&2
            exit 1
          fi
          MODEL="$2"
          shift 2
          ;;
        --model=*)
          MODEL="${1#*=}"
          shift
          ;;
        --effort)
          if [[ -z "${2:-}" ]]; then
            echo "ERROR: --effort requires a value." >&2
            exit 1
          fi
          EFFORT="$2"
          shift 2
          ;;
        --effort=*)
          EFFORT="${1#*=}"
          shift
          ;;
        --attach)
          if [[ -z "${2:-}" ]]; then
            echo "ERROR: --attach requires an image path, optionally followed by #alt text." >&2
            exit 1
          fi
          spec="$2"
          shift 2
          src_path="${spec%%#*}"
          if [[ "$spec" == *"#"* ]]; then
            alt_text="${spec#*#}"
          else
            alt_text="Emulator evidence"
          fi
          if [[ -z "$alt_text" ]]; then
            echo "ERROR: --attach alt text is empty." >&2
            exit 1
          fi
          if [[ ! -f "$src_path" ]]; then
            echo "ERROR: Screenshot does not exist or is not a file." >&2
            exit 1
          fi
          resolved="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$src_path")"
          case "$resolved" in
            "$REPO_ROOT"/*|"$EVIDENCE_ROOT"/*)
              echo "ERROR: Screenshots must be saved outside the repository so they are not committed. Write them under the system temp directory and pass that path to --attach." >&2
              exit 1
              ;;
          esac
          ext="$(printf '%s' "${resolved##*.}" | tr '[:upper:]' '[:lower:]')"
          case "$ext" in
            png|jpg|jpeg|webp|gif)
              ;;
            *)
              echo "ERROR: --attach accepts png, jpg, jpeg, webp, or gif screenshots." >&2
              exit 1
              ;;
          esac
          size="$(wc -c < "$resolved" | tr -d ' ')"
          if [[ "$size" -eq 0 || "$size" -gt 10485760 ]]; then
            echo "ERROR: Screenshot must be non-empty and at most 10 MB." >&2
            exit 1
          fi
          check_hygiene_text "$alt_text"
          if [[ -z "$EVIDENCE_DIR" ]]; then
            EVIDENCE_DIR="$(mktemp -d)"
          fi
          evidence_n=$((evidence_n + 1))
          safe_copy="$EVIDENCE_DIR/emulator-evidence-${evidence_n}.${ext}"
          cp "$resolved" "$safe_copy"
          lower_alt="$(printf '%s' "$alt_text" | tr '[:upper:]' '[:lower:]')"
          is_before=0
          is_after=0
          case "$lower_alt" in
            *before*) is_before=1 ;;
          esac
          case "$lower_alt" in
            *after*) is_after=1 ;;
          esac
          if [[ "$is_before" -eq 1 && "$is_after" -eq 0 ]]; then
            if [[ -z "$BEFORE_SOURCE" ]]; then
              BEFORE_SOURCE="$resolved"
            fi
            BEFORE_FLAGS+=(--attach "${safe_copy}#${alt_text}")
          elif [[ "$is_after" -eq 1 && "$is_before" -eq 0 ]]; then
            AFTER_FLAGS+=(--attach "${safe_copy}#${alt_text}")
          else
            OTHER_FLAGS+=(--attach "${safe_copy}#${alt_text}")
          fi
          ;;
        *)
          echo "ERROR: Unexpected argument '$1'. Use --attach <image[#alt]>, --agent, --model, --effort, or --human." >&2
          exit 1
          ;;
      esac
    done
    if [[ ${#BEFORE_FLAGS[@]} -gt 0 ]]; then
      ATTACH_FLAGS+=("${BEFORE_FLAGS[@]}")
    fi
    if [[ ${#AFTER_FLAGS[@]} -gt 0 ]]; then
      ATTACH_FLAGS+=("${AFTER_FLAGS[@]}")
    fi
    if [[ ${#OTHER_FLAGS[@]} -gt 0 ]]; then
      ATTACH_FLAGS+=("${OTHER_FLAGS[@]}")
    fi
    if [[ "$STAGE_UPPER" == "PLAN" ]]; then
      if ! plan_evidence_mode "$BODY" >/dev/null; then
        if [[ "$UI_EVIDENCE_ACTIVE" -eq 1 ]]; then
          echo "ERROR: A plan comment must contain exactly one line, either 'UI evidence: before-and-after' or 'UI evidence: none'." >&2
          exit 1
        fi
        before_n="$(printf '%s\n' "$BODY" | grep -cx 'UI evidence: before-and-after' || true)"
        none_n="$(printf '%s\n' "$BODY" | grep -cx 'UI evidence: none' || true)"
        if [[ "$before_n" -gt 0 && "$none_n" -gt 0 ]]; then
          echo "ERROR: A plan comment cannot declare both 'UI evidence: before-and-after' and 'UI evidence: none'." >&2
          exit 1
        fi
      fi
    fi
    if [[ "$HUMAN" -eq 1 ]]; then
      if [[ -n "$AGENT" || -n "$MODEL" || -n "$EFFORT" ]]; then
        echo "ERROR: --human cannot be combined with --agent, --model, or --effort." >&2
        exit 1
      fi
      CONTRIBUTOR='_Contributor: human_'
    else
      if [[ -z "$AGENT" ]]; then AGENT="${AWK_AGENT:-}"; fi
      if [[ -z "$MODEL" ]]; then MODEL="${AWK_MODEL:-}"; fi
      if [[ -z "$EFFORT" ]]; then EFFORT="${AWK_EFFORT:-}"; fi
      if [[ -z "$AGENT" ]]; then
        echo "ERROR: Agent attribution required: pass --agent <slug> --model <model> (or --human for a human comment)." >&2
        exit 1
      fi
      if [[ -z "$MODEL" ]]; then
        echo "ERROR: Agent attribution required: pass --model <model> (or --human for a human comment)." >&2
        exit 1
      fi
      if ! printf '%s' "$AGENT" | grep -Eq '^[a-z0-9][a-z0-9-]*$'; then
        echo "ERROR: --agent must match ^[a-z0-9][a-z0-9-]*$ (got: $AGENT)." >&2
        exit 1
      fi
      if ! printf '%s' "$MODEL" | grep -Eq '^[a-z0-9][a-z0-9._/-]*$'; then
        echo "ERROR: --model must match ^[a-z0-9][a-z0-9._/-]*$ (got: $MODEL)." >&2
        exit 1
      fi
      if [[ -n "$EFFORT" ]]; then
        case "$EFFORT" in
          low|medium|high|xhigh|default)
            ;;
          *)
            echo "ERROR: --effort must be one of: low, medium, high, xhigh, default." >&2
            exit 1
            ;;
        esac
        CONTRIBUTOR="_Contributor: \`${AGENT}\` (\`${MODEL}\`, effort: \`${EFFORT}\`)_"
      else
        CONTRIBUTOR="_Contributor: \`${AGENT}\` (\`${MODEL}\`)_"
      fi
    fi
    if [[ "$STAGE_UPPER" == "PLAN" && "$HUMAN" -eq 0 ]]; then
      missing_headings="$(plan_missing_headings "$BODY")" || exit 1
      if [[ -n "$missing_headings" ]]; then
        echo "ERROR: Refusing the [PLAN] stage: missing required heading(s): ${missing_headings}. A plan names Files, Order, Risks and Proof in markdown headings (levels 2-4, case-insensitive, extra words allowed, e.g. '### Files that change')." >&2
        echo "Cold-reader bar: a worker who never saw the conversation must be able to implement from the plan alone." >&2
        exit 1
      fi
    fi
    if [[ "$STAGE_UPPER" == "REVIEW" && "$HUMAN" -eq 0 ]]; then
      check_review_body "$BODY" || exit 1
    fi
    # The coordinator plans, delegates and reviews; it does not implement its
    # own issue. Only an explicit, reasoned exception passes.
    if [[ "$STAGE_UPPER" == "IMPLEMENTATION" && "$HUMAN" -eq 0 ]] && is_coordinator_model "$MODEL"; then
      if ! has_coordinator_implemented_line "$BODY"; then
        echo "ERROR: Refusing the [IMPLEMENTATION] stage: '$MODEL' is a coordinator model (COORDINATOR_MODELS), and a coordinator delegates implementation to a worker tier. See the Implementation tripwire in the t3-cheap-workers / orca-cheap-workers skill. If this task was genuinely trivial, add a line 'Coordinator-implemented: trivial, N lines' with the reason." >&2
        exit 1
      fi
    fi
    if [[ "$STAGE_UPPER" == "TESTING" ]]; then
      receipt="$EVIDENCE_ROOT/.agent-ui-evidence/$ISSUE_NUM/receipt"
      receipt_mode=""
      if [[ -f "$receipt" ]]; then
        receipt_mode="$(grep '^mode=' "$receipt" | head -n 1 | cut -d= -f2- || true)"
      fi
      # A failed `gh issue view` must not silently disable the UI gate. When UI
      # evidence is enabled, only a local receipt that recorded mode=none lets
      # the testing comment proceed without reading the plan.
      plan_text=""
      plan_status=0
      plan_text="$(latest_plan_text "$ISSUE_NUM" 2>/dev/null)" || plan_status=$?
      if [[ "$plan_status" -ne 0 ]]; then
        if [[ "$UI_EVIDENCE_ENABLED" == "true" && "$receipt_mode" != "none" ]]; then
          echo "ERROR: Cannot read the issue plan from GitHub to verify UI evidence requirements." >&2
          exit 1
        fi
        plan_text=""
      fi
      evidence_mode="$(plan_evidence_mode "$plan_text" || true)"
      if [[ -z "$evidence_mode" && -n "$receipt_mode" ]]; then
        evidence_mode="$receipt_mode"
      fi
      if [[ "$UI_EVIDENCE_ENABLED" == "true" && -z "$evidence_mode" ]]; then
        echo "ERROR: Cannot verify UI evidence requirements: the plan has no valid 'UI evidence:' line and no before-shot receipt exists." >&2
        exit 1
      fi
      if [[ "$evidence_mode" == "before-and-after" ]]; then
        if printf '%s\n' "$BODY" | grep -Fq 'No emulator UI was exercised.'; then
          echo "ERROR: The plan requires 'UI evidence: before-and-after'; the no-UI opt-out is not permitted." >&2
          exit 1
        fi
        if [[ ${#BEFORE_FLAGS[@]} -lt 2 || ${#AFTER_FLAGS[@]} -lt 2 ]]; then
          echo "ERROR: The plan requires a Before screenshot and an After screenshot. Capture the before shot with before-shot before editing UI files, then attach both on this testing comment." >&2
          exit 1
        fi
        if [[ ! -f "$receipt" ]]; then
          echo "ERROR: No before-shot receipt for issue $ISSUE_NUM. Run before-shot before editing UI files." >&2
          exit 1
        fi
        want_sha="$(grep '^sha256=' "$receipt" | head -n 1 | cut -d= -f2- || true)"
        got_sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$BEFORE_SOURCE")"
        if [[ "$got_sha" != "$want_sha" ]]; then
          echo "ERROR: The Before screenshot does not match the one registered before the UI change." >&2
          exit 1
        fi
      elif [[ "$UI_EVIDENCE_ACTIVE" -eq 1 ]]; then
        if printf '%s\n' "$BODY" | grep -Eiq 'emulator|screencap|screenshot|pixel_8|home screen|home-screen|launcher'; then
          if ! printf '%s\n' "$BODY" | grep -Fq 'No emulator UI was exercised.'; then
            if [[ "$evidence_mode" == "none" ]]; then
              :
            else
              echo "ERROR: Emulator evidence is not registered. The plan must say 'UI evidence: before-and-after' or 'UI evidence: none', and a before-and-after change must run before-shot before any UI edit." >&2
              exit 1
            fi
          fi
        fi
      fi
    fi
    # Drop a leading "## [STAGE]" heading (and the blank lines under it) so a
    # pasted body cannot duplicate the header this script composes.
    BODY_CLEAN="$(printf '%s\n' "$BODY" | awk -v stage_upper="$STAGE_UPPER" '
      BEGIN { skipping = 1 }
      {
        if (skipping) {
          line = $0
          if (toupper(line) ~ ("^## \\[" stage_upper "\\][[:space:]]*$")) { next }
          if (line ~ /^[[:space:]]*$/) { next }
          skipping = 0
        }
        print
      }')"
    FULL_COMMENT="## [${STAGE_UPPER}]"$'\n\n'"${CONTRIBUTOR}"$'\n\n'"${BODY_CLEAN}"
    check_hygiene_text "$FULL_COMMENT"
    if [[ "$FORBID_COMMIT_HASHES" == "true" ]]; then
      check_commit_hashes "$FULL_COMMENT"
    fi
    # A GitHub 502 can still have posted the comment: a blind retry
    # double-posted a stage on avatar-3d #15. Look for the exact composed body
    # first, and treat an identical body that appears after a failed post as
    # success instead of posting it twice.
    # Attachments are appended to the stored body, so an exact match is not
    # possible with them, and a match on the bare body would skip the upload:
    # only comments without attachments are deduplicated.
    if [[ ${#ATTACH_FLAGS[@]} -eq 0 ]] && load_comment_json "$ISSUE_NUM"; then
      existing_status=0
      existing_url="$(posted_comment_url "$FULL_COMMENT")" || existing_status=$?
      if [[ "$existing_status" -eq 0 ]]; then
        echo "Already posted: ${existing_url:-issue #$ISSUE_NUM}"
        exit 0
      fi
    fi
    post_status=0
    # Bash 3.2 with `set -u` rejects an empty "${array[@]}".
    if [[ ${#ATTACH_FLAGS[@]} -eq 0 ]]; then
      gh issue comment "$ISSUE_NUM" --body "$FULL_COMMENT" || post_status=$?
    else
      gh issue comment "$ISSUE_NUM" --body "$FULL_COMMENT" "${ATTACH_FLAGS[@]}" || post_status=$?
    fi
    if [[ "$post_status" -ne 0 ]]; then
      if [[ ${#ATTACH_FLAGS[@]} -eq 0 ]] && load_comment_json "$ISSUE_NUM"; then
        existing_status=0
        existing_url="$(posted_comment_url "$FULL_COMMENT")" || existing_status=$?
        if [[ "$existing_status" -eq 0 ]]; then
          echo "Posted despite gh error: ${existing_url:-issue #$ISSUE_NUM}"
          exit 0
        fi
      fi
      exit "$post_status"
    fi
    ;;

  before-shot)
    ISSUE_NUM="${1:-}"
    if [[ -z "$ISSUE_NUM" ]]; then
      usage
    fi
    if ! [[ "$ISSUE_NUM" =~ ^[0-9]+$ ]]; then
      echo "ERROR: Invalid issue number '$ISSUE_NUM' (expected digits only)." >&2
      exit 1
    fi
    shift
    if [[ "$UI_EVIDENCE_ACTIVE" -ne 1 ]]; then
      echo "ERROR: UI evidence capture is disabled for this repository." >&2
      echo "Set UI_EVIDENCE_ENABLED=\"true\" and UI_PATH_REGEX in .agent-workflow.conf, or re-run:" >&2
      echo "  agent-workflow-migrate migrate --ui-regex '<extended-regex-of-UI-paths>'" >&2
      exit 1
    fi
    src_path=""
    alt_text=""
    while [[ $# -gt 0 ]]; do
      if [[ "$1" != "--attach" || -z "${2:-}" ]]; then
        echo "ERROR: before-shot takes --attach <image#Before: description>." >&2
        exit 1
      fi
      spec="$2"
      shift 2
      src_path="${spec%%#*}"
      if [[ "$spec" == *"#"* ]]; then
        alt_text="${spec#*#}"
      else
        alt_text=""
      fi
    done
    plan_text="$(latest_plan_text "$ISSUE_NUM")"
    if ! mode="$(plan_evidence_mode "$plan_text")"; then
      echo "ERROR: Issue #$ISSUE_NUM has no plan line 'UI evidence: before-and-after' or 'UI evidence: none'." >&2
      exit 1
    fi
    head_sha="$(git -C "$EVIDENCE_ROOT" rev-parse HEAD)"
    receipt_dir="$EVIDENCE_ROOT/.agent-ui-evidence/$ISSUE_NUM"
    mkdir -p "$receipt_dir"
    if [[ "$mode" == "none" ]]; then
      printf 'issue=%s\nmode=none\nhead=%s\n' "$ISSUE_NUM" "$head_sha" > "$receipt_dir/receipt"
      echo "Plan says no UI screenshots. Registered that decision for issue #$ISSUE_NUM."
      exit 0
    fi
    lower_alt="$(printf '%s' "$alt_text" | tr '[:upper:]' '[:lower:]')"
    case "$lower_alt" in
      *before*)
        case "$lower_alt" in
          *after*)
            echo "ERROR: The before shot alt text must contain Before and must not contain After." >&2
            exit 1
            ;;
        esac
        ;;
      *)
        echo "ERROR: before-shot requires --attach <image#Before: what the screen showed>." >&2
        exit 1
        ;;
    esac
    if [[ ! -f "$src_path" ]]; then
      echo "ERROR: Screenshot does not exist or is not a file." >&2
      exit 1
    fi
    resolved="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$src_path")"
    case "$resolved" in
      "$EVIDENCE_ROOT"/*|"$REPO_ROOT"/*)
        echo "ERROR: Screenshots must be saved outside the repository so they are not committed. Write them under the system temp directory and pass that path to --attach." >&2
        exit 1
        ;;
    esac
    check_hygiene_text "$alt_text"
    dirty="$(ui_changes_since_clean || true)"
    if [[ -n "$dirty" ]]; then
      echo "ERROR: UI files already differ from the pre-change tree. Capture the before screenshot before editing them:" >&2
      printf '%s\n' "$dirty" >&2
      exit 1
    fi
    ext="$(printf '%s' "${resolved##*.}" | tr '[:upper:]' '[:lower:]')"
    case "$ext" in
      png|jpg|jpeg|webp|gif) ;;
      *)
        echo "ERROR: --attach accepts png, jpg, jpeg, webp, or gif screenshots." >&2
        exit 1
        ;;
    esac
    sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$resolved")"
    cp "$resolved" "$receipt_dir/before.$ext"
    printf 'issue=%s\nmode=before-and-after\nhead=%s\nsha256=%s\nalt=%s\nimage=.agent-ui-evidence/%s/before.%s\n' \
      "$ISSUE_NUM" "$head_sha" "$sha" "$alt_text" "$ISSUE_NUM" "$ext" > "$receipt_dir/receipt"
    echo "Registered the before screenshot for issue #$ISSUE_NUM at commit $head_sha."
    ;;

  verify)
    ISSUE_NUM="${1:-}"
    if [[ -z "$ISSUE_NUM" ]]; then
      usage
    fi
    if ! [[ "$ISSUE_NUM" =~ ^[0-9]+$ ]]; then
      echo "ERROR: Invalid issue number '$ISSUE_NUM' (expected digits only)." >&2
      exit 1
    fi
    ISSUE_JSON_TMP="$(mktemp)"
    cleanup_json() {
      rm -f "$ISSUE_JSON_TMP"
    }
    trap cleanup_json EXIT
    if ! gh issue view "$ISSUE_NUM" --json number,title,state,comments > "$ISSUE_JSON_TMP"; then
      echo "ERROR: Cannot read GitHub Issue #$ISSUE_NUM." >&2
      exit 1
    fi
    # Author time (kept across rebases) of the earliest commit with a
    # `Refs #<n>` trailer line, on any local or remote-tracking branch (not
    # tags or stashes). Prose that merely mentions "Refs #<n>" mid-line
    # doesn't count. Prune abandoned branches that carried early commits.
    if ! git -C "$EVIDENCE_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
      echo "ERROR: $EVIDENCE_ROOT is not a git repository; cannot check that the plan came first." >&2
      exit 1
    fi
    refs_pattern='^[[:space:]]*Refs #'"${ISSUE_NUM}"'([^0-9]|$)'
    log_scope=(--branches --remotes)
    # A detached HEAD (CI checkout, unpushed worktree) counts too.
    if git -C "$EVIDENCE_ROOT" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
      log_scope+=(HEAD)
    fi
    if ! refs_log="$(git -C "$EVIDENCE_ROOT" log "${log_scope[@]}" -E --grep="$refs_pattern" --format='%at %h')"; then
      echo "ERROR: git log failed in $EVIDENCE_ROOT; cannot check that the plan came first." >&2
      exit 1
    fi
    FIRST_REFS_COMMIT="$(printf '%s\n' "$refs_log" | sed '/^$/d' | sort -n | head -n 1)"
    python3 - "$ISSUE_NUM" "$ISSUE_JSON_TMP" "$FIRST_REFS_COMMIT" "$LESSONS_REQUIRED" "$COORDINATOR_MODELS" "$MODEL_NORMALISER_PY" <<'PY'
import datetime
import fnmatch
import json
import re
import sys

exec(sys.argv[6])
issue_num = sys.argv[1]
with open(sys.argv[2], "r", encoding="utf-8") as fh:
    raw = fh.read()
first_commit = sys.argv[3].split() if len(sys.argv) > 3 and sys.argv[3].strip() else None
# Local commit clocks and GitHub's can differ slightly (commit check only).
CLOCK_SKEW_S = 120

try:
    data = json.loads(raw)
except ValueError:
    print("ERROR: gh returned output that is not JSON", file=sys.stderr)
    sys.exit(1)

STAGES = ("PLAN", "IMPLEMENTATION", "TESTING", "REVIEW")
LESSONS_REQUIRED = len(sys.argv) > 4 and sys.argv[4].strip().lower() == "true"
COORDINATOR_MODELS = sys.argv[5].split() if len(sys.argv) > 5 else []
if LESSONS_REQUIRED:
    STAGES = STAGES + ("LESSONS",)
HEADER_RE = re.compile(r"^## \[(" + "|".join(STAGES) + r")\][ \t]*$")
CONTRIBUTOR_RE = re.compile(r"(?m)^_Contributor:[ \t]+.+_[ \t]*$")
# The model is the first value in "(<model>, ...)", backticks optional.
CONTRIBUTOR_MODEL_RE = re.compile(r"\(`?([^`,)\s]+)`?")
# A coordinator that implemented anyway says why on its own line, with a reason.
COORDINATOR_REASON_RE = re.compile(r"(?m)^Coordinator-implemented:[ \t]+\S")
COORDINATOR_HELP = (
    "A coordinator model delegates implementation to a worker tier; the "
    "Implementation tripwire in\nthe t3-cheap-workers / orca-cheap-workers "
    "skill owns the rule. Genuine exceptions say\n"
    "'Coordinator-implemented: trivial, N lines' or 'Coordinator-implemented: "
    "all implementer tiers exhausted'\n(which means escalate first)."
)

# A [LESSONS] body is valid when it either states why there is nothing to
# record, or encodes at least one lesson at a concrete location.
NO_NEW_RE = re.compile(r"^[ \t]*(?:[-*][ \t]+)?No new lessons:[ \t]*\S", re.IGNORECASE)
NO_NEW_BARE_RE = re.compile(r"^[ \t]*(?:[-*][ \t]+)?No new lessons:", re.IGNORECASE)
LIST_ITEM_RE = re.compile(r"^[ \t]*[-*][ \t]+")
ENCODED_RE = re.compile(r"\bEncoded:[ \t]*", re.IGNORECASE)
# Markdown emphasis and code spans around "Encoded:" or the kinds are cosmetic.
MARKDOWN_RE = re.compile(r"[*_`]+")
WHY_RE = re.compile(r"why not further left:[ \t]*\S", re.IGNORECASE)
KIND_RE = re.compile(r"^[ \t]*(?:script|test|lint|hook|ci|skill|docs|memory)[ \t]*$", re.IGNORECASE)
ISSUE_KIND_RE = re.compile(r"^[ \t]*issue[ \t]*#[0-9]+[ \t]*$", re.IGNORECASE)
KIND_SEPARATOR_RE = re.compile(r"\s*,\s*|\s+and\s+", re.IGNORECASE)
# The kinds end at the first dash or colon; everything after it is where the
# guard lives.
LOCATION_RE = re.compile(r"\s*(?:\u2014|\u2013|\s-\s|:)\s*")
LESSON_EXAMPLE = (
    "- Strict Mode calls updaters twice. Encoded: lint \u2014 "
    "viewer/eslint.config.js no-restricted-syntax"
)
LESSON_HELP = (
    "Record one lesson per list item: the lesson, then where it is now encoded.\n"
    "  %s\n"
    "Push every lesson as far left as it will go: script/test/lint/hook/ci first,\n"
    "then skill, then docs/memory. A lesson encoded only in docs or memory must\n"
    "add 'why not further left: <reason>'. Memory alone is never enough: a\n"
    "harness's private memory is invisible to other agents, so also encode the\n"
    "lesson in the repository. Work that taught nothing says so with a\n"
    "reason, e.g. 'No new lessons: the fix was a one-line typo with no new failure mode.'"
    % LESSON_EXAMPLE
)


def classify_lesson(line):
    """Return ("lesson", kinds, location), ("invalid", [], []) or (None, [], [])."""
    if not LIST_ITEM_RE.match(line):
        return None, [], []
    # Strip the list marker, then cosmetic markdown, and use the LAST
    # "Encoded:" so a lesson that mentions the word in its prose still parses.
    plain = MARKDOWN_RE.sub("", LIST_ITEM_RE.sub("", line, count=1))
    matches = list(ENCODED_RE.finditer(plain))
    if not matches:
        return None, [], []
    rest = plain[matches[-1].end():].strip()
    location = ""
    separator = LOCATION_RE.search(rest)
    if separator:
        kinds_text = rest[:separator.start()].strip()
        location = rest[separator.end():].strip()
    else:
        kinds_text = rest
    kinds = [kind for kind in KIND_SEPARATOR_RE.split(kinds_text) if kind.strip()]
    # "issue #12" already says where the follow-up lives.
    if kinds and not location and all(ISSUE_KIND_RE.match(kind) for kind in kinds):
        location = ", ".join(kind.strip() for kind in kinds)
    if not kinds or not location:
        return "invalid", [], []
    for kind in kinds:
        if KIND_RE.match(kind) or ISSUE_KIND_RE.match(kind):
            continue
        return "invalid", [], []
    return "lesson", [kind.strip().lower() for kind in kinds], location


def parse_time(value):
    """GitHub createdAt -> epoch seconds; naive times are taken as UTC."""
    if not value:
        return None
    text = value.strip()
    if text[-1:] in ("Z", "z"):
        text = text[:-1] + "+00:00"
    try:
        moment = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=datetime.timezone.utc)
    return moment.timestamp()


comments = data.get("comments") or []
found = set()
unattributed = set()
first_seen = {}
latest_stage_body = {}
latest_stage_time = {}
for comment in comments:
    body = (comment.get("body") or "").lstrip("\r\n")
    if not body:
        continue
    first_line = body.splitlines()[0]
    match = HEADER_RE.match(first_line)
    if not match:
        continue
    stage = match.group(1)
    if CONTRIBUTOR_RE.search(body):
        found.add(stage)
        when = parse_time(comment.get("createdAt"))
        if when is not None and (stage not in first_seen or when < first_seen[stage]):
            first_seen[stage] = when
        if (
            stage not in latest_stage_body
            or when is None
            or latest_stage_time.get(stage) is None
            or when >= latest_stage_time[stage]
        ):
            latest_stage_body[stage] = body
            if when is not None:
                latest_stage_time[stage] = when
    else:
        unattributed.add(stage)

missing = [f"## [{s}]" for s in STAGES if s not in found]
if missing:
    print(
        "ERROR: GitHub Issue #%s ('%s') is missing required attributed lifecycle comments: %s"
        % (data.get("number"), data.get("title"), ", ".join(missing)),
        file=sys.stderr,
    )
    missing_attr = [f"## [{s}]" for s in STAGES if s in unattributed and s not in found]
    if missing_attr:
        print(
            "ERROR: stage comment(s) found without a '_Contributor: ..._' line: %s"
            % ", ".join(missing_attr),
            file=sys.stderr,
        )
    print(
        "Post each stage as its own comment with ./scripts/gh-issue-workflow.sh comment.",
        file=sys.stderr,
    )
    if "## [LESSONS]" in missing:
        print(
            "Record this issue's lessons with './scripts/gh-issue-workflow.sh comment %s lessons \"<body>\"'"
            % issue_num,
            file=sys.stderr,
        )
    sys.exit(1)

# Order: each stage's first comment must not come before the previous
# stage's first comment, and the plan must exist before any commit that
# refers to the issue (issue-first means plan-first).
order_errors = []
# Stage times all come from GitHub's clock, so no skew allowance here. Each
# stage is compared with the latest earlier stage that has a time, which keeps
# the check transitive when a timestamp is missing.
latest = None
for stage in STAGES:
    if stage not in first_seen:
        continue
    if latest is not None and first_seen[stage] < first_seen[latest]:
        order_errors.append("## [%s] was posted before ## [%s]" % (stage, latest))
    if latest is None or first_seen[stage] >= first_seen[latest]:
        latest = stage
if first_commit and "PLAN" in first_seen:
    commit_time = int(first_commit[0])
    if commit_time + CLOCK_SKEW_S < first_seen["PLAN"]:
        order_errors.append(
            "commit %s refers to #%s but was authored %s, before the ## [PLAN] comment (%s)"
            % (
                first_commit[1] if len(first_commit) > 1 else "?",
                issue_num,
                datetime.datetime.fromtimestamp(commit_time, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC"),
                datetime.datetime.fromtimestamp(first_seen["PLAN"], datetime.timezone.utc).strftime("%Y-%m-%d %H:%M UTC"),
            )
        )
if order_errors:
    print(
        "ERROR: GitHub Issue #%s lifecycle is out of order: %s"
        % (data.get("number"), "; ".join(order_errors)),
        file=sys.stderr,
    )
    print(
        "Post the [PLAN] before implementing, and each stage after the one before it.",
        file=sys.stderr,
    )
    sys.exit(1)

# A coordinator model may implement only when its [IMPLEMENTATION] stage says
# why. The worker skills own the rule; this is its deterministic half.
if COORDINATOR_MODELS:
    offenders = []
    for comment in comments:
        body = (comment.get("body") or "").lstrip("\r\n")
        if not body:
            continue
        match = HEADER_RE.match(body.splitlines()[0])
        if not match or match.group(1) != "IMPLEMENTATION":
            continue
        if COORDINATOR_REASON_RE.search(body):
            continue
        contributor = CONTRIBUTOR_RE.search(body)
        if not contributor:
            continue
        model_match = CONTRIBUTOR_MODEL_RE.search(contributor.group(0))
        if not model_match:
            continue
        model = model_match.group(1)
        if any(
            fnmatch.fnmatchcase(model.lower(), pattern.lower())
            for pattern in COORDINATOR_MODELS
        ):
            offenders.append(model)
    if offenders:
        print(
            "ERROR: GitHub Issue #%s has an [IMPLEMENTATION] stage from a coordinator "
            "model (%s) without a 'Coordinator-implemented: <reason>' line."
            % (data.get("number"), ", ".join(sorted(set(offenders)))),
            file=sys.stderr,
        )
        print(COORDINATOR_HELP, file=sys.stderr)
        sys.exit(1)

# A [REVIEW] gates closing: its latest comment must approve with zero Important
# findings, from a model that did not implement the issue. Either side being
# human exempts the non-author model check, but the verdict and tally stay
# required.
VERDICT_LINE_RE = re.compile(
    r"^\s*Verdict\s*:\s*(APPROVED|CHANGES REQUESTED)\s*$", re.IGNORECASE
)
TALLY_LINE_RE = re.compile(
    r"^\s*Important\s*:\s*(\d+)\s*(?:\u00b7|\||,|;)\s*Nits\s*:\s*(\d+)\s*$",
    re.IGNORECASE,
)


def parse_review_body(body):
    verdict = None
    tally = None
    for line in body.replace("\r\n", "\n").splitlines():
        plain = MARKDOWN_RE.sub("", line)
        match = VERDICT_LINE_RE.match(plain)
        if match:
            verdict = match.group(1).upper()
        count = TALLY_LINE_RE.match(plain)
        if count:
            tally = (int(count.group(1)), int(count.group(2)))
    return verdict, tally


def contributor_human_and_model(body):
    match = CONTRIBUTOR_RE.search(body)
    if not match:
        return False, None
    line = match.group(0)
    plain = MARKDOWN_RE.sub("", line)
    if re.search(r"(?i)Contributor:\s*human\b", plain):
        return True, None
    model_match = CONTRIBUTOR_MODEL_RE.search(line)
    return False, normalise_model(model_match.group(1) if model_match else None)


REVIEW_HELP = (
    "Post a fresh [REVIEW] comment from a non-author model with a line "
    "'Verdict: APPROVED' or 'Verdict: CHANGES REQUESTED'\n"
    "and a tally line 'Important: <n> \u00b7 Nits: <m>' (see "
    "docs/review-rubric.md):\n"
    "  ./scripts/gh-issue-workflow.sh comment <issue-number> review "
    "\"<body>\" --agent <slug> --model <model>"
)

review_body = latest_stage_body.get("REVIEW")
if review_body is not None:
    verdict, tally = parse_review_body(review_body)
    review_error = None
    if verdict is None:
        review_error = (
            "its latest [REVIEW] has no line 'Verdict: APPROVED' or "
            "'Verdict: CHANGES REQUESTED'"
        )
    elif tally is None:
        review_error = (
            "its latest [REVIEW] has no tally line 'Important: <n> \u00b7 "
            "Nits: <m>'"
        )
    elif verdict != "APPROVED":
        review_error = "its latest [REVIEW] is 'Verdict: CHANGES REQUESTED'"
    elif tally[0] != 0:
        review_error = (
            "its latest [REVIEW] reports Important: %d; resolve every "
            "Important finding and post a fresh [REVIEW] with Important: 0"
            % tally[0]
        )
    if review_error is None:
        impl_human, impl_model = contributor_human_and_model(
            latest_stage_body.get("IMPLEMENTATION", "")
        )
        review_human, review_model = contributor_human_and_model(review_body)
        if not impl_human and not review_human:
            if impl_model is None:
                review_error = (
                    "the latest [IMPLEMENTATION] contributor line has no "
                    "parseable model; expected '_Contributor: <agent> "
                    "(<model>)_'"
                )
            elif review_model is None:
                review_error = (
                    "the latest [REVIEW] contributor line has no parseable "
                    "model; expected '_Contributor: <agent> (<model>)_'"
                )
            elif impl_model == review_model:
                review_error = (
                    "its latest [REVIEW] comes from the same model as the latest "
                    "[IMPLEMENTATION] (%s); a review must come from a non-author"
                    % review_model
                )
    if review_error is not None:
        print(
            "ERROR: GitHub Issue #%s cannot close: %s."
            % (data.get("number"), review_error),
            file=sys.stderr,
        )
        print(REVIEW_HELP, file=sys.stderr)
        sys.exit(1)

# Lessons must be encoded as guardrails before the issue can close.
if LESSONS_REQUIRED:
    latest_body = ""
    latest_time = None
    for comment in comments:
        body = (comment.get("body") or "").lstrip("\r\n")
        if not body:
            continue
        match = HEADER_RE.match(body.splitlines()[0])
        if not match or match.group(1) != "LESSONS":
            continue
        # Only an attributed comment is the stage; a stray pasted heading is not.
        if not CONTRIBUTOR_RE.search(body):
            continue
        when = parse_time(comment.get("createdAt"))
        if latest_time is None or when is None or when >= latest_time:
            latest_body = body
            if when is not None:
                latest_time = when

    lessons = []
    invalid_lines = []
    no_new_reason = False
    no_new_bare = False
    for line in latest_body.splitlines():
        if NO_NEW_RE.match(line):
            no_new_reason = True
            no_new_bare = True
            continue
        if NO_NEW_BARE_RE.match(line):
            no_new_bare = True
            continue
        kind, kinds, _location = classify_lesson(line)
        if kind == "lesson":
            lessons.append((line, kinds))
        elif kind == "invalid":
            invalid_lines.append(line)

    if invalid_lines:
        print(
            "ERROR: GitHub Issue #%s has [LESSONS] line(s) without a usable guard:"
            % data.get("number"),
            file=sys.stderr,
        )
        for line in invalid_lines:
            print("  %s" % line.strip(), file=sys.stderr)
        print(LESSON_HELP, file=sys.stderr)
        sys.exit(1)

    if not lessons and not no_new_reason:
        if no_new_bare:
            print(
                "ERROR: GitHub Issue #%s has a [LESSONS] 'No new lessons:' line without a reason."
                % data.get("number"),
                file=sys.stderr,
            )
        else:
            print(
                "ERROR: GitHub Issue #%s has no encoded lesson in [LESSONS] and no "
                "'No new lessons: <reason>' line." % data.get("number"),
                file=sys.stderr,
            )
        print(LESSON_HELP, file=sys.stderr)
        sys.exit(1)

    memory_only = [
        line
        for line, kinds in lessons
        if set(kinds) == {"memory"}
    ]
    if memory_only:
        print(
            "ERROR: GitHub Issue #%s encodes a lesson only in private memory. A "
            "harness's memory is invisible to other agents; also encode it in the "
            "repository (script/test/lint/hook/ci/skill/docs)." % data.get("number"),
            file=sys.stderr,
        )
        for line in memory_only:
            print("  %s" % line.strip(), file=sys.stderr)
        print(LESSON_HELP, file=sys.stderr)
        sys.exit(1)

    docs_only = [
        line
        for line, kinds in lessons
        # Same markdown tolerance as the kinds: "**Why not further left**: x".
        if set(kinds) <= {"docs", "memory"} and not WHY_RE.search(MARKDOWN_RE.sub("", line))
    ]
    if docs_only:
        print(
            "ERROR: GitHub Issue #%s encodes a lesson only in docs/memory without "
            "'why not further left: <reason>':" % data.get("number"),
            file=sys.stderr,
        )
        for line in docs_only:
            print("  %s" % line.strip(), file=sys.stderr)
        print(
            "Encode each lesson as far left as it will go: script/test/lint/hook/ci first,\n"
            "then skill, then docs/memory. Say why a docs-only guard cannot move left.\n"
            "  %s" % LESSON_EXAMPLE,
            file=sys.stderr,
        )
        sys.exit(1)

print(
    "Verified GitHub Issue #%s: all %d attributed lifecycle stages (%s) are documented, in order."
    % (data.get("number"), len(STAGES), ", ".join("[%s]" % stage for stage in STAGES))
)
PY
    ;;

  stats)
    STATS_LIMIT=50
    STATS_JSON=0
    STATS_REPO=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --limit)
          if [[ -z "${2:-}" ]]; then
            echo "ERROR: --limit requires a positive integer." >&2
            exit 1
          fi
          STATS_LIMIT="$2"
          shift 2
          ;;
        --limit=*)
          STATS_LIMIT="${1#*=}"
          shift
          ;;
        --repo)
          if [[ -z "${2:-}" ]]; then
            echo "ERROR: --repo requires <owner/name>." >&2
            exit 1
          fi
          STATS_REPO="$2"
          shift 2
          ;;
        --repo=*)
          STATS_REPO="${1#*=}"
          if [[ -z "$STATS_REPO" ]]; then
            echo "ERROR: --repo requires <owner/name>." >&2
            exit 1
          fi
          shift
          ;;
        --json)
          STATS_JSON=1
          shift
          ;;
        *)
          echo "ERROR: Unexpected argument '$1'. Use: stats [--repo <owner/name>] [--limit <n>] [--json]." >&2
          exit 1
          ;;
      esac
    done
    if ! [[ "$STATS_LIMIT" =~ ^[0-9]+$ ]] || [[ "$STATS_LIMIT" -lt 1 ]]; then
      echo "ERROR: --limit must be a positive integer (got: $STATS_LIMIT)." >&2
      exit 1
    fi
    STATS_REPO_ARGS=()
    if [[ -n "$STATS_REPO" ]]; then
      if ! [[ "$STATS_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
        echo "ERROR: --repo must be <owner/name> (got: $STATS_REPO)." >&2
        exit 1
      fi
      STATS_REPO_ARGS=(-R "$STATS_REPO")
    fi
    STATS_TMP="$(mktemp)"
    # Bash 3.2 with `set -u` rejects an empty "${array[@]}".
    if ! gh issue list ${STATS_REPO_ARGS[@]+"${STATS_REPO_ARGS[@]}"} --state closed --limit "$STATS_LIMIT" \
      --json number,title,url,closedAt,comments > "$STATS_TMP"; then
      rm -f "$STATS_TMP"
      echo "ERROR: Cannot list closed issues from gh." >&2
      exit 1
    fi
    stats_status=0
    python3 - "$STATS_TMP" "$STATS_JSON" "$MODEL_NORMALISER_PY" <<'PY' || stats_status=$?
import datetime
import json
import re
import statistics
import sys

exec(sys.argv[3])
with open(sys.argv[1], "r", encoding="utf-8") as handle:
    raw = handle.read()
as_json = sys.argv[2] == "1"

HEADER_RE = re.compile(
    r"^## \[(PLAN|IMPLEMENTATION|TESTING|REVIEW|LESSONS)\][ \t]*$"
)
CONTRIBUTOR_RE = re.compile(r"(?m)^_Contributor:[ \t]+.+_[ \t]*$")
CONTRIBUTOR_MODEL_RE = re.compile(r"\(`?([^`,)\s]+)`?")
MARKDOWN_RE = re.compile(r"[*_`]+")
ENCODED_RE = re.compile(r"\bEncoded:[ \t]*", re.IGNORECASE)
KIND_RE = re.compile(
    r"^[ \t]*(?:script|test|lint|hook|ci|skill|docs|memory)[ \t]*$",
    re.IGNORECASE,
)
ISSUE_KIND_RE = re.compile(r"^[ \t]*issue[ \t]*#[0-9]+[ \t]*$", re.IGNORECASE)
KIND_SEPARATOR_RE = re.compile(r"\s*,\s*|\s+and\s+", re.IGNORECASE)
LOCATION_RE = re.compile(r"\s*(?:\u2014|\u2013|\s-\s|:)\s*")
LIST_ITEM_RE = re.compile(r"^[ \t]*[-*][ \t]+")
NO_NEW_RE = re.compile(
    r"^[ \t]*(?:[-*][ \t]+)?No new lessons:", re.IGNORECASE
)
VERDICT_LINE_RE = re.compile(
    r"^\s*Verdict\s*:\s*(APPROVED|CHANGES REQUESTED)\s*$", re.IGNORECASE
)
SHIFT_LEFT = frozenset({"script", "test", "lint", "hook", "ci"})
EFFORT_RE = re.compile(r"(?i)\beffort:[ \t]*`?([A-Za-z]+)`?")
EFFORT_SUFFIX_RE = re.compile(r"-(low|medium|high|xhigh)$")
CHORE_RE = re.compile(
    r"(?i)(\b(upgrade|migrat\w*)\b.*\bagent-workflow-kit\b|\bkit (upgrade|rollout)\b)"
)
SELF_REVIEW_RE = re.compile(r"(?i)\bself[- ]review")
# "Round N" in any case, or a capitalised "Pass N" (older reviews).
ROUND_RE = re.compile(r"\b(?:(?i:round)|Pass)\s+(\d+)\b")
ROUND_VERDICT_RE = re.compile(r"\b(APPROVED|CHANGES[ _]REQUESTED)\b")
# A single [REVIEW] that summarises earlier rounds in prose, with no
# "Round 1" marker, cannot say what the first review decided.
LATER_ROUND_RE = re.compile(
    r"(?i)\bre-?review|\b(?:first|earlier|previous) review\b|\bround[- ]1\b"
    r"|\bafter (?:one|two|three|\d+) (?:rounds?|change requests?)\b"
)


def parse_time(value):
    if not value:
        return None
    text = str(value).strip()
    if text[-1:] in ("Z", "z"):
        text = text[:-1] + "+00:00"
    try:
        moment = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=datetime.timezone.utc)
    return moment.timestamp()


def classify_lesson(line):
    if not LIST_ITEM_RE.match(line):
        return None, [], []
    plain = MARKDOWN_RE.sub("", LIST_ITEM_RE.sub("", line, count=1))
    matches = list(ENCODED_RE.finditer(plain))
    if not matches:
        return None, [], []
    rest = plain[matches[-1].end():].strip()
    location = ""
    separator = LOCATION_RE.search(rest)
    if separator:
        kinds_text = rest[:separator.start()].strip()
        location = rest[separator.end():].strip()
    else:
        kinds_text = rest
    kinds = [kind for kind in KIND_SEPARATOR_RE.split(kinds_text) if kind.strip()]
    if kinds and not location and all(ISSUE_KIND_RE.match(kind) for kind in kinds):
        location = ", ".join(kind.strip() for kind in kinds)
    if not kinds or not location:
        return "invalid", [], []
    for kind in kinds:
        if KIND_RE.match(kind) or ISSUE_KIND_RE.match(kind):
            continue
        return "invalid", [], []
    return "lesson", [kind.strip().lower() for kind in kinds], location


def contributor_model(body):
    match = CONTRIBUTOR_RE.search(body)
    if not match:
        return None
    line = match.group(0)
    plain = MARKDOWN_RE.sub("", line)
    if re.search(r"(?i)Contributor:\s*human\b", plain):
        return None
    model_match = CONTRIBUTOR_MODEL_RE.search(line)
    return normalise_model(model_match.group(1) if model_match else None)


def contributor_effort(body):
    # Lowercased effort from the contributor line: "effort: `high`", else a
    # trailing -low/-medium/-high/-xhigh on the raw model id. Human: None.
    match = CONTRIBUTOR_RE.search(body)
    if not match:
        return None
    line = match.group(0)
    plain = MARKDOWN_RE.sub("", line)
    if re.search(r"(?i)Contributor:\s*human\b", plain):
        return None
    effort_match = EFFORT_RE.search(line)
    if effort_match:
        return effort_match.group(1).lower()
    model_match = CONTRIBUTOR_MODEL_RE.search(line)
    if model_match:
        suffix = EFFORT_SUFFIX_RE.search(model_match.group(1).lower())
        if suffix:
            return suffix.group(1)
    return None


def round_one_verdict(body):
    # The verdict between a "Round 1" marker and the next "Round N" marker
    # (or the end of the body). None when there is no marker or no verdict.
    markers = list(ROUND_RE.finditer(body))
    for position, marker in enumerate(markers):
        if int(marker.group(1)) != 1:
            continue
        if position + 1 < len(markers):
            end = markers[position + 1].start()
        else:
            end = len(body)
        verdict = ROUND_VERDICT_RE.search(body, marker.end(), end)
        return verdict.group(1).replace("_", " ") if verdict else None
    return None


def latest_entry(entries):
    if not entries:
        return None
    timed = [entry for entry in entries if entry["ts"] is not None]
    if timed:
        return max(timed, key=lambda entry: (entry["ts"], entry["index"]))
    return entries[-1]


def earliest_entry(entries):
    if not entries:
        return None
    timed = [entry for entry in entries if entry["ts"] is not None]
    if timed:
        return min(timed, key=lambda entry: (entry["ts"], entry["index"]))
    return entries[0]


def fmt_duration(seconds):
    if seconds is None:
        return "?"
    hours = seconds / 3600.0
    if hours >= 24:
        return "%.1fd" % (hours / 24.0)
    if hours >= 1:
        return "%.1fh" % hours
    return "%.1fm" % (seconds / 60.0)


def fmt_rate(approved, reviewed):
    if not reviewed:
        return "n/a"
    return "%d%% (%d/%d)" % (round(100.0 * approved / reviewed), approved, reviewed)


def fmt_share(count, total):
    if not total:
        return "n/a"
    return "%d%% (%d/%d lesson lines)" % (
        round(100.0 * count / total),
        count,
        total,
    )


try:
    data = json.loads(raw)
except ValueError:
    print("ERROR: gh issue list returned output that is not JSON.", file=sys.stderr)
    sys.exit(1)
if not isinstance(data, list):
    print(
        "ERROR: gh issue list returned output that is not a JSON list.",
        file=sys.stderr,
    )
    sys.exit(1)

rows = []
for issue in data:
    if not isinstance(issue, dict):
        print(
            "ERROR: gh issue list returned an invalid issue entry.",
            file=sys.stderr,
        )
        sys.exit(1)
    entries = []
    comments = issue.get("comments")
    if not isinstance(comments, list):
        comments = []
    for index, comment in enumerate(comments):
        if not isinstance(comment, dict):
            continue
        body = (comment.get("body") or "").lstrip("\r\n")
        if not body:
            continue
        match = HEADER_RE.match(body.splitlines()[0])
        if not match:
            continue
        if not CONTRIBUTOR_RE.search(body):
            continue
        entries.append(
            {
                "stage": match.group(1),
                "body": body,
                "ts": parse_time(comment.get("createdAt")),
                "index": index,
            }
        )
    plan_entries = [entry for entry in entries if entry["stage"] == "PLAN"]
    if not plan_entries:
        continue
    plan_times = [entry["ts"] for entry in plan_entries if entry["ts"] is not None]
    first_plan = min(plan_times) if plan_times else None
    closed_ts = parse_time(issue.get("closedAt"))
    lead_seconds = None
    if first_plan is not None and closed_ts is not None and closed_ts >= first_plan:
        lead_seconds = int(round(closed_ts - first_plan))

    review_entries = [entry for entry in entries if entry["stage"] == "REVIEW"]
    review_rounds = len(review_entries)
    first_pass = None
    first_review = earliest_entry(review_entries)
    if first_review is not None:
        first_body = first_review["body"]
        verdict = None
        for line in first_body.replace("\r\n", "\n").splitlines():
            match = VERDICT_LINE_RE.match(MARKDOWN_RE.sub("", line))
            if match:
                verdict = match.group(1).upper()
        if verdict is not None:
            first_pass = verdict == "APPROVED"
        else:
            upper = first_body.upper()
            first_pass = "APPROVED" in upper and "CHANGES REQUESTED" not in upper

    impl_entry = latest_entry(
        [entry for entry in entries if entry["stage"] == "IMPLEMENTATION"]
    )
    implementer_model = contributor_model(impl_entry["body"]) if impl_entry else None
    implementer_effort = contributor_effort(impl_entry["body"]) if impl_entry else None
    reviewer_model = contributor_model(first_review["body"]) if first_review else None
    self_review = (
        implementer_model is not None and reviewer_model == implementer_model
    ) or any(SELF_REVIEW_RE.search(entry["body"]) for entry in review_entries)
    chore = bool(CHORE_RE.search(issue.get("title") or ""))
    round_numbers = [
        int(number)
        for entry in review_entries
        for number in ROUND_RE.findall(entry["body"])
    ]
    rounds_from_text = max(round_numbers) if round_numbers else None
    round1_verdict = (
        round_one_verdict(first_review["body"]) if first_review else None
    )
    # Unclear: no Round 1 verdict, and either no verdict at all or prose about
    # later rounds. stats keeps first_pass_approved as before; consumers that
    # must not guess skip these rows.
    review_unclear = False
    if first_review is not None and round1_verdict is None:
        first_upper = first_review["body"].upper()
        no_verdict = verdict is None and not ROUND_VERDICT_RE.search(first_upper)
        review_unclear = bool(no_verdict or LATER_ROUND_RE.search(first_review["body"]))

    lesson_entry = latest_entry(
        [entry for entry in entries if entry["stage"] == "LESSONS"]
    )
    lesson_kinds = []
    lesson_lines = []
    no_new_lessons = False
    if lesson_entry is not None:
        for line in lesson_entry["body"].splitlines():
            if NO_NEW_RE.match(line):
                no_new_lessons = True
            kind, kinds, _location = classify_lesson(line)
            if kind == "lesson":
                normalised = [
                    "issue" if ISSUE_KIND_RE.match(value) else value
                    for value in kinds
                ]
                lesson_lines.append(normalised)
                for value in normalised:
                    if value not in lesson_kinds:
                        lesson_kinds.append(value)
    lesson_kinds.sort()

    rows.append(
        {
            "number": issue.get("number"),
            "title": issue.get("title") or "",
            "lead_time_seconds": lead_seconds,
            "review_rounds": review_rounds,
            "first_pass_approved": first_pass,
            "implementer_model": implementer_model,
            "implementer_effort": implementer_effort,
            "reviewer_model": reviewer_model,
            "self_review": self_review,
            "chore": chore,
            "rounds_from_text": rounds_from_text,
            "round1_verdict": round1_verdict,
            "review_unclear": review_unclear,
            "lesson_kinds": lesson_kinds,
            "no_new_lessons": no_new_lessons,
            "_lesson_lines": lesson_lines,
        }
    )

lead_values = [
    row["lead_time_seconds"]
    for row in rows
    if row["lead_time_seconds"] is not None
]
median_lead = statistics.median(lead_values) if lead_values else None
reviewed = [row for row in rows if row["first_pass_approved"] is not None]
approved = [row for row in reviewed if row["first_pass_approved"]]
by_model = {}
for row in reviewed:
    model = row["implementer_model"] or "unknown"
    bucket = by_model.setdefault(model, {"approved": 0, "reviewed": 0})
    bucket["reviewed"] += 1
    if row["first_pass_approved"]:
        bucket["approved"] += 1
lesson_kind_tags = {}
categories = {
    "shift_left": 0,
    "skill": 0,
    "docs_memory": 0,
    "issue": 0,
    "other": 0,
}
total_lesson_lines = 0
for row in rows:
    for kinds in row["_lesson_lines"]:
        total_lesson_lines += 1
        kind_set = set(kinds)
        for kind in kinds:
            lesson_kind_tags[kind] = lesson_kind_tags.get(kind, 0) + 1
        if kind_set & SHIFT_LEFT:
            categories["shift_left"] += 1
        elif "skill" in kind_set:
            categories["skill"] += 1
        elif kind_set & {"docs", "memory"}:
            categories["docs_memory"] += 1
        elif "issue" in kind_set:
            categories["issue"] += 1
        else:
            categories["other"] += 1


def share(count):
    if not total_lesson_lines:
        return None
    return count / float(total_lesson_lines)


summary = {
    "issues": len(rows),
    "median_lead_time_seconds": median_lead,
    "median_lead_time": fmt_duration(median_lead),
    "first_pass_approval": {
        "approved": len(approved),
        "reviewed": len(reviewed),
        "rate": (len(approved) / float(len(reviewed))) if reviewed else None,
    },
    "first_pass_by_implementer": {
        model: {
            "approved": bucket["approved"],
            "reviewed": bucket["reviewed"],
            "rate": bucket["approved"] / float(bucket["reviewed"]),
        }
        for model, bucket in sorted(by_model.items())
    },
    "lesson_lines": total_lesson_lines,
    "lesson_kind_tags": dict(sorted(lesson_kind_tags.items())),
    "lesson_categories": categories,
    "shift_left_share": share(categories["shift_left"]),
    "skill_share": share(categories["skill"]),
    "docs_memory_share": share(categories["docs_memory"]),
    "issue_share": share(categories["issue"]),
    "other_share": share(categories["other"]),
    "no_new_lessons": sum(1 for row in rows if row["no_new_lessons"]),
}

for row in rows:
    row["lead_time"] = fmt_duration(row["lead_time_seconds"])
    del row["_lesson_lines"]

if as_json:
    json.dump({"issues": rows, "summary": summary}, sys.stdout, indent=2)
    sys.stdout.write("\n")
    sys.exit(0)

print(
    "%-6s %-10s %-7s %-12s %-24s %s"
    % ("Issue", "Lead time", "Rounds", "First pass", "Implementer", "Lessons")
)
for row in rows:
    first_pass_text = (
        "n/a"
        if row["first_pass_approved"] is None
        else ("yes" if row["first_pass_approved"] else "no")
    )
    print(
        "%-6s %-10s %-7d %-12s %-24s %s"
        % (
            "#%s" % row["number"],
            row["lead_time"],
            row["review_rounds"],
            first_pass_text,
            row["implementer_model"] or "unknown",
            ", ".join(row["lesson_kinds"]) or "-",
        )
    )
print("")
print("Issues: %d" % summary["issues"])
print("Median lead time: %s" % summary["median_lead_time"])
print(
    "First-pass approval: %s"
    % fmt_rate(
        summary["first_pass_approval"]["approved"],
        summary["first_pass_approval"]["reviewed"],
    )
)
if summary["first_pass_by_implementer"]:
    print("First-pass by implementer:")
    for model, bucket in summary["first_pass_by_implementer"].items():
        print(
            "  %s: %s"
            % (model, fmt_rate(bucket["approved"], bucket["reviewed"]))
        )
if summary["lesson_kind_tags"]:
    print(
        "Lesson kind tags: %s"
        % ", ".join(
            "%s=%d" % (kind, count)
            for kind, count in summary["lesson_kind_tags"].items()
        )
    )
else:
    print("Lesson kind tags: -")
print("Shift-left share: %s" % fmt_share(categories["shift_left"], total_lesson_lines))
print("Skill share: %s" % fmt_share(categories["skill"], total_lesson_lines))
print(
    "Docs/memory share: %s"
    % fmt_share(categories["docs_memory"], total_lesson_lines)
)
print("Issue share: %s" % fmt_share(categories["issue"], total_lesson_lines))
print("Other share: %s" % fmt_share(categories["other"], total_lesson_lines))
print("No new lessons: %d" % summary["no_new_lessons"])
PY
    rm -f "$STATS_TMP"
    exit "$stats_status"
    ;;

  close)
    ISSUE_NUM="${1:-}"
    if [[ -z "$ISSUE_NUM" ]]; then
      usage
    fi
    if ! [[ "$ISSUE_NUM" =~ ^[0-9]+$ ]]; then
      echo "ERROR: Invalid issue number '$ISSUE_NUM' (expected digits only)." >&2
      exit 1
    fi
    if ! "$0" verify "$ISSUE_NUM"; then
      echo "ERROR: Refusing to close issue #$ISSUE_NUM: verification failed (every attributed stage must exist in order, including [LESSONS] unless LESSONS_REQUIRED=\"false\")." >&2
      exit 1
    fi
    gh issue close "$ISSUE_NUM"
    ;;

  *)
    usage
    ;;
esac
