#!/usr/bin/env bash
# scripts/test-workflow.sh — offline, deterministic tests for the agent workflow.
#
# Covers scripts/agent-commit.sh, .githooks/commit-msg, scripts/check-title.sh
# and scripts/gh-issue-workflow.sh. Every test runs in a throwaway directory
# under $TMPDIR with a stub `gh` first in PATH, so the suite makes zero network
# calls and never touches the real repository or the real GitHub API.
#
# The suite exercises both UI-evidence modes: the repository's own setting (off
# by default) and a UI path regex passed through the AWK_* environment overrides.
#
# Run it with: ./scripts/test-workflow.sh

set -u

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
AGENT_COMMIT="$REPO_ROOT/scripts/agent-commit.sh"
CHECK_TITLE="$REPO_ROOT/scripts/check-title.sh"
ISSUE_WORKFLOW="$REPO_ROOT/scripts/gh-issue-workflow.sh"
HOOK="$REPO_ROOT/.githooks/commit-msg"
CONF_FILE="$REPO_ROOT/.agent-workflow.conf"

conf_get() {
  _conf_key=$1
  _conf_default=${2:-}
  if [ ! -f "$CONF_FILE" ]; then
    printf '%s' "$_conf_default"
    return 0
  fi
  if ! grep -Eq "^[[:space:]]*${_conf_key}[[:space:]]*=" "$CONF_FILE"; then
    printf '%s' "$_conf_default"
    return 0
  fi
  _conf_value=$(sed -n "s/^[[:space:]]*${_conf_key}[[:space:]]*=[[:space:]]*//p" "$CONF_FILE" | tail -n 1)
  case "$_conf_value" in
    \"*\")
      _conf_value=${_conf_value#\"}
      _conf_value=${_conf_value%\"}
      ;;
    \'*\')
      _conf_value=${_conf_value#\'}
      _conf_value=${_conf_value%\'}
      ;;
  esac
  printf '%s' "$_conf_value"
}

OWNER_NAME=$(conf_get OWNER_NAME "Repository Owner")
OWNER_LOGIN=$(conf_get OWNER_LOGIN "")
OWNER_DISPLAY=$(conf_get OWNER_DISPLAY "Deji")
[ -n "$OWNER_DISPLAY" ] || OWNER_DISPLAY="Deji"
STUB_LOGIN="${OWNER_LOGIN:-deji}"
export STUB_LOGIN
STUB_ACCOUNT_ID="4242"
OWNER_EMAIL="${STUB_ACCOUNT_ID}+${STUB_LOGIN}@users.noreply.github.com"
WRONG_LOGIN="not-the-owner"

# Nothing about the ambient shell may decide a result below.
unset AWK_SKIP_ISSUE_REF AWK_SKIP_ATTRIBUTION AWK_REQUIRE_ISSUE_REF 2>/dev/null || true
unset AWK_CO_AUTHOR_NAME AWK_CO_AUTHOR_EMAIL AWK_EXPECTED_OWNER_LOGIN 2>/dev/null || true
unset AWK_UI_EVIDENCE_ENABLED AWK_UI_PATH_REGEX 2>/dev/null || true
unset AWK_UI_EVIDENCE_ROOT AWK_UI_EVIDENCE_PLAN 2>/dev/null || true
unset AWK_AGENT AWK_MODEL AWK_EFFORT 2>/dev/null || true
unset AWK_LESSONS_REQUIRED 2>/dev/null || true
unset AWK_FORBID_COMMIT_HASHES 2>/dev/null || true
unset AWK_COORDINATOR_MODELS 2>/dev/null || true
unset AWK_GH_COMMENT_STATE AWK_GH_ISSUE_LIST_JSON AWK_GH_LABEL_LIST_JSON 2>/dev/null || true
unset AWK_GH_PR_LIST_JSON AWK_GH_FAIL_PR_LIST AWK_GH_FAIL_ISSUE_LIST 2>/dev/null || true
unset AWK_GH_TIMELINE_TSV AWK_GH_REPO_OWNER_JSON 2>/dev/null || true
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL 2>/dev/null || true

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/agent-workflow-test.XXXXXX") || exit 1
trap 'rm -rf "$TMP_ROOT"' EXIT INT TERM HUP

PASS=0
FAIL=0

ok() {
  PASS=$((PASS + 1))
  printf 'ok   %s\n' "$1"
}

no() {
  FAIL=$((FAIL + 1))
  printf 'FAIL %s: %s\n' "$1" "${2:-no detail}" >&2
}

last_error() {
  if [ -s "$TMP_ROOT/last.err" ]; then
    head -c 500 "$TMP_ROOT/last.err" | tr '\n' ' '
  else
    head -c 300 "$TMP_ROOT/last.out" 2>/dev/null | tr '\n' ' '
  fi
}

expect_ok() {
  _name=$1
  shift
  "$@" >"$TMP_ROOT/last.out" 2>"$TMP_ROOT/last.err"
  _status=$?
  if [ "$_status" -eq 0 ]; then
    ok "$_name"
  else
    no "$_name" "expected success, got exit $_status — $(last_error)"
  fi
}

expect_fail() {
  _name=$1
  shift
  "$@" >"$TMP_ROOT/last.out" 2>"$TMP_ROOT/last.err"
  _status=$?
  if [ "$_status" -eq 0 ]; then
    no "$_name" "expected failure, got exit 0"
  else
    ok "$_name"
  fi
}

expect_exit() {
  _want=$1
  _name=$2
  shift 2
  "$@" >"$TMP_ROOT/last.out" 2>"$TMP_ROOT/last.err"
  _status=$?
  if [ "$_status" -eq "$_want" ]; then
    ok "$_name"
  else
    no "$_name" "expected exit $_want, got exit $_status — $(last_error)"
  fi
}

# Run a command inside a fixture repository with Git's ambient environment
# variables removed: this suite itself may run under a hook or a worktree.
run_in() {
  _run_dir=$1
  shift
  (
    unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX
    unset GIT_OBJECT_DIRECTORY GIT_COMMON_DIR GIT_NAMESPACE
    cd "$_run_dir" || exit 1
    "$@"
  )
}

# --- offline gh stub ------------------------------------------------------

STUB_BIN="$TMP_ROOT/bin"
mkdir -p "$STUB_BIN"

cat > "$STUB_BIN/gh" <<'STUB'
#!/bin/sh
if [ -n "${AWK_GH_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$AWK_GH_LOG"
fi
case "$1 $2" in
  "api user")
    if [ -n "${AWK_GH_USER_TSV:-}" ]; then printf '%s\n' "$AWK_GH_USER_TSV"; fi
    ;;
  "api users/"*)
    if [ -n "${AWK_GH_USERS_TSV:-}" ]; then
      printf '%s\n' "$AWK_GH_USERS_TSV"
    elif [ -n "${AWK_GH_USER_TSV:-}" ]; then
      printf '%s\n' "$AWK_GH_USER_TSV"
    fi
    ;;
  "api "*)
    case "$*" in
      *"/timeline"*)
        if [ -n "${AWK_GH_TIMELINE_TSV:-}" ] && [ -f "${AWK_GH_TIMELINE_TSV:-}" ]; then
          cat "$AWK_GH_TIMELINE_TSV"
        fi
        ;;
    esac
    ;;
  "repo view")
    if [ -n "${AWK_GH_REPO_OWNER_JSON:-}" ] && [ -f "${AWK_GH_REPO_OWNER_JSON:-}" ]; then
      cat "$AWK_GH_REPO_OWNER_JSON"
    else
      printf '{"nameWithOwner":"example/repo"}\n'
    fi
    ;;
  "issue view")
    if [ -n "${AWK_GH_FAIL_ISSUE_VIEW:-}" ]; then
      echo "gh: simulated issue view failure" >&2
      exit 1
    fi
    if [ -n "${AWK_GH_ISSUE_JSON:-}" ] && [ -f "${AWK_GH_ISSUE_JSON:-}" ]; then
      cat "$AWK_GH_ISSUE_JSON"
    fi
    ;;
  "issue list")
    if [ -n "${AWK_GH_FAIL_ISSUE_LIST:-}" ]; then
      echo "gh: simulated issue list failure" >&2
      exit 1
    fi
    if [ -n "${AWK_GH_ISSUE_LIST_JSON:-}" ] && [ -f "${AWK_GH_ISSUE_LIST_JSON:-}" ]; then
      cat "$AWK_GH_ISSUE_LIST_JSON"
    else
      printf '[]\n'
    fi
    ;;
  "pr list")
    if [ -n "${AWK_GH_FAIL_PR_LIST:-}" ]; then
      echo "gh: simulated pr list failure" >&2
      exit 1
    fi
    if [ -n "${AWK_GH_PR_LIST_JSON:-}" ] && [ -f "${AWK_GH_PR_LIST_JSON:-}" ]; then
      cat "$AWK_GH_PR_LIST_JSON"
    else
      printf '[]\n'
    fi
    ;;
  "label list")
    if [ -n "${AWK_GH_LABEL_LIST_JSON:-}" ] && [ -f "${AWK_GH_LABEL_LIST_JSON:-}" ]; then
      cat "$AWK_GH_LABEL_LIST_JSON"
    else
      printf '[]\n'
    fi
    ;;
  "issue create")
    printf 'https://github.invalid/example/repo/issues/6\n'
    ;;
  "issue close")
    if [ -n "${AWK_GH_FAIL_ISSUE_CLOSE:-}" ]; then
      echo "gh: simulated HTTP 502 on issue close" >&2
      exit 1
    fi
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/gh"

export PATH="$STUB_BIN:$PATH"
export AWK_GH_LOG="$TMP_ROOT/gh.log"
: > "$AWK_GH_LOG"

# A stub that behaves like a GitHub 502 on `gh issue comment`: the call exits
# non-zero, but the comment was recorded, so the next `gh issue view` shows it.
# A retry that posted again is how avatar-3d #15 ended up with a stage twice.
FAIL_POST_BIN="$TMP_ROOT/bin-fail-post"
mkdir -p "$FAIL_POST_BIN"
cat > "$FAIL_POST_BIN/gh" <<'STUB'
#!/bin/sh
if [ -n "${AWK_GH_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$AWK_GH_LOG"
fi
case "$1 $2" in
  "issue view")
    if [ -n "${AWK_GH_COMMENT_STATE:-}" ] && [ -f "$AWK_GH_COMMENT_STATE" ]; then
      cat "$AWK_GH_COMMENT_STATE"
    else
      printf '{"number":6,"title":"synthetic","state":"OPEN","comments":[]}\n'
    fi
    ;;
  "issue comment")
    if [ -n "${AWK_GH_COMMENT_STATE:-}" ]; then
      python3 -c 'import json,sys; open(sys.argv[1],"w",encoding="utf-8").write(json.dumps({"number":6,"title":"synthetic","state":"OPEN","comments":[{"url":"https://github.invalid/example/repo/issues/6#issuecomment-1","body":sys.argv[2]}]}))' "$AWK_GH_COMMENT_STATE" "$5"
    fi
    echo "gh: simulated HTTP 502" >&2
    exit 1
    ;;
esac
exit 0
STUB
chmod +x "$FAIL_POST_BIN/gh"

# The fixture repos install only the commit-msg hook: a repository's pre-commit
# hook runs its own project gates, which are meaningless (and slow) in a
# throwaway tree.
STUB_HOOKS="$TMP_ROOT/hooks"
mkdir -p "$STUB_HOOKS"
ln -s "$HOOK" "$STUB_HOOKS/commit-msg"

write_fixture_conf() {
  _conf_dir=$1
  _ui_regex=${2:-}
  if [ -n "$_ui_regex" ]; then
    printf 'AWK_KIT_VERSION="1.21.1"\nOWNER_NAME="Fixture Owner"\nOWNER_LOGIN="%s"\nOWNER_DISPLAY="Fixture Owner"\nUI_EVIDENCE_ENABLED="true"\nUI_PATH_REGEX="%s"\nVERIFY_CMD="./scripts/test-workflow.sh"\nMAX_FILE_BYTES="5242880"\nPRE_COMMIT_EXTRA_EXCLUDES=""\nLESSONS_REQUIRED="true"\nCOORDINATOR_MODELS="claude-opus-* gemini-4-neon*"\n' \
      "$STUB_LOGIN" "$_ui_regex" > "$_conf_dir/.agent-workflow.conf"
  else
    printf 'AWK_KIT_VERSION="1.21.1"\nOWNER_NAME="Fixture Owner"\nOWNER_LOGIN="%s"\nOWNER_DISPLAY="Fixture Owner"\nUI_EVIDENCE_ENABLED="false"\nUI_PATH_REGEX=""\nVERIFY_CMD="./scripts/test-workflow.sh"\nMAX_FILE_BYTES="5242880"\nPRE_COMMIT_EXTRA_EXCLUDES=""\nLESSONS_REQUIRED="true"\nCOORDINATOR_MODELS="claude-opus-* gemini-4-neon*"\n' \
      "$STUB_LOGIN" > "$_conf_dir/.agent-workflow.conf"
  fi
}

new_repo() {
  _repo="$TMP_ROOT/repos/$1"
  mkdir -p "$_repo"
  write_fixture_conf "$_repo" "${2:-}"
  run_in "$_repo" git init -q . || return 1
  run_in "$_repo" git config user.name "Fixture Human" || return 1
  run_in "$_repo" git config user.email "human@example.com" || return 1
  run_in "$_repo" git config commit.gpgsign false || return 1
  run_in "$_repo" git config core.hooksPath "$STUB_HOOKS" || return 1
  printf 'seed\n' > "$_repo/seed.txt"
  run_in "$_repo" git add seed.txt .agent-workflow.conf || return 1
  run_in "$_repo" git commit -q -m "seed: fixture repository" -m "Refs #6" || return 1
  printf '%s\n' "$_repo"
}

stage_change() {
  printf 'change %s\n' "$2" > "$1/$2.txt"
  run_in "$1" git add "$2.txt"
}

assert_log_contains() {
  if grep -Fq -e "$2" "$AWK_GH_LOG"; then
    ok "$1"
  else
    no "$1" "gh log does not contain: $2"
  fi
}

assert_log_lacks() {
  if grep -Fq -e "$2" "$AWK_GH_LOG"; then
    no "$1" "gh log unexpectedly contains: $2"
  else
    ok "$1"
  fi
}

# Copy only the kit's own hooks into a fixture. A repository's *.d checks may
# need project files the fixture lacks (deji/agent-skills#118).
copy_kit_hooks() {
  mkdir -p "$1/.githooks"
  cp "$REPO_ROOT/.githooks/commit-msg" "$REPO_ROOT/.githooks/pre-commit" \
    "$REPO_ROOT/.githooks/pre-push" "$1/.githooks/"
}

assert_err_contains() {
  if grep -Fq -e "$2" "$TMP_ROOT/last.err"; then
    ok "$1"
  else
    no "$1" "stderr does not contain: $2"
  fi
}

assert_out_contains() {
  if grep -Fq -e "$2" "$TMP_ROOT/last.out"; then
    ok "$1"
  else
    no "$1" "stdout does not contain: $2"
  fi
}

assert_out_lacks() {
  if grep -Fq -e "$2" "$TMP_ROOT/last.out"; then
    no "$1" "stdout unexpectedly contains: $2"
  else
    ok "$1"
  fi
}

# Write a valid before-shot receipt inside a fixture repository.
write_receipt() {
  _r_repo=$1
  _r_issue=$2
  _r_head=$3
  _r_image=".agent-ui-evidence/${_r_issue}/before.png"
  mkdir -p "$_r_repo/.agent-ui-evidence/${_r_issue}"
  printf 'synthetic-before-bytes\n' > "$_r_repo/$_r_image"
  _r_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$_r_repo/$_r_image")
  printf 'issue=%s\nmode=before-and-after\nhead=%s\nsha256=%s\nalt=Before: old screen\nimage=%s\n' \
    "$_r_issue" "$_r_head" "$_r_sha" "$_r_image" > "$_r_repo/.agent-ui-evidence/${_r_issue}/receipt"
}

PLAN_BODY='### Files
- scripts/example.sh

### Order
1. Edit the script.

### Risks
- Low risk.

### Proof
- ./scripts/test-workflow.sh'
REVIEW_BODY='Verdict: APPROVED
Important: 0 · Nits: 1'

printf '== agent-commit.sh ==\n'

repo_ac=$(new_repo agent-commit '^src/ui/') || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
repo_ac_off=$(new_repo agent-commit-ui-off) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}

expect_fail "agent-commit rejects a missing bot identity" \
  run_in "$repo_ac" "$AGENT_COMMIT" -m "test: no identity"

expect_fail "agent-commit rejects a partial GIT_AUTHOR_* pair" \
  run_in "$repo_ac" env GIT_AUTHOR_NAME="Fixture Bot" \
  "$AGENT_COMMIT" -m "test: partial author"

expect_fail "agent-commit rejects a partial GIT_COMMITTER_* pair" \
  run_in "$repo_ac" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" GIT_COMMITTER_NAME="Fixture Bot" \
  "$AGENT_COMMIT" -m "test: partial committer"

expect_fail "agent-commit rejects an email outside .invalid" \
  run_in "$repo_ac" "$AGENT_COMMIT" --author-name "Fixture Bot" --author-email "fixture@example.com" -m "test: bad domain"

expect_fail "agent-commit rejects a GitHub noreply bot email" \
  run_in "$repo_ac" "$AGENT_COMMIT" --author-name "Fixture Bot" --author-email "4242+fixture@users.noreply.github.com" -m "test: noreply"

expect_fail "agent-commit refuses --no-verify" \
  run_in "$repo_ac" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  AWK_CO_AUTHOR_EMAIL="$OWNER_EMAIL" \
  "$AGENT_COMMIT" -m "test: unsafe flag" --no-verify

expect_fail "agent-commit refuses --amend" \
  run_in "$repo_ac" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  AWK_CO_AUTHOR_EMAIL="$OWNER_EMAIL" \
  "$AGENT_COMMIT" -m "test: unsafe flag" --amend

for bypass_flag in -an -sn --no-veri --amen --auth; do
  expect_fail "agent-commit refuses bypass option $bypass_flag" \
    run_in "$repo_ac" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
    AWK_CO_AUTHOR_EMAIL="$OWNER_EMAIL" \
    "$AGENT_COMMIT" -m "test: bypass" -m "Refs #6" "$bypass_flag"
done

stage_change "$repo_ac" skip-env-bypass
expect_fail "agent-commit refuses an auto-closing keyword even with AWK_SKIP_ISSUE_REF=1" \
  run_in "$repo_ac" env AWK_SKIP_ISSUE_REF=1 \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  AWK_CO_AUTHOR_EMAIL="$OWNER_EMAIL" \
  "$AGENT_COMMIT" -m "test: Fixes #6"

# A staged UI change with no before-shot receipt is refused by the hook while
# UI evidence is enabled for this fixture.
mkdir -p "$repo_ac/src/ui"
printf 'screen\n' > "$repo_ac/src/ui/AgentCommitScreen.kt"
run_in "$repo_ac" git add src/ui
expect_fail "agent-commit refuses a UI commit without a before-shot receipt" \
  run_in "$repo_ac" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  AWK_CO_AUTHOR_EMAIL="$OWNER_EMAIL" \
  "$AGENT_COMMIT" -m "feat: change the screen" -m "Refs #6"

# Ambient UI-evidence overrides cannot switch off a repository's own gate.
expect_fail "agent-commit ignores AWK_UI_EVIDENCE_ENABLED=false and keeps the UI gate" \
  run_in "$repo_ac" env AWK_UI_EVIDENCE_ENABLED=false \
  AWK_UI_PATH_REGEX='.*' \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  AWK_CO_AUTHOR_EMAIL="$OWNER_EMAIL" \
  "$AGENT_COMMIT" -m "feat: change the screen" -m "Refs #6"
run_in "$repo_ac" git reset -q HEAD
rm -rf "$repo_ac/src"

# The same change in a repository that has UI evidence disabled is allowed.
mkdir -p "$repo_ac_off/src/ui"
printf 'screen\n' > "$repo_ac_off/src/ui/AgentCommitScreen.kt"
run_in "$repo_ac_off" git add src/ui
expect_ok "agent-commit allows a UI-like commit when UI evidence is disabled" \
  run_in "$repo_ac_off" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  AWK_CO_AUTHOR_EMAIL="$OWNER_EMAIL" \
  "$AGENT_COMMIT" -m "feat: change the screen" -m "Refs #6"

export AWK_GH_USER_TSV
AWK_GH_USER_TSV=$(printf '%s\t%s' "$STUB_ACCOUNT_ID" "$STUB_LOGIN")

stage_change "$repo_ac" owner-resolution
: > "$AWK_GH_LOG"
expect_ok "agent-commit resolves the owner co-author through gh" \
  run_in "$repo_ac" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  "$AGENT_COMMIT" -m "docs: record the agent workflow" -m "Refs #6"

if [ -n "$OWNER_LOGIN" ]; then
  assert_log_contains "agent-commit calls gh api users/<owner> when AWK_CO_AUTHOR_EMAIL is unset" "api users/$OWNER_LOGIN"
else
  assert_log_contains "agent-commit calls gh api user when AWK_CO_AUTHOR_EMAIL is unset" "api user"
fi

ac_body=$(run_in "$repo_ac" git log -1 --format=%B)
case "$ac_body" in
  *"Co-authored-by: ${OWNER_NAME} <${OWNER_EMAIL}>"*)
    ok "agent-commit appends the owner Co-authored-by trailer"
    ;;
  *)
    no "agent-commit appends the owner Co-authored-by trailer" "body was: $ac_body"
    ;;
esac

ac_ident=$(run_in "$repo_ac" git log -1 --format='%cn <%ce>')
case "$ac_ident" in
  "Fixture Bot <fixture@bots.invalid>")
    ok "agent-commit defaults the committer to the bot identity"
    ;;
  *)
    no "agent-commit defaults the committer to the bot identity" "committer was: $ac_ident"
    ;;
esac

stage_change "$repo_ac" owner-email-env
: > "$AWK_GH_LOG"
expect_ok "agent-commit uses AWK_CO_AUTHOR_EMAIL without calling gh" \
  run_in "$repo_ac" env AWK_CO_AUTHOR_EMAIL="$OWNER_EMAIL" \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  "$AGENT_COMMIT" -m "docs: attribute through the environment" -m "Refs #6"

if [ -s "$AWK_GH_LOG" ]; then
  no "agent-commit skips gh when AWK_CO_AUTHOR_EMAIL is set" "gh log: $(cat "$AWK_GH_LOG")"
else
  ok "agent-commit skips gh when AWK_CO_AUTHOR_EMAIL is set"
fi

stage_change "$repo_ac" wrong-owner
AWK_GH_USER_TSV=$(printf '%s\t%s' "$STUB_ACCOUNT_ID" "$WRONG_LOGIN")
export AWK_GH_USER_TSV
expect_fail "agent-commit refuses a gh login that is not the expected owner" \
  run_in "$repo_ac" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  "$AGENT_COMMIT" -m "docs: wrong owner" -m "Refs #6"
AWK_GH_USER_TSV=$(printf '%s\t%s' "$STUB_ACCOUNT_ID" "$STUB_LOGIN")
export AWK_GH_USER_TSV

# Hermetic machine-account tests for agent-commit.sh using a copied scripts/ and .githooks/.
repo_ac_machine=$(new_repo agent-commit-machine) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
cp -R "$REPO_ROOT/scripts" "$repo_ac_machine/scripts"
copy_kit_hooks "$repo_ac_machine"
run_in "$repo_ac_machine" git config core.hooksPath "$repo_ac_machine/.githooks"
cat > "$repo_ac_machine/.agent-workflow.conf" <<'EOF'
OWNER_NAME="Fixture Owner"
OWNER_LOGIN="fixture-owner"
OWNER_DISPLAY="Fixture"
UI_EVIDENCE_ENABLED="false"
UI_PATH_REGEX=""
AGENT_LOGINS="fixture-bot"
EOF
MAC_COMMIT="$repo_ac_machine/scripts/agent-commit.sh"

# Even when gh api user is the machine account, agent-commit resolves the owner via users/<login>.
stage_change "$repo_ac_machine" machine-gh-login
AWK_GH_USER_TSV=$(printf '9999\tfixture-bot')
AWK_GH_USERS_TSV=$(printf '4242\tfixture-owner')
export AWK_GH_USER_TSV AWK_GH_USERS_TSV
: > "$AWK_GH_LOG"
expect_ok "agent-commit resolves OWNER_LOGIN via gh api users/<login> while gh is logged in as machine account" \
  run_in "$repo_ac_machine" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  "$MAC_COMMIT" -m "feat: machine session commit" -m "Refs #6"
assert_log_contains "agent-commit queries users/fixture-owner" "api users/fixture-owner"
mac_body=$(run_in "$repo_ac_machine" git log -1 --format=%B)
case "$mac_body" in
  *"Co-authored-by: Fixture Owner <4242+fixture-owner@users.noreply.github.com>"*)
    ok "agent-commit attributes human owner even when gh api user is machine account"
    ;;
  *)
    no "agent-commit attributes human owner even when gh api user is machine account" "body was: $mac_body"
    ;;
esac

# Invalid owner login characters are rejected before calling gh.
stage_change "$repo_ac_machine" bad-owner-chars
: > "$AWK_GH_LOG"
expect_fail "agent-commit rejects invalid characters in expected owner login before calling gh" \
  run_in "$repo_ac_machine" env AWK_EXPECTED_OWNER_LOGIN="../evil" \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  "$MAC_COMMIT" -m "feat: bad owner login" -m "Refs #6"
assert_log_lacks "agent-commit does not call gh on invalid owner login" "api users/"

# A valid first line must not carry an invalid second line past the check.
stage_change "$repo_ac_machine" multiline-owner
: > "$AWK_GH_LOG"
expect_fail "agent-commit rejects a multi-line expected owner login" \
  run_in "$repo_ac_machine" env AWK_EXPECTED_OWNER_LOGIN="$(printf 'fixture-owner\n../evil')" \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  "$MAC_COMMIT" -m "feat: multi-line owner login" -m "Refs #6"
assert_log_lacks "agent-commit does not call gh on a multi-line owner login" "api users/"

# Expected login listed in AGENT_LOGINS is refused.
stage_change "$repo_ac_machine" owner-is-machine
expect_fail "agent-commit refuses OWNER_LOGIN listed in AGENT_LOGINS" \
  run_in "$repo_ac_machine" env AWK_EXPECTED_OWNER_LOGIN="FIXTURE-BOT" \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  "$MAC_COMMIT" -m "feat: machine as owner" -m "Refs #6"

# AWK_CO_AUTHOR_EMAIL naming a machine identity is refused.
for bad_coauthor in \
  "fixture-bot@users.noreply.github.com" \
  "1234+fixture-bot@users.noreply.github.com" \
  "1234+FIXTURE-BOT@users.noreply.github.com"; do
  stage_change "$repo_ac_machine" "coauthor-$(printf '%s' "$bad_coauthor" | cksum | awk '{print $1}')"
  expect_fail "agent-commit refuses machine AWK_CO_AUTHOR_EMAIL $bad_coauthor" \
    run_in "$repo_ac_machine" env AWK_CO_AUTHOR_EMAIL="$bad_coauthor" \
    GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
    "$MAC_COMMIT" -m "feat: machine coauthor" -m "Refs #6"
done

# With OWNER_LOGIN unset, gh api user runs and refuses AGENT_LOGINS (exact, case-insensitive) but allows similar logins.
cat > "$repo_ac_machine/.agent-workflow.conf" <<'EOF'
OWNER_NAME="Fixture Owner"
OWNER_LOGIN=""
OWNER_DISPLAY="Fixture"
UI_EVIDENCE_ENABLED="false"
UI_PATH_REGEX=""
AGENT_LOGINS="fixture-bot"
EOF
unset AWK_GH_USERS_TSV
stage_change "$repo_ac_machine" no-owner-machine
AWK_GH_USER_TSV=$(printf '9999\tFIXTURE-BOT')
export AWK_GH_USER_TSV
: > "$AWK_GH_LOG"
expect_fail "agent-commit without OWNER_LOGIN refuses gh api user returning an AGENT_LOGINS login" \
  run_in "$repo_ac_machine" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  "$MAC_COMMIT" -m "feat: no owner machine" -m "Refs #6"
assert_log_contains "agent-commit without OWNER_LOGIN calls gh api user" "api user"

for non_machine_login in notfixture-bot fixture-bot2; do
  stage_change "$repo_ac_machine" "no-owner-$non_machine_login"
  AWK_GH_USER_TSV=$(printf '5555\t%s' "$non_machine_login")
  export AWK_GH_USER_TSV
  expect_ok "agent-commit without OWNER_LOGIN does not substring-match $non_machine_login against fixture-bot" \
    run_in "$repo_ac_machine" env GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
    "$MAC_COMMIT" -m "feat: similar login $non_machine_login" -m "Refs #6"
done
unset AWK_GH_USER_TSV AWK_GH_USERS_TSV
AWK_GH_USER_TSV=$(printf '%s\t%s' "$STUB_ACCOUNT_ID" "$STUB_LOGIN")
export AWK_GH_USER_TSV

printf '\n== .githooks/commit-msg ==\n'

repo_cm=$(new_repo commit-msg) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
repo_cm_ui=$(new_repo commit-msg-ui '^src/ui/') || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}

write_msg() {
  printf '%s\n' "$1" > "$repo_cm/msg.txt"
}

write_msg 'feat: add the workflow

Refs #6'
expect_ok "commit-msg accepts a human commit with Refs #6" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow'
expect_fail "commit-msg requires an issue reference when AWK_REQUIRE_ISSUE_REF=1" \
  run_in "$repo_cm" env AWK_REQUIRE_ISSUE_REF=1 sh "$HOOK" "$repo_cm/msg.txt"

run_in "$repo_cm" git remote add origin 'https://github.invalid/example/repo.git'
expect_fail "commit-msg requires an issue reference when origin exists" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

# The removed legacy prefix must have no effect: setting it cannot skip the
# issue-reference requirement.
legacy_prefix=AQM
write_msg 'feat: add the workflow'
expect_fail "commit-msg ignores the removed legacy skip-issue-ref alias" \
  run_in "$repo_cm" env "${legacy_prefix}_SKIP_ISSUE_REF=1" sh "$HOOK" "$repo_cm/msg.txt"

for keyword in Fixes Closes Resolves; do
  write_msg "feat: add the workflow

$keyword #6"
  expect_fail "commit-msg rejects the $keyword auto-closing keyword" \
    run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"
done

write_msg 'feat: add the workflow

Closes #6'
expect_fail "commit-msg rejects the auto-closing keyword inline with other text" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Fixes octo-org/octo-repo#6'
expect_fail "commit-msg rejects cross-repo OWNER/REPO#N auto-closing keyword" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: keep hash line

Refs #6

# Fixes #6'
expect_fail "commit-msg rejects hash-prefixed auto-closing keyword lines" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: use prefix #6 in test fixture

Refs #6'
expect_ok "commit-msg does not false-positive on prefix #6" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

# Auto-closing keyword forms: glued colon, space before colon, GH-<n>, full GitHub issue URL.
write_msg 'feat: add the workflow

Fixes:#6'
expect_fail "commit-msg rejects glued-colon Fixes:#6" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Closes:octo-org/octo-repo#6'
expect_fail "commit-msg rejects glued-colon cross-repo Closes:octo-org/octo-repo#6" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Fixes : #6'
expect_fail "commit-msg rejects space-before-colon Fixes : #6" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Resolves :#6'
expect_fail "commit-msg rejects space-before-colon Resolves :#6" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Refs #6
Fixes GH-6'
expect_fail "commit-msg rejects GH-<n> form Fixes GH-6" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Refs #6
Closes:gh-42'
expect_fail "commit-msg rejects lowercase glued-colon Closes:gh-42" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Refs #6
Fixes https://github.com/octo-org/octo-repo/issues/6'
expect_fail "commit-msg rejects full GitHub issue URL" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Refs #6
Closes: http://github.com/octo-org/octo-repo/issues/6'
expect_fail "commit-msg rejects http GitHub issue URL with colon" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

# Benign non-matches for auto-closing keyword check.
write_msg 'feat: add the workflow

Refs #6
Refs GH-6
Refs https://github.com/octo-org/octo-repo/issues/6'
expect_ok "commit-msg allows non-closing Refs before issue targets" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Refs #6
Fixes https://example.test/octo-org/octo-repo/issues/6'
expect_ok "commit-msg allows non-GitHub issue URL after Fixes" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Refs #6
Fixes#6'
expect_ok "commit-msg does not false-positive on Fixes#6 without colon or space" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Refs #6
Fixes #6abc
Fixes GH-6abc
Fixes https://github.com/octo-org/octo-repo/issues/6abc'
expect_ok "commit-msg does not false-positive on partial trailing word tokens" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: add the workflow

Refs #6
prefixFixes #6'
expect_ok "commit-msg does not false-positive on leading word character prefixFixes #6" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'Merge branch fixture into main'
run_in "$repo_cm" git rev-parse HEAD > "$repo_cm/.git/MERGE_HEAD"
expect_ok "commit-msg allows a real merge commit without an issue reference" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'Merge branch fixture into main

Fixes #6'
expect_fail "commit-msg still rejects auto-closing keywords on a real merge commit" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"
rm -f "$repo_cm/.git/MERGE_HEAD"

# An empty (or bogus) MERGE_HEAD file is not a real merge: the issue-ref gate
# must still apply.
: > "$repo_cm/.git/MERGE_HEAD"
write_msg 'Merge branch fixture into main'
expect_fail "commit-msg does not treat an empty MERGE_HEAD as a merge commit" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"
rm -f "$repo_cm/.git/MERGE_HEAD"

write_msg 'feat: add the workflow

Fixes #6'
expect_fail "commit-msg still rejects auto-closing keywords even with AWK_SKIP_ISSUE_REF=1" \
  run_in "$repo_cm" env AWK_SKIP_ISSUE_REF=1 sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: bot change

Refs #6'
expect_fail "commit-msg rejects a bot commit without a non-bot Co-authored-by trailer" \
  run_in "$repo_cm" env \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  GIT_COMMITTER_NAME="Fixture Bot" GIT_COMMITTER_EMAIL="fixture@bots.invalid" \
  sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: bot change

Refs #6

Co-authored-by: Fixture Owner'
expect_fail "commit-msg rejects a malformed Co-authored-by trailer missing <email>" \
  run_in "$repo_cm" env \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  GIT_COMMITTER_NAME="Fixture Bot" GIT_COMMITTER_EMAIL="fixture@bots.invalid" \
  sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: bot change

Refs #6

Co-authored-by: Fixture Owner <4242+deji@users.noreply.github.com>'
expect_fail "commit-msg rejects a bot identity outside the .invalid TLD" \
  run_in "$repo_cm" env \
  GIT_AUTHOR_NAME="Fixture Bot [bot]" GIT_AUTHOR_EMAIL="4242+fixture@users.noreply.github.com" \
  GIT_COMMITTER_NAME="Fixture Bot [bot]" GIT_COMMITTER_EMAIL="4242+fixture@users.noreply.github.com" \
  sh "$HOOK" "$repo_cm/msg.txt"

write_msg 'feat: bot change

Refs #6

Co-authored-by: Fixture Owner <4242+deji@users.noreply.github.com>'
expect_ok "commit-msg accepts a .invalid bot identity with a human Co-authored-by" \
  run_in "$repo_cm" env \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  GIT_COMMITTER_NAME="Fixture Bot" GIT_COMMITTER_EMAIL="fixture@bots.invalid" \
  sh "$HOOK" "$repo_cm/msg.txt"

# Claude Code's default co-author trailer names a shared no-reply mailbox, so it
# is allowed (deji/agent-skills#68). It is an agent, so it never counts as the
# human owner a bot commit must name. Only that exact address is allowed.
write_msg 'feat: human change

Refs #6

Co-Authored-By: Claude Opus <noreply@anthropic.com>'
expect_ok "commit-msg accepts Claude Code's noreply co-author trailer" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"
write_msg 'feat: bot change

Refs #6

Co-Authored-By: Claude Opus <noreply@anthropic.com>'
expect_fail "commit-msg does not accept the Claude trailer as the human owner of a bot commit" \
  run_in "$repo_cm" env \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  GIT_COMMITTER_NAME="Fixture Bot" GIT_COMMITTER_EMAIL="fixture@bots.invalid" \
  sh "$HOOK" "$repo_cm/msg.txt"
write_msg 'feat: bot change

Refs #6

Co-authored-by: Fixture Owner <4242+deji@users.noreply.github.com>
Co-Authored-By: Claude Opus <noreply@anthropic.com>'
expect_ok "commit-msg accepts a bot commit naming the owner and Claude" \
  run_in "$repo_cm" env \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  GIT_COMMITTER_NAME="Fixture Bot" GIT_COMMITTER_EMAIL="fixture@bots.invalid" \
  sh "$HOOK" "$repo_cm/msg.txt"

# Negative fixtures are assembled at run time: a public repository must never
# contain a literal real email, non-synthetic UUID or API key, even inside a
# test that exists to reject one.
scan_case() {
  _scan_name=$1
  _scan_text=$2
  printf '%s\n\nRefs #6\n' "$_scan_text" > "$repo_cm/scan.txt"
  expect_fail "commit-msg rejects $_scan_name" \
    run_in "$repo_cm" sh "$HOOK" "$repo_cm/scan.txt"
}

jwt_head="eyJhbGciOiJIUzI1NiJ9"
jwt_body="eyJzdWIiOiIxMjM0NTY3ODkwIn0"

scan_case "a private key block" '-----BEGIN RSA '"PRIVATE KEY-----"
scan_case "a JSON web token" "${jwt_head}.${jwt_body}"
scan_case "an sk_live API key" "sk_live_""abcdefghijklmnopqrstuvwx"
scan_case "an AWS access key" "AKIA""IOSFODNN7EXAMPLE"
scan_case "a GitHub token" "ghp_""abcdefghijklmnopqrstuvwxyz0123456789"
scan_case "a GitHub fine-grained token" "github_pat_""abcdefghijklmnopqrstuvwxyz"
scan_case "an xAI key" "xai-""abcdefghijklmnopqrst"
scan_case "a Google API key" "AIza""abcdefghijklmnopqrstuvwxyz0123456789"
scan_case "an Anthropic key" "sk-ant-""abcdefghijklmnopqrstuvwx"
scan_case "a generic sk- key" "sk-""abcdefghijklmnopqrstuvwx"
scan_case "a GitLab token" "glpat-""abcdefghijklmnopqrstuvwx"
scan_case "a Slack token" "xoxb-""1234567890abcdef"
scan_case "a Google OAuth token" "ya29.""abcdefghijklmnopqrstuvwx"
scan_case "a macOS home path" "/Users/""fixture/notes.md"
scan_case "a Linux home path" "/home/""fixture/notes.md"
scan_case "a real email address" "someone@""realdomain.org"
scan_case "another address at the Claude trailer's domain" "someone@""anthropic.com"
scan_case "a non-synthetic UUID" "22222222-3333-""4444-5555-666666666666"

write_msg 'feat: synthetic identifiers

Refs #6
meter 00000000-0000-4000-8000-000000000000
bot fixture@bots.invalid human someone@example.test service noreply@github.com
owner 4242+deji@users.noreply.github.com test someone@example.invalid'
expect_ok "commit-msg allows synthetic identifiers and allowlisted mailboxes" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/msg.txt"

# --- Machine accounts (AGENT_LOGINS) in commit-msg ------------------------

repo_cm_machine=$(new_repo commit-msg-machine) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
run_in "$repo_cm_machine" git remote add origin 'https://github.invalid/example/repo.git'
printf 'AGENT_LOGINS="fixture-bot"\n' >> "$repo_cm_machine/.agent-workflow.conf"

write_cm_machine_msg() {
  printf '%s\n' "$1" > "$repo_cm_machine/msg.txt"
}

for machine_email in \
  "fixture-bot@users.noreply.github.com" \
  "12345+fixture-bot@users.noreply.github.com" \
  "12345+FIXTURE-BOT@users.noreply.github.com"; do
  write_cm_machine_msg 'feat: direct machine commit

Refs #6'
  expect_fail "commit-msg rejects direct commit by machine identity $machine_email" \
    run_in "$repo_cm_machine" env \
    GIT_AUTHOR_NAME="Fixture Machine" GIT_AUTHOR_EMAIL="$machine_email" \
    GIT_COMMITTER_NAME="Fixture Machine" GIT_COMMITTER_EMAIL="$machine_email" \
    sh "$HOOK" "$repo_cm_machine/msg.txt"
  assert_err_contains "commit-msg direct machine refusal points to scripts/agent-commit.sh" \
    "scripts/agent-commit.sh"
done

for non_machine_email in \
  "notfixture-bot@users.noreply.github.com" \
  "12345+fixture-bot2@users.noreply.github.com" \
  "abc+fixture-bot@users.noreply.github.com"; do
  write_cm_machine_msg 'feat: non-machine commit

Refs #6'
  expect_ok "commit-msg does not match $non_machine_email against fixture-bot" \
    run_in "$repo_cm_machine" env \
    GIT_AUTHOR_NAME="Fixture Human" GIT_AUTHOR_EMAIL="$non_machine_email" \
    GIT_COMMITTER_NAME="Fixture Human" GIT_COMMITTER_EMAIL="$non_machine_email" \
    sh "$HOOK" "$repo_cm_machine/msg.txt"
done

write_cm_machine_msg 'feat: bot change with machine coauthor

Refs #6

Co-authored-by: Fixture Machine <12345+fixture-bot@users.noreply.github.com>'
expect_fail "commit-msg rejects machine identity as human Co-authored-by trailer" \
  run_in "$repo_cm_machine" env \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  GIT_COMMITTER_NAME="Fixture Bot" GIT_COMMITTER_EMAIL="fixture@bots.invalid" \
  sh "$HOOK" "$repo_cm_machine/msg.txt"

write_cm_machine_msg 'Merge branch fixture into main'
run_in "$repo_cm_machine" git rev-parse HEAD > "$repo_cm_machine/.git/MERGE_HEAD"
expect_ok "commit-msg exempts genuine merge commit by machine identity from attribution" \
  run_in "$repo_cm_machine" env \
  GIT_AUTHOR_NAME="Fixture Machine" GIT_AUTHOR_EMAIL="12345+fixture-bot@users.noreply.github.com" \
  GIT_COMMITTER_NAME="Fixture Machine" GIT_COMMITTER_EMAIL="12345+fixture-bot@users.noreply.github.com" \
  sh "$HOOK" "$repo_cm_machine/msg.txt"

write_cm_machine_msg 'Merge branch fixture into main'
expect_fail "commit-msg keeps attribution check on @bots.invalid genuine merge commit" \
  run_in "$repo_cm_machine" env \
  GIT_AUTHOR_NAME="Fixture Bot" GIT_AUTHOR_EMAIL="fixture@bots.invalid" \
  GIT_COMMITTER_NAME="Fixture Bot" GIT_COMMITTER_EMAIL="fixture@bots.invalid" \
  sh "$HOOK" "$repo_cm_machine/msg.txt"
rm -f "$repo_cm_machine/.git/MERGE_HEAD"

: > "$repo_cm_machine/.git/MERGE_HEAD"
write_cm_machine_msg 'Merge branch fixture into main'
expect_fail "commit-msg does not exempt machine identity when MERGE_HEAD is empty" \
  run_in "$repo_cm_machine" env \
  GIT_AUTHOR_NAME="Fixture Machine" GIT_AUTHOR_EMAIL="12345+fixture-bot@users.noreply.github.com" \
  GIT_COMMITTER_NAME="Fixture Machine" GIT_COMMITTER_EMAIL="12345+fixture-bot@users.noreply.github.com" \
  sh "$HOOK" "$repo_cm_machine/msg.txt"
rm -f "$repo_cm_machine/.git/MERGE_HEAD"

# --- UI evidence: disabled versus enabled ----------------------------------

mkdir -p "$repo_cm/src/ui"
printf 'screen\n' > "$repo_cm/src/ui/Screen.kt"
run_in "$repo_cm" git add src/ui/Screen.kt
printf 'feat: change the screen\n\nRefs #7\n' > "$repo_cm/ui-msg.txt"
expect_ok "commit-msg allows a UI-like change when UI evidence is disabled" \
  run_in "$repo_cm" sh "$HOOK" "$repo_cm/ui-msg.txt"
run_in "$repo_cm" git reset -q HEAD

mkdir -p "$repo_cm_ui/src/ui"
printf 'screen\n' > "$repo_cm_ui/src/ui/Screen.kt"
run_in "$repo_cm_ui" git add src/ui/Screen.kt
printf 'feat: change the screen\n\nRefs #7\n' > "$repo_cm_ui/ui-msg.txt"
expect_fail "commit-msg blocks a UI change without a before-shot receipt when enabled" \
  run_in "$repo_cm_ui" sh "$HOOK" "$repo_cm_ui/ui-msg.txt"

# Neither an empty MERGE_HEAD file nor a broken UI_PATH_REGEX may fail open.
: > "$repo_cm_ui/.git/MERGE_HEAD"
expect_fail "commit-msg does not treat an empty MERGE_HEAD as a UI gate bypass" \
  run_in "$repo_cm_ui" sh "$HOOK" "$repo_cm_ui/ui-msg.txt"
rm -f "$repo_cm_ui/.git/MERGE_HEAD"

expect_fail "commit-msg fails closed on an invalid UI_PATH_REGEX" \
  run_in "$repo_cm_ui" env AWK_UI_PATH_REGEX='[unterminated' sh "$HOOK" "$repo_cm_ui/ui-msg.txt"

ui_head=$(run_in "$repo_cm_ui" git rev-parse HEAD)
write_receipt "$repo_cm_ui" 7 "$ui_head"
expect_ok "commit-msg allows a UI change with a valid before-shot receipt" \
  run_in "$repo_cm_ui" sh "$HOOK" "$repo_cm_ui/ui-msg.txt"

printf 'tampered\n' > "$repo_cm_ui/.agent-ui-evidence/7/before.png"
expect_fail "commit-msg rejects a before-shot receipt whose sha256 drifted" \
  run_in "$repo_cm_ui" sh "$HOOK" "$repo_cm_ui/ui-msg.txt"

write_receipt "$repo_cm_ui" 7 "$ui_head"
printf 'issue=7\nmode=before-and-after\nhead=%s\nsha256=0000\nalt=Before: x\nimage=../../escape.png\n' \
  "$ui_head" > "$repo_cm_ui/.agent-ui-evidence/7/receipt"
expect_fail "commit-msg rejects a receipt image path outside the evidence directory" \
  run_in "$repo_cm_ui" sh "$HOOK" "$repo_cm_ui/ui-msg.txt"

printf 'issue=7\nmode=none\nhead=%s\n' "$ui_head" > "$repo_cm_ui/.agent-ui-evidence/7/receipt"
expect_ok "commit-msg accepts a plan decision of UI evidence: none" \
  run_in "$repo_cm_ui" sh "$HOOK" "$repo_cm_ui/ui-msg.txt"
rm -rf "$repo_cm_ui/.agent-ui-evidence"
run_in "$repo_cm_ui" git reset -q HEAD

printf '\n== scripts/check-title.sh ==\n'

repo_ct=$(new_repo check-title) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}

expect_ok "check-title accepts a full agent PR title" \
  "$CHECK_TITLE" --pr "[t3-code grok-4.7 high] Add the issue workflow"

expect_ok "check-title accepts the default effort" \
  "$CHECK_TITLE" --pr "[claude sonnet-4.6 default] Add the issue workflow"

expect_fail "check-title rejects a PR title without model and effort" \
  "$CHECK_TITLE" --pr "[t3-code] Add the issue workflow"

expect_fail "check-title rejects a PR title without effort" \
  "$CHECK_TITLE" --pr "[t3-code grok-4.7] Add the issue workflow"

expect_fail "check-title rejects an unknown effort" \
  "$CHECK_TITLE" --pr "[t3-code grok-4.7 urgent] Add the issue workflow"

expect_fail "check-title rejects an uppercase agent slug" \
  "$CHECK_TITLE" --pr "[T3-CODE grok-4.7 high] Add the issue workflow"

expect_ok "check-title accepts an agent-only issue title" \
  "$CHECK_TITLE" --issue "[t3-code] Add the issue workflow"

expect_ok "check-title accepts a full agent issue title" \
  "$CHECK_TITLE" --issue "[codex gpt-5.4 xhigh] Add the issue workflow"

expect_fail "check-title rejects a two-part agent issue title" \
  "$CHECK_TITLE" --issue "[t3-code grok-4.7] Add the issue workflow"

expect_fail "check-title rejects a human issue title when --issue forces agent mode" \
  "$CHECK_TITLE" --issue "Add the issue workflow"

expect_ok "check-title leaves a human PR title untouched" \
  "$CHECK_TITLE" --event pull_request --title "Add the issue workflow"

expect_ok "check-title leaves a human bracket title untouched" \
  "$CHECK_TITLE" --event issues --title "[Bugfix] Handle the null case"

expect_fail "check-title applies the PR shape when the body carries the agent footer" \
  "$CHECK_TITLE" --event pull_request --title "Add the issue workflow" \
  --body "Opened by T3 Code, ${OWNER_DISPLAY}'s build agent."

expect_ok "check-title accepts a valid agent title with the agent footer" \
  "$CHECK_TITLE" --event pull_request --title "[t3-code grok-4.7 high] Add the issue workflow" \
  --body "Opened by T3 Code, ${OWNER_DISPLAY}'s build agent."

expect_fail "check-title recognises the footer without the owner display name" \
  "$CHECK_TITLE" --event pull_request --title "Add the issue workflow" \
  --body "Opened by T3 Code, build agent."

expect_ok "check-title ignores an untouched <Agent> footer placeholder" \
  "$CHECK_TITLE" --event pull_request --title "Add the issue workflow" \
  --body "Opened by <Agent>, ${OWNER_DISPLAY}'s build agent."

title_base=$(run_in "$repo_ct" git rev-parse HEAD)
stage_change "$repo_ct" bot-commit-change
run_in "$repo_ct" git -c user.name="Fixture Bot" -c user.email="fixture@bots.invalid" \
  commit -q -m "chore: bot change" -m "Refs #6" \
  -m "Co-authored-by: Fixture Owner <4242+deji@users.noreply.github.com>"
title_head=$(run_in "$repo_ct" git rev-parse HEAD)

expect_fail "check-title enforces the agent title for a PR range containing a bot commit" \
  run_in "$repo_ct" "$CHECK_TITLE" --event pull_request --title "Add the issue workflow" \
  --base-sha "$title_base" --head-sha "$title_head"

human_base=$(run_in "$repo_ct" git rev-parse HEAD)
stage_change "$repo_ct" human-commit-change
run_in "$repo_ct" git commit -q -m "chore: human change" -m "Refs #6"
human_head=$(run_in "$repo_ct" git rev-parse HEAD)

expect_ok "check-title leaves a human PR range untouched" \
  run_in "$repo_ct" "$CHECK_TITLE" --event pull_request --title "Add the issue workflow" \
  --base-sha "$human_base" --head-sha "$human_head"

expect_ok "check-title accepts a provider-qualified model containing a slash" \
  "$CHECK_TITLE" --pr "[opencode opencode-go/deepseek-v4.1-flash high] Add the issue workflow"

expect_fail "check-title fails closed on an unresolvable commit range" \
  run_in "$repo_ct" "$CHECK_TITLE" --event pull_request --title "Add the issue workflow" \
  --base-sha "0000000000000000000000000000000000000000" \
  --head-sha "1111111111111111111111111111111111111111"

expect_fail "check-title fails closed when GITHUB_EVENT_PATH is missing for pull_request" \
  env GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$TMP_ROOT/does-not-exist.json" \
  "$CHECK_TITLE"

printf '{not valid json' > "$TMP_ROOT/corrupt-event.json"
expect_fail "check-title fails closed when GITHUB_EVENT_PATH is corrupt JSON" \
  env GITHUB_EVENT_NAME=issues GITHUB_EVENT_PATH="$TMP_ROOT/corrupt-event.json" \
  "$CHECK_TITLE"

printf '{"pull_request":{"title":"Human PR title","body":"Refs #6","base":{},"head":{}}}\n' > "$TMP_ROOT/missing-sha-pr.json"
expect_fail "check-title fails closed when pull_request event payload omits base/head SHAs" \
  env GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$TMP_ROOT/missing-sha-pr.json" \
  "$CHECK_TITLE"

expect_fail "check-title rejects a PR body containing an auto-closing keyword" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Fixes #6"

expect_fail "check-title rejects a PR body containing a cross-repo auto-closing keyword" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Closes: octo-org/octo-repo#100"

expect_ok "check-title ignores auto-closing keywords inside HTML comments in PR body" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Refs #6 <!-- do not write Fixes #6 -->"

ac_base=$(run_in "$repo_ct" git rev-parse HEAD)
stage_change "$repo_ct" autoclose-commit
run_in "$repo_ct" git commit --no-verify -q -m "chore: Fixes #6"
ac_head=$(run_in "$repo_ct" git rev-parse HEAD)
expect_fail "check-title rejects a PR whose commits contain an auto-closing keyword" \
  run_in "$repo_ct" "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --base-sha "$ac_base" --head-sha "$ac_head"

# PR body auto-closing keyword forms: glued colon, space before colon, GH-<n>, full GitHub issue URL.
expect_fail "check-title rejects PR body glued-colon Fixes:#6" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Fixes:#6"

expect_fail "check-title rejects PR body glued-colon cross-repo Closes:octo-org/octo-repo#6" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Closes:octo-org/octo-repo#6"

expect_fail "check-title rejects PR body space-before-colon Fixes : #6" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Fixes : #6"

expect_fail "check-title rejects PR body space-before-colon Resolves :#6" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Resolves :#6"

expect_fail "check-title rejects PR body GH-<n> form Fixes GH-6" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Fixes GH-6"

expect_fail "check-title rejects PR body lowercase glued-colon Closes:gh-42" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Closes:gh-42"

expect_fail "check-title rejects PR body full GitHub issue URL" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Fixes https://github.com/octo-org/octo-repo/issues/6"

expect_fail "check-title rejects PR body http GitHub issue URL with colon" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Closes: http://github.com/octo-org/octo-repo/issues/6"

# PR body benign non-matches.
expect_ok "check-title allows non-closing Refs before issue targets in PR body" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Refs #6, Refs GH-6, Refs https://github.com/octo-org/octo-repo/issues/6"

expect_ok "check-title allows non-GitHub issue URL after Fixes in PR body" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Fixes https://example.test/octo-org/octo-repo/issues/6"

expect_ok "check-title does not false-positive on Fixes#6 without colon or space in PR body" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Fixes#6"

expect_ok "check-title does not false-positive on partial trailing word tokens in PR body" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "Fixes #6abc and Fixes GH-6abc and Fixes https://github.com/octo-org/octo-repo/issues/6abc"

expect_ok "check-title does not false-positive on leading word character prefixFixes #6 in PR body" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "prefixFixes #6"

multiline_body=$(printf 'Fixes\n#6')
expect_ok "check-title keeps autoclose matching on a single line in PR body" \
  "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --body "$multiline_body"

# Commit-range auto-closing keyword forms in check-title.
for ac_msg in \
  "chore: Fixes:#6" \
  "chore: Fixes : #6" \
  "chore: Fixes GH-6" \
  "chore: Fixes https://github.com/octo-org/octo-repo/issues/6"
do
  ac_range_base=$(run_in "$repo_ct" git rev-parse HEAD)
  stage_change "$repo_ct" "autoclose-range-$(printf '%s' "$ac_msg" | cksum | awk '{print $1}')"
  run_in "$repo_ct" git commit --no-verify -q -m "$ac_msg"
  ac_range_head=$(run_in "$repo_ct" git rev-parse HEAD)
  expect_fail "check-title rejects commit-range auto-closing form: $ac_msg" \
    run_in "$repo_ct" "$CHECK_TITLE" --event pull_request --title "Human PR title" \
    --base-sha "$ac_range_base" --head-sha "$ac_range_head"
done

ac_ok_base=$(run_in "$repo_ct" git rev-parse HEAD)
stage_change "$repo_ct" autoclose-range-benign
run_in "$repo_ct" git commit --no-verify -q -m "chore: Refs #6, Fixes#6, Fixes #6abc, prefixFixes #6, Fixes https://example.test/octo-org/octo-repo/issues/6"
ac_ok_head=$(run_in "$repo_ct" git rev-parse HEAD)
expect_ok "check-title allows benign non-matching forms in commit-range" \
  run_in "$repo_ct" "$CHECK_TITLE" --event pull_request --title "Human PR title" \
  --base-sha "$ac_ok_base" --head-sha "$ac_ok_head"

# Hermetic machine-account tests for check-title.sh using copied scripts/.
repo_ct_machine=$(new_repo check-title-machine) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
cp -R "$REPO_ROOT/scripts" "$repo_ct_machine/scripts"
printf 'AGENT_LOGINS="fixture-bot"\n' >> "$repo_ct_machine/.agent-workflow.conf"
CT_MAC="$repo_ct_machine/scripts/check-title.sh"

ct_mac_base=$(run_in "$repo_ct_machine" git rev-parse HEAD)
stage_change "$repo_ct_machine" mac-commit
run_in "$repo_ct_machine" git -c user.name="Fixture Machine" -c user.email="12345+fixture-bot@users.noreply.github.com" \
  commit --no-verify -q -m "chore: machine commit" -m "Refs #6"
ct_mac_head=$(run_in "$repo_ct_machine" git rev-parse HEAD)

expect_fail "check-title enforces agent PR title when commit range includes machine identity" \
  run_in "$repo_ct_machine" "$CT_MAC" --event pull_request --title "Human PR title" \
  --base-sha "$ct_mac_base" --head-sha "$ct_mac_head"
expect_ok "check-title accepts valid agent PR title when commit range includes machine identity" \
  run_in "$repo_ct_machine" "$CT_MAC" --event pull_request --title "[t3-code grok-4.7 high] Machine PR title" \
  --base-sha "$ct_mac_base" --head-sha "$ct_mac_head"

ct_other_base=$(run_in "$repo_ct_machine" git rev-parse HEAD)
stage_change "$repo_ct_machine" not-mac-commit
run_in "$repo_ct_machine" git -c user.name="Other User" -c user.email="notfixture-bot@users.noreply.github.com" \
  commit --no-verify -q -m "chore: non-machine commit" -m "Refs #6"
ct_other_head=$(run_in "$repo_ct_machine" git rev-parse HEAD)
expect_ok "check-title does not substring-match notfixture-bot against fixture-bot in commit range" \
  run_in "$repo_ct_machine" "$CT_MAC" --event pull_request --title "Human PR title" \
  --base-sha "$ct_other_base" --head-sha "$ct_other_head"

printf '{"pull_request":{"title":"Human PR title","body":"Refs #6","user":{"login":"FIXTURE-BOT"},"base":{"sha":"%s"},"head":{"sha":"%s"}}}\n' \
  "$ct_other_base" "$ct_other_head" > "$TMP_ROOT/ct-pr-machine.json"
expect_fail "check-title enforces agent PR title when pull_request.user.login is in AGENT_LOGINS" \
  run_in "$repo_ct_machine" env GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$TMP_ROOT/ct-pr-machine.json" \
  "$CT_MAC"

printf '{"pull_request":{"title":"[t3-code grok-4.7 high] Machine PR","body":"Refs #6","user":{"login":"fixture-bot"},"base":{"sha":"%s"},"head":{"sha":"%s"}}}\n' \
  "$ct_other_base" "$ct_other_head" > "$TMP_ROOT/ct-pr-machine-ok.json"
expect_ok "check-title accepts valid agent PR title when pull_request.user.login is in AGENT_LOGINS" \
  run_in "$repo_ct_machine" env GITHUB_EVENT_NAME=pull_request GITHUB_EVENT_PATH="$TMP_ROOT/ct-pr-machine-ok.json" \
  "$CT_MAC"

printf '{"issue":{"title":"Human issue title","body":"Refs #6","user":{"login":"fixture-bot"}}}\n' > "$TMP_ROOT/ct-issue-machine.json"
expect_fail "check-title enforces agent issue title when issue.user.login is in AGENT_LOGINS" \
  run_in "$repo_ct_machine" env GITHUB_EVENT_NAME=issues GITHUB_EVENT_PATH="$TMP_ROOT/ct-issue-machine.json" \
  "$CT_MAC"

printf '{"issue":{"title":"[t3-code] Machine issue","body":"Refs #6","user":{"login":"fixture-bot"}}}\n' > "$TMP_ROOT/ct-issue-machine-ok.json"
expect_ok "check-title accepts valid agent issue title when issue.user.login is in AGENT_LOGINS" \
  run_in "$repo_ct_machine" env GITHUB_EVENT_NAME=issues GITHUB_EVENT_PATH="$TMP_ROOT/ct-issue-machine-ok.json" \
  "$CT_MAC"

printf '{"issue":{"title":"Human issue title","body":"Refs #6","user":{"login":"fixture-bot2"}}}\n' > "$TMP_ROOT/ct-issue-other.json"
expect_ok "check-title does not substring-match fixture-bot2 against fixture-bot on issues" \
  run_in "$repo_ct_machine" env GITHUB_EVENT_NAME=issues GITHUB_EVENT_PATH="$TMP_ROOT/ct-issue-other.json" \
  "$CT_MAC"

printf '\n== scripts/gh-issue-workflow.sh ==\n'

repo_iw=$(new_repo issue-workflow) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}

: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow create posts a clean issue" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" create "Add the issue workflow" \
  "Track the GitHub Issue-first workflow and bot attribution."
assert_log_contains "gh-issue-workflow create passes the title to gh" "issue create --title Add the issue workflow"
assert_log_contains "gh-issue-workflow create passes the body to gh" "Track the GitHub Issue-first workflow"

: > "$AWK_GH_LOG"
printf 'Body read from a file.\n' > "$TMP_ROOT/body.md"
expect_ok "gh-issue-workflow create reads a body from an @filepath" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" create "Add the issue workflow" "@$TMP_ROOT/body.md" "docs,workflow"
assert_log_contains "gh-issue-workflow create reads the body file" "Body read from a file."
assert_log_contains "gh-issue-workflow create forwards labels" "--label docs,workflow"

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow create blocks a local home path in the body" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" create "Add the issue workflow" \
  "See /Users/""fixture/notes.md for the plan."
assert_log_lacks "gh-issue-workflow create does not reach gh after a hygiene failure" "issue create"

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow create enforces agent issue titles" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" create "[t3-code grok-4.7] Add the issue workflow" \
  "Opened by T3 Code, ${OWNER_DISPLAY}'s build agent."
assert_log_lacks "gh-issue-workflow create does not reach gh after a title failure" "issue create"

expect_ok "gh-issue-workflow create accepts a valid agent issue title" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" create "[t3-code] Add the issue workflow" \
  "Opened by T3 Code, ${OWNER_DISPLAY}'s build agent."

expect_fail "gh-issue-workflow create rejects an auto-closing keyword in the body" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" create "Add the issue workflow" \
  "This body Fixes #6."

: > "$AWK_GH_LOG"
for stage in implementation review; do
  stage_body="Stage body for $stage."
  if [ "$stage" = "review" ]; then
    stage_body="$REVIEW_BODY"
  fi
  expect_ok "gh-issue-workflow comment posts the $stage stage with agent attribution" \
    run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 "$stage" "$stage_body" \
    --agent t3-code --model grok-4.7 --effort high
done

expect_ok "gh-issue-workflow comment posts the lessons stage with agent attribution" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 lessons \
  "- Guard the stage order. Encoded: test — scripts/test-workflow.sh stage order" \
  --agent t3-code --model grok-4.7 --effort high
assert_log_contains "gh-issue-workflow comment writes the lessons header" "## [LESSONS]"

# UI evidence disabled (forced through the environment so the result does not
# depend on this repository's own setting): a plan needs no UI evidence line.
expect_ok "gh-issue-workflow comment accepts a plan without a UI evidence line when disabled" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY" \
  --agent t3-code --model gemini-4-neon --effort high
assert_log_contains "gh-issue-workflow comment posts to the issue" "issue comment 6 --body"
assert_log_contains "gh-issue-workflow comment writes the plan header" "## [PLAN]"
assert_log_contains "gh-issue-workflow comment writes the implementation header" "## [IMPLEMENTATION]"
assert_log_contains "gh-issue-workflow comment writes the review header" "## [REVIEW]"
assert_log_contains "gh-issue-workflow comment records agent, model and effort" \
  '_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_'

expect_ok "gh-issue-workflow comment accepts an optional UI evidence line when disabled" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY

UI evidence: none" --agent t3-code --model gemini-4-neon --effort high

expect_fail "gh-issue-workflow comment rejects contradictory UI evidence lines" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY

UI evidence: none
UI evidence: before-and-after" --agent t3-code --model gemini-4-neon

# A plan must name Files, Order, Risks and Proof in a markdown heading.
for plan_heading in Files Order Risks Proof; do
  plan_missing="$PLAN_BODY"
  plan_missing="$(printf '%s\n' "$plan_missing" | grep -v "^### ${plan_heading}\$")"
  expect_fail "a [PLAN] missing the $plan_heading heading is refused" \
    run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
    "$ISSUE_WORKFLOW" comment 6 plan "$plan_missing" \
    --agent t3-code --model gemini-4-neon
  if grep -Fq "$plan_heading" "$TMP_ROOT/last.err"; then
    ok "the missing-$plan_heading refusal names the missing heading"
  else
    no "the missing-$plan_heading refusal names the missing heading" "stderr: $(last_error)"
  fi
done

expect_fail "a [PLAN] missing a heading prints the cold-reader bar" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "Only prose in this plan." \
  --agent t3-code --model gemini-4-neon
if grep -Fq 'cold reader' "$TMP_ROOT/last.err" || grep -Fqi 'cold-reader' "$TMP_ROOT/last.err"; then
  ok "the [PLAN] refusal states the cold-reader bar"
else
  no "the [PLAN] refusal states the cold-reader bar" "stderr: $(last_error)"
fi
expect_ok "a [PLAN] with all four headings is accepted" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY" \
  --agent t3-code --model gemini-4-neon
expect_ok "a [PLAN] accepts extra words and a lowercase level-3 heading" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "### files that change
- a.sh

### Order of work
1. edit

### Risks and mitigations
none

### Proof of fix
test" --agent t3-code --model gemini-4-neon
expect_ok "a --human [PLAN] is exempt from the heading guard" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "A human plan in prose." --human

# A [REVIEW] must carry a verdict and tally line; APPROVED cannot have Important > 0.
expect_fail "a [REVIEW] without a verdict line is refused" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 review "Important: 0 · Nits: 0" \
  --agent t3-code --model grok-4.7
expect_fail "a [REVIEW] without a tally line is refused" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 review "Verdict: APPROVED" \
  --agent t3-code --model grok-4.7
expect_fail "a [REVIEW] APPROVED with Important 1 is refused" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 review "Verdict: APPROVED
Important: 1 · Nits: 0" --agent t3-code --model grok-4.7
expect_ok "a [REVIEW] accepts pipe, comma and semicolon tally separators" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 review "Verdict: APPROVED
Important: 0 | Nits: 2" --agent t3-code --model grok-4.7
expect_ok "a [REVIEW] tolerates markdown emphasis on the verdict and tally" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 review "**Verdict:** APPROVED
**Important:** 0 , **Nits:** 3" --agent t3-code --model grok-4.7
expect_ok "a [REVIEW] CHANGES REQUESTED with Important findings is accepted" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 review "Verdict: CHANGES REQUESTED
Important: 2 ; Nits: 1" --agent t3-code --model grok-4.7

expect_fail "gh-issue-workflow before-shot refuses to run while UI evidence is disabled" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" before-shot 7 --attach "$TMP_ROOT/before.png#Before: old screen"

expect_ok "gh-issue-workflow comment allows a testing note without screenshots when disabled" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 testing "Verified on the emulator, no shots attached." \
  --agent t3-code --model gemini-4-neon --effort high

expect_ok "gh-issue-workflow comment falls back to AWK_AGENT/AWK_MODEL/AWK_EFFORT" \
  run_in "$repo_iw" env AWK_AGENT=codex AWK_MODEL=gpt-5.4 AWK_EFFORT=xhigh \
  "$ISSUE_WORKFLOW" comment 6 review "$REVIEW_BODY"
assert_log_contains "gh-issue-workflow comment uses the environment attribution" \
  '_Contributor: `codex` (`gpt-5.4`, effort: `xhigh`)_'

expect_ok "gh-issue-workflow comment supports human attribution" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 review "Human review notes." --human
assert_log_contains "gh-issue-workflow comment records the human contributor" '_Contributor: human_'

expect_fail "gh-issue-workflow comment rejects missing attribution" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY"

expect_fail "gh-issue-workflow comment rejects --human mixed with --agent" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY" --human --agent t3-code

expect_fail "gh-issue-workflow comment rejects a bad stage" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 retrospective "Bad stage." --agent t3-code --model grok-4.7
if grep -Fq 'lessons' "$TMP_ROOT/last.err"; then
  ok "the invalid-stage error lists the lessons stage"
else
  no "the invalid-stage error lists the lessons stage" "stderr: $(last_error)"
fi

expect_fail "gh-issue-workflow comment rejects a non-numeric issue number" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment "#6" plan "$PLAN_BODY" --agent t3-code --model grok-4.7

# --- repository-owned .githooks/commit-msg.d/ checks -----------------------
#
# commit-msg runs them after its own checks, and every outgoing issue text goes
# through commit-msg, so one repo check covers commits, issues and comments.
# The fixture identifier is assembled at run time.

repo_ext=$(new_repo commit-msg-ext) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
ext_acct="ACCT-""123456"
mkdir -p "$repo_ext/.githooks/commit-msg.d"
cat > "$repo_ext/.githooks/commit-msg.d/10-forbid-acct" <<'EOF'
#!/bin/sh
printf '%s|%s\n' "$(pwd -P)" "$1" > "$(git rev-parse --show-toplevel)/.ext-args"
if grep -Eq 'ACCT-[1-9][0-9]{5}' "$1"; then
  echo "repo check: account number in the text" >&2
  exit 1
fi
EOF
chmod +x "$repo_ext/.githooks/commit-msg.d/10-forbid-acct"
# A directory inside commit-msg.d is not a check and is ignored.
mkdir -p "$repo_ext/.githooks/commit-msg.d/fixtures"
repo_ext_real=$(CDPATH= cd -- "$repo_ext" && pwd -P)
# gh-issue-workflow.sh works from its own repository, so the fixture carries
# its own copy of the scripts and the hook, as an installed repository does.
mkdir -p "$repo_ext/scripts"
cp "$ISSUE_WORKFLOW" "$CHECK_TITLE" "$repo_ext/scripts/"
cp "$HOOK" "$repo_ext/.githooks/commit-msg"
EXT_WORKFLOW="$repo_ext/scripts/gh-issue-workflow.sh"

printf 'feat: record the meter\n\nRefs #6\nAccount %s\n' "$ext_acct" > "$repo_ext/msg.txt"
expect_fail "commit-msg runs a commit-msg.d check that refuses the message" \
  run_in "$repo_ext" sh "$HOOK" msg.txt
if grep -Fq 'commit-msg.d/10-forbid-acct refused the message' "$TMP_ROOT/last.err"; then
  ok "the refusal names the commit-msg.d check"
else
  no "the refusal names the commit-msg.d check" "stderr: $(last_error)"
fi
ext_args=$(cat "$repo_ext/.ext-args" 2>/dev/null || true)
if [ "${ext_args%%|*}" = "$repo_ext_real" ] && case "${ext_args#*|}" in /*/msg.txt) true ;; *) false ;; esac; then
  ok "a commit-msg.d check runs from the repository root with an absolute message path"
else
  no "a commit-msg.d check runs from the repository root with an absolute message path" \
    "args: $ext_args"
fi

printf 'feat: record the meter\n\nRefs #6\nAccount ACCT-000000\n' > "$repo_ext/msg.txt"
expect_ok "commit-msg passes a message the commit-msg.d check allows" \
  run_in "$repo_ext" sh "$HOOK" msg.txt

stage_change "$repo_ext" ext-commit
expect_fail "git commit is refused by a commit-msg.d check" \
  run_in "$repo_ext" git commit -q -m "feat: record $ext_acct" -m "Refs #6"
expect_ok "git commit passes when the commit-msg.d check allows the message" \
  run_in "$repo_ext" git commit -q -m "feat: record the meter" -m "Refs #6"

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow create is refused by a commit-msg.d check on the body" \
  run_in "$repo_ext" "$EXT_WORKFLOW" create "Record the meter" "Account $ext_acct."
expect_fail "gh-issue-workflow create is refused by a commit-msg.d check on the title" \
  run_in "$repo_ext" "$EXT_WORKFLOW" create "Record $ext_acct" "Clean body."
expect_fail "gh-issue-workflow create is refused by a commit-msg.d check on the labels" \
  run_in "$repo_ext" "$EXT_WORKFLOW" create "Record the meter" "Clean body." "$ext_acct"
assert_log_lacks "a refused create never reaches gh" "issue create"

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow comment is refused by a commit-msg.d check" \
  run_in "$repo_ext" "$EXT_WORKFLOW" comment 6 review "$REVIEW_BODY
Checked account $ext_acct." \
  --agent t3-code --model grok-4.7 --effort high
assert_log_lacks "a refused comment never reaches gh" "issue comment"

: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow create passes when the commit-msg.d check allows it" \
  run_in "$repo_ext" "$EXT_WORKFLOW" create "Record the meter" "Account ACCT-000000."
assert_log_contains "an allowed create reaches gh" "issue create --title Record the meter"
expect_ok "gh-issue-workflow comment passes when the commit-msg.d check allows it" \
  run_in "$repo_ext" "$EXT_WORKFLOW" comment 6 review "$REVIEW_BODY
Checked the synthetic account." \
  --agent t3-code --model grok-4.7 --effort high
assert_log_contains "an allowed comment reaches gh" "issue comment 6 --body"

# Fail closed: an entry that cannot run refuses the text instead of being skipped.
printf '#!/bin/sh\nexit 0\n' > "$repo_ext/.githooks/commit-msg.d/20-not-executable"
: > "$AWK_GH_LOG"
expect_fail "a non-executable commit-msg.d entry refuses the commit message" \
  run_in "$repo_ext" sh "$HOOK" msg.txt
expect_fail "a non-executable commit-msg.d entry refuses an issue comment" \
  run_in "$repo_ext" "$EXT_WORKFLOW" comment 6 testing "Clean testing note." \
  --agent t3-code --model grok-4.7 --effort high
assert_log_lacks "a comment refused for a non-executable check never reaches gh" "issue comment"
rm -f "$repo_ext/.githooks/commit-msg.d/20-not-executable"

ln -s "$repo_ext/.githooks/commit-msg.d/missing-target" "$repo_ext/.githooks/commit-msg.d/30-broken-link"
expect_fail "a broken symlink in commit-msg.d refuses the message" \
  run_in "$repo_ext" sh "$HOOK" msg.txt
rm -f "$repo_ext/.githooks/commit-msg.d/30-broken-link"

printf '#!/bin/sh\nexit 3\n' > "$repo_ext/.githooks/commit-msg.d/40-always-fails"
chmod +x "$repo_ext/.githooks/commit-msg.d/40-always-fails"
expect_fail "a failing commit-msg.d check refuses an otherwise clean message" \
  run_in "$repo_ext" sh "$HOOK" msg.txt
rm -f "$repo_ext/.githooks/commit-msg.d/40-always-fails"

expect_ok "commit-msg passes again once every commit-msg.d entry can run and allows it" \
  run_in "$repo_ext" sh "$HOOK" msg.txt

# A caller outside the repository still runs the checks of the repository that
# holds the hook (gh-issue-workflow.sh calls its own repository's hook).
printf 'Account %s\n' "$ext_acct" > "$TMP_ROOT/outside-msg.txt"
mkdir -p "$TMP_ROOT/outside"
expect_fail "commit-msg run from outside the repository still runs its commit-msg.d checks" \
  run_in "$TMP_ROOT/outside" env AWK_SKIP_ISSUE_REF=1 AWK_SKIP_ATTRIBUTION=1 \
  sh "$repo_ext/.githooks/commit-msg" "$TMP_ROOT/outside-msg.txt"

# Run from inside another repository, both roots apply. A check in the first
# root that reads stdin must not stop the second root's checks from running.
repo_eat=$(new_repo commit-msg-eat-stdin) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
mkdir -p "$repo_eat/.githooks/commit-msg.d"
printf '#!/bin/sh\ncat >/dev/null\nexit 0\n' > "$repo_eat/.githooks/commit-msg.d/05-reads-stdin"
chmod +x "$repo_eat/.githooks/commit-msg.d/05-reads-stdin"
expect_fail "a commit-msg.d check that reads stdin cannot skip the other root's checks" \
  run_in "$repo_eat" env AWK_SKIP_ISSUE_REF=1 AWK_SKIP_ATTRIBUTION=1 \
  sh "$repo_ext/.githooks/commit-msg" "$TMP_ROOT/outside-msg.txt"

# --- idempotent comment: never post the same stage body twice --------------

write_issue_with_comments() {
  _wc_path=$1
  shift
  python3 - "$_wc_path" "$@" <<'PY'
import json
import sys

path = sys.argv[1]
data = {"number": 6, "title": "[t3-code] Add the issue workflow", "state": "OPEN", "comments": []}
for index, body in enumerate(sys.argv[2:]):
    data["comments"].append(
        {
            "url": "https://github.invalid/example/repo/issues/6#issuecomment-%d" % (4042 + index),
            "body": body,
        }
    )
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle)
PY
}

already_body='## [LESSONS]

_Contributor: `t3-code` (`grok-4.7`, effort: `high`)_

Posted once already.'
write_issue_with_comments "$TMP_ROOT/issue-already-posted.json" "$already_body"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-already-posted.json"
export AWK_GH_ISSUE_JSON
: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow comment skips a stage body already on the issue" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 lessons "Posted once already." \
  --agent t3-code --model grok-4.7 --effort high
assert_log_lacks "gh-issue-workflow comment does not post a duplicate stage body" "issue comment"
assert_out_contains "gh-issue-workflow comment reports the existing comment" "Already posted:"

# GitHub can store the body with CRLF line endings; it is still the same comment.
crlf_body=$(printf '## [LESSONS]\r\n\r\n_Contributor: `t3-code` (`grok-4.7`, effort: `high`)_\r\n\r\nPosted with CRLF.')
write_issue_with_comments "$TMP_ROOT/issue-crlf.json" "$crlf_body"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-crlf.json"
export AWK_GH_ISSUE_JSON
: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow comment matches a CRLF copy of the body" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 lessons "Posted with CRLF." \
  --agent t3-code --model grok-4.7 --effort high
assert_log_lacks "gh-issue-workflow comment does not repost a CRLF copy" "issue comment"
assert_out_contains "gh-issue-workflow comment reports the CRLF copy" "Already posted:"

# Attachments are appended to the stored body, so a comment with them is never
# deduplicated: a match on the bare body would silently skip the upload.
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-already-posted.json"
export AWK_GH_ISSUE_JSON
printf 'not really a png' > "$TMP_ROOT/dedupe-attach.png"
: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow comment with attachments always posts" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 lessons "Posted once already." \
  --attach "$TMP_ROOT/dedupe-attach.png#Screenshot of the lesson" \
  --agent t3-code --model grok-4.7 --effort high
assert_log_contains "gh-issue-workflow comment posts despite an identical bare body" "issue comment 6"

# A GitHub 502 that did post: the retry must report success, not post again.
export AWK_GH_COMMENT_STATE="$TMP_ROOT/fail-post-state.json"
rm -f "$AWK_GH_COMMENT_STATE"
: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow comment accepts a post that a gh error hid" \
  run_in "$repo_iw" env PATH="$FAIL_POST_BIN:$PATH" \
  "$ISSUE_WORKFLOW" comment 6 lessons "A body that a 502 hid." \
  --agent t3-code --model grok-4.7
assert_out_contains "gh-issue-workflow comment reports the hidden post" "Posted despite gh error:"
assert_log_contains "the failing stub received the comment" "issue comment 6"
post_calls=$(grep -c '^issue comment 6 ' "$AWK_GH_LOG" | tr -d ' ')
if [ "$post_calls" = "1" ]; then
  ok "the hidden post is not repeated"
else
  no "the hidden post is not repeated" "saw $post_calls post attempts"
fi
unset AWK_GH_COMMENT_STATE
unset AWK_GH_ISSUE_JSON

: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow comment strips a duplicate stage heading" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "## [PLAN]

$PLAN_BODY" --agent t3-code --model grok-4.7
header_count=$(grep -o '## \[PLAN\]' "$AWK_GH_LOG" | wc -l | tr -d ' ')
if [ "$header_count" = "1" ]; then
  ok "gh-issue-workflow comment writes exactly one stage heading"
else
  no "gh-issue-workflow comment writes exactly one stage heading" "found $header_count"
fi

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow comment blocks a leaked identifier" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" comment 6 testing \
  "Leaked meter 22222222-3333-""4444-5555-666666666666" --agent t3-code --model grok-4.7
assert_log_lacks "gh-issue-workflow comment does not reach gh after a hygiene failure" "issue comment"

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow comment rejects an auto-closing keyword" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan \
  "$PLAN_BODY

This plan Fixes #6 directly." --agent t3-code --model grok-4.7
assert_log_lacks "gh-issue-workflow comment does not reach gh after an auto-close failure" "issue comment"

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow comment rejects a cross-repo auto-closing keyword" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan \
  "$PLAN_BODY

Fixes octo-org/octo-repo#6" --agent t3-code --model grok-4.7
assert_log_lacks "gh-issue-workflow comment does not reach gh after cross-repo auto-close" "issue comment"

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow comment rejects a hash-prefixed auto-closing heading" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan \
  "# Fixes #6

$PLAN_BODY" --agent t3-code --model grok-4.7
assert_log_lacks "gh-issue-workflow comment does not reach gh after hash-prefixed auto-close" "issue comment"

# --- FORBID_COMMIT_HASHES: refuse comments that cite a real commit hash -----

repo_hashes=$(new_repo forbid-hashes) || exit 1
# The setting is read from that repository's own config, so the script must live
# there: REPO_ROOT is derived from the script's own path.
cp -R "$REPO_ROOT/scripts" "$repo_hashes/scripts"
copy_kit_hooks "$repo_hashes"
printf 'FORBID_COMMIT_HASHES="true"\n' >> "$repo_hashes/.agent-workflow.conf"
HASH_WORKFLOW="$repo_hashes/scripts/gh-issue-workflow.sh"
hash_short=$(run_in "$repo_hashes" git rev-parse --short=7 HEAD)
hash_full=$(run_in "$repo_hashes" git rev-parse HEAD)

: > "$AWK_GH_LOG"
expect_fail "FORBID_COMMIT_HASHES refuses a comment citing the short hash of a commit" \
  run_in "$repo_hashes" "$HASH_WORKFLOW" comment 6 implementation \
  "The workflow lands at ${hash_short}." --agent t3-code --model grok-4.7
if grep -Fq "$hash_short" "$TMP_ROOT/last.err"; then
  ok "the commit-hash refusal names the cited hash"
else
  no "the commit-hash refusal names the cited hash" "stderr: $(last_error)"
fi
assert_log_lacks "the commit-hash refusal does not reach gh" "issue comment"

: > "$AWK_GH_LOG"
expect_fail "FORBID_COMMIT_HASHES refuses a comment citing the full 40-character hash" \
  run_in "$repo_hashes" "$HASH_WORKFLOW" comment 6 implementation \
  "The workflow lands at ${hash_full}." --agent t3-code --model grok-4.7
assert_log_lacks "the full-hash refusal does not reach gh" "issue comment"

if run_in "$repo_hashes" git cat-file -e 'deadbee^{commit}' 2>/dev/null; then
  no "the deadbee fixture is not a commit in the fixture repository" "git resolved deadbee"
else
  ok "the deadbee fixture is not a commit in the fixture repository"
fi
: > "$AWK_GH_LOG"
expect_ok "FORBID_COMMIT_HASHES allows a 7-character hex word that is not a commit" \
  run_in "$repo_hashes" "$HASH_WORKFLOW" comment 6 implementation \
  "The word deadbee is not a commit here." --agent t3-code --model grok-4.7
assert_log_contains "the non-commit hex word is posted" "issue comment 6"

# Each 64-character digest embeds the real commit hash at one end, so dropping
# either boundary lookaround in the guard would resolve it and refuse the body.
sha256_prefix="${hash_full}0123456789abcdef01234567"
sha256_suffix="0123456789abcdef01234567${hash_full}"
: > "$AWK_GH_LOG"
expect_ok "FORBID_COMMIT_HASHES allows a 64-character hex sha256" \
  run_in "$repo_hashes" "$HASH_WORKFLOW" comment 6 implementation \
  "The digests ${sha256_prefix} and ${sha256_suffix} are not commits." --agent t3-code --model grok-4.7
assert_log_contains "the sha256 body is posted" "issue comment 6"

: > "$AWK_GH_LOG"
expect_ok "FORBID_COMMIT_HASHES=false in the environment allows a hash the config forbids" \
  run_in "$repo_hashes" env AWK_FORBID_COMMIT_HASHES=false \
  "$HASH_WORKFLOW" comment 6 implementation \
  "The workflow lands at ${hash_short}." --agent t3-code --model grok-4.7
assert_log_contains "the environment override posts the hash body" "issue comment 6"

repo_hashes_default=$(new_repo forbid-hashes-default) || exit 1
cp -R "$REPO_ROOT/scripts" "$repo_hashes_default/scripts"
copy_kit_hooks "$repo_hashes_default"
DEFAULT_HASH_WORKFLOW="$repo_hashes_default/scripts/gh-issue-workflow.sh"
default_short=$(run_in "$repo_hashes_default" git rev-parse --short=7 HEAD)
: > "$AWK_GH_LOG"
expect_ok "a repository with the default setting allows a hash comment" \
  run_in "$repo_hashes_default" "$DEFAULT_HASH_WORKFLOW" comment 6 implementation \
  "The workflow lands at ${default_short}." --agent t3-code --model grok-4.7
assert_log_contains "the default repository posts the hash body" "issue comment 6"

# --- overlaps: list the open PRs and issues that touch shared paths ---------

cat > "$TMP_ROOT/pr-list.json" <<'JSON'
[
  {
    "number": 21,
    "title": "[t3-code grok-4.7 high] Add the shared worker rule",
    "url": "https://github.invalid/example/repo/pull/21",
    "headRefName": "feat/shared-rule",
    "files": [{"path": "t3-cheap-workers/SKILL.md"}, {"path": "t3-cheap-workers-extra/SKILL.md"}]
  },
  {
    "number": 22,
    "title": "[t3-code grok-4.7 high] Extend the offline suite",
    "url": "https://github.invalid/example/repo/pull/22",
    "headRefName": "feat/offline-suite",
    "files": [{"path": "scripts/test-workflow.sh"}]
  }
]
JSON

cat > "$TMP_ROOT/overlap-issues.json" <<'JSON'
[
  {
    "number": 30,
    "title": "[t3-code] Document the overlaps command",
    "url": "https://github.invalid/example/repo/issues/30"
  }
]
JSON

AWK_GH_PR_LIST_JSON="$TMP_ROOT/pr-list.json"
export AWK_GH_PR_LIST_JSON

expect_exit 2 "overlaps exits 2 and names a PR that touches an exact file" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps scripts/test-workflow.sh
assert_out_contains "the exact-file hit names the PR" "PR #22"

expect_exit 2 "overlaps matches a directory prefix" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps t3-cheap-workers
assert_out_contains "the directory-prefix hit names the PR" "PR #21"
if grep -Fq 't3-cheap-workers-extra/SKILL.md' "$TMP_ROOT/last.out"; then
  no "a sibling prefix does not match a directory path" "stdout lists the sibling file"
else
  ok "a sibling prefix does not match a directory path"
fi

AWK_GH_ISSUE_LIST_JSON="$TMP_ROOT/overlap-issues.json"
export AWK_GH_ISSUE_LIST_JSON
expect_exit 2 "overlaps lists an open issue that mentions the path" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps scripts/gh-issue-workflow.sh
assert_out_contains "the issue hit names the issue" "Issue #30"

expect_exit 0 "overlaps --exclude drops the named issue" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps --exclude 30 scripts/gh-issue-workflow.sh
if grep -Fq 'Issue #30' "$TMP_ROOT/last.out"; then
  no "the excluded issue is not listed" "stdout still lists Issue #30"
else
  ok "the excluded issue is not listed"
fi

unset AWK_GH_ISSUE_LIST_JSON
expect_exit 0 "overlaps exits 0 when nothing touches the path" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps docs/notes.md
assert_out_contains "the empty result names the paths" "No open PRs or issues touch: docs/notes.md"

: > "$AWK_GH_LOG"
expect_exit 1 "overlaps fails when gh pr list fails" \
  run_in "$repo_iw" env AWK_GH_FAIL_PR_LIST=1 "$ISSUE_WORKFLOW" overlaps scripts/test-workflow.sh
if grep -Fq 'No open PRs or issues touch' "$TMP_ROOT/last.out"; then
  no "a failed pr list is not reported as no overlaps" "stdout claims there are no overlaps"
else
  ok "a failed pr list is not reported as no overlaps"
fi

expect_exit 1 "overlaps fails when gh issue list fails" \
  run_in "$repo_iw" env AWK_GH_FAIL_ISSUE_LIST=1 "$ISSUE_WORKFLOW" overlaps docs/notes.md
if grep -Fq 'No open PRs or issues touch' "$TMP_ROOT/last.out"; then
  no "a failed issue list is not reported as no overlaps" "stdout claims there are no overlaps"
else
  ok "a failed issue list is not reported as no overlaps"
fi

expect_exit 1 "overlaps requires at least one path" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps
expect_exit 1 "overlaps rejects an empty --exclude= value" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps --exclude= docs/notes.md
expect_exit 1 "overlaps rejects the repository root as a path" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps ./
expect_exit 0 "overlaps strips repeated ./ prefixes" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" overlaps ././docs/notes.md
assert_out_contains "the repeated ./ prefix is normalised" "No open PRs or issues touch: docs/notes.md"
unset AWK_GH_PR_LIST_JSON

# --- stats: read-only summary of recently closed issues with a [PLAN] ------

cat > "$TMP_ROOT/stats-issues.json" <<'JSON'
[
  {
    "number": 40,
    "title": "First issue",
    "closedAt": "2026-01-01T04:00:00Z",
    "comments": [
      {"createdAt": "2026-01-01T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-01-01T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: `opencode` (`deepseek-v4.1-flash`, effort: `high`)_\n\nimpl"},
      {"createdAt": "2026-01-01T01:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `grok` (`grok-4.7`)_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 1"},
      {"createdAt": "2026-01-01T02:00:00Z", "body": "## [LESSONS]\n\n_Contributor: human_\n\n- Lesson one. Encoded: test — scripts/test-workflow.sh\n- Lesson two. Encoded: lint — viewer/eslint.config.js"}
    ]
  },
  {
    "number": 41,
    "title": "Second issue",
    "closedAt": "2026-01-01T06:00:00Z",
    "comments": [
      {"createdAt": "2026-01-01T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-01-01T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: `antigravity` (`gemini-4-hydrogen`, effort: `high`)_\n\nimpl"},
      {"createdAt": "2026-01-01T02:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `claude` (`claude-opus-5-5`)_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 0"},
      {"createdAt": "2026-01-01T01:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `claude` (`claude-opus-5-5`)_\n\nCHANGES REQUESTED: needs a test"},
      {"createdAt": "2026-01-01T03:00:00Z", "body": "## [LESSONS]\n\n_Contributor: human_\n\n- Skill lesson. Encoded: skill — t3-cheap-workers/SKILL.md\n- Docs and issue lesson. Encoded: docs, issue #12 — docs/guide.md. why not further left: judgement call"}
    ]
  },
  {
    "number": 42,
    "title": "No review, no new lessons",
    "closedAt": "2026-01-01T02:00:00Z",
    "comments": [
      {"createdAt": "2026-01-01T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-01-01T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimpl"},
      {"createdAt": "2026-01-01T01:00:00Z", "body": "## [LESSONS]\n\n_Contributor: human_\n\nNo new lessons: one-line typo"}
    ]
  },
  {
    "number": 43,
    "title": "No plan at all",
    "closedAt": "2026-01-01T05:00:00Z",
    "comments": [
      {"createdAt": "2026-01-01T00:00:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimpl"}
    ]
  },
  {
    "number": 44,
    "title": "Legacy approved review",
    "closedAt": "2026-01-01T03:00:00Z",
    "comments": [
      {"createdAt": "2026-01-01T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-01-01T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: `opencode` (`opencode-go/deepseek-v4.1-flash`, effort: `high`)_\n\nimpl"},
      {"createdAt": "2026-01-01T01:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `grok` (`grok-4.7`)_\n\nLooks good, APPROVED"},
      {"createdAt": "2026-01-01T02:00:00Z", "body": "## [LESSONS]\n\n_Contributor: human_\n\n- Test and docs lesson. Encoded: test, docs — scripts/test-workflow.sh\n- Bare issue lesson. Encoded: issue #12 — deji/agent-skills#12"}
    ]
  }
]
JSON

export AWK_GH_ISSUE_LIST_JSON="$TMP_ROOT/stats-issues.json"
: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow stats prints lead time, rounds, first-pass rate and lesson kinds" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats
assert_log_contains "stats asks gh for closed issues with the default limit" "issue list --state closed --limit 50"
assert_out_contains "stats lists the issue number" "#40"
assert_out_contains "stats lists the lead time" "4.0h"
assert_out_contains "stats reports the median lead time" "Median lead time: 3.5h"
assert_out_contains "stats reports the overall first-pass rate" "First-pass approval: 67% (2/3)"
assert_out_contains "stats reports first-pass rate per implementer model" "deepseek-v4.1-flash: 100% (2/2)"
if grep -Fq "opencode-go/deepseek-v4.1-flash: " "$TMP_ROOT/last.out"; then
  no "stats groups provider-prefixed and bare model ids into one bucket" "stdout lists opencode-go/deepseek-v4.1-flash"
else
  ok "stats groups provider-prefixed and bare model ids into one bucket"
fi
assert_out_contains "stats labels kind counts as kind tags" "Lesson kind tags: docs=2, issue=2, lint=1, skill=1, test=2"
assert_out_contains "stats states the shift-left share over lesson lines" "Shift-left share: 50% (3/6 lesson lines)"
assert_out_contains "stats states the issue share over lesson lines" "Issue share: 17% (1/6 lesson lines)"
assert_out_contains "stats states the other share over lesson lines" "Other share: 0% (0/6 lesson lines)"
assert_out_contains "stats reports the no-new-lessons count" "No new lessons: 1"
if grep -Fq "#43" "$TMP_ROOT/last.out"; then
  no "stats skips closed issues without a [PLAN]" "stdout lists #43"
else
  ok "stats skips closed issues without a [PLAN]"
fi

: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow stats --limit passes the limit to gh" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --limit 2
assert_log_contains "stats forwards --limit" "issue list --state closed --limit 2"

: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow stats --json prints parseable JSON" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --json
if python3 - "$TMP_ROOT/last.out" <<'PY'
import json
import sys

payload = json.load(open(sys.argv[1], encoding="utf-8"))
issues = {row["number"]: row for row in payload["issues"]}
summary = payload["summary"]
assert 43 not in issues, issues
assert issues[40]["lead_time_seconds"] == 14400, issues[40]
assert issues[40]["review_rounds"] == 1, issues[40]
assert issues[40]["first_pass_approved"] is True, issues[40]
assert issues[40]["implementer_model"] == "deepseek-v4.1-flash", issues[40]
assert issues[40]["lesson_kinds"] == ["lint", "test"], issues[40]
assert issues[41]["review_rounds"] == 2, issues[41]
assert issues[41]["first_pass_approved"] is False, issues[41]
assert issues[41]["implementer_model"] == "gemini-4-hydrogen", issues[41]
assert issues[41]["lesson_kinds"] == ["docs", "issue", "skill"], issues[41]
assert issues[42]["first_pass_approved"] is None, issues[42]
assert issues[42]["no_new_lessons"] is True, issues[42]
assert issues[44]["first_pass_approved"] is True, issues[44]
assert issues[44]["implementer_model"] == "deepseek-v4.1-flash", issues[44]
assert issues[44]["lesson_kinds"] == ["docs", "issue", "test"], issues[44]
assert summary["median_lead_time_seconds"] == 12600, summary
assert summary["first_pass_approval"]["approved"] == 2, summary
assert summary["first_pass_approval"]["reviewed"] == 3, summary
assert set(summary["first_pass_by_implementer"]) == {"deepseek-v4.1-flash", "gemini-4-hydrogen"}, summary
assert summary["first_pass_by_implementer"]["deepseek-v4.1-flash"]["reviewed"] == 2, summary
assert abs(summary["first_pass_by_implementer"]["deepseek-v4.1-flash"]["rate"] - 1.0) < 1e-9, summary
assert summary["first_pass_by_implementer"]["gemini-4-hydrogen"]["rate"] == 0.0, summary
assert summary["lesson_lines"] == 6, summary
assert summary["lesson_kind_tags"] == {"docs": 2, "issue": 2, "lint": 1, "skill": 1, "test": 2}, summary
assert summary["lesson_categories"]["shift_left"] == 3, summary
assert summary["lesson_categories"]["skill"] == 1, summary
assert summary["lesson_categories"]["docs_memory"] == 1, summary
assert summary["lesson_categories"]["issue"] == 1, summary
assert summary["lesson_categories"]["other"] == 0, summary
assert abs(summary["shift_left_share"] - 0.5) < 1e-9, summary
assert abs(summary["skill_share"] - 1.0 / 6) < 1e-9, summary
assert abs(summary["docs_memory_share"] - 1.0 / 6) < 1e-9, summary
assert abs(summary["issue_share"] - 1.0 / 6) < 1e-9, summary
assert summary["other_share"] == 0.0, summary
assert summary["no_new_lessons"] == 1, summary
PY
then
  ok "stats --json reports the expected per-issue and aggregate fields"
else
  no "stats --json reports the expected per-issue and aggregate fields" "$(head -c 500 "$TMP_ROOT/last.out")"
fi

: > "$TMP_ROOT/last.out"
expect_exit 1 "gh-issue-workflow stats exits 1 when gh fails" \
  run_in "$repo_iw" env AWK_GH_FAIL_ISSUE_LIST=1 "$ISSUE_WORKFLOW" stats
if [ -s "$TMP_ROOT/last.out" ]; then
  no "stats prints no partial table when gh fails" "stdout: $(head -c 200 "$TMP_ROOT/last.out")"
else
  ok "stats prints no partial table when gh fails"
fi
if grep -Fq 'Cannot list closed issues' "$TMP_ROOT/last.err"; then
  ok "stats names the gh failure"
else
  no "stats names the gh failure" "stderr: $(last_error)"
fi

expect_exit 1 "gh-issue-workflow stats rejects --limit 0" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --limit 0

# --- stats --repo and the per-row --json fields ----------------------------

: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow stats --repo passes the repository to gh" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --repo deji/x
assert_log_contains "stats --repo reaches gh as -R deji/x" "issue list -R deji/x --state closed --limit 50"

: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow stats --repo=owner/name passes the repository to gh" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --repo=deji/y
assert_log_contains "stats --repo= reaches gh as -R deji/y" "issue list -R deji/y --state closed"

: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow stats without --repo sends no -R" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats
assert_log_lacks "stats without --repo sends no -R" " -R "

: > "$AWK_GH_LOG"
expect_exit 1 "gh-issue-workflow stats rejects a malformed --repo" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --repo "not a repo"
assert_log_lacks "stats rejects a malformed --repo before calling gh" "issue list"
if grep -Fq 'must be <owner/name>' "$TMP_ROOT/last.err"; then
  ok "stats names the malformed --repo"
else
  no "stats names the malformed --repo" "stderr: $(last_error)"
fi

expect_exit 1 "gh-issue-workflow stats rejects --repo= with no value" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --repo=
expect_exit 1 "gh-issue-workflow stats rejects --repo with no value" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --repo

cat > "$TMP_ROOT/stats-fields-issues.json" <<'JSON'
[
  {
    "number": 50,
    "title": "Upgrade agent-workflow-kit in agent-evals",
    "closedAt": "2026-02-01T04:00:00Z",
    "comments": [
      {"createdAt": "2026-02-01T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-02-01T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: `opencode` (`opencode-go/deepseek-v4.1-flash`, effort: `High`)_\n\nimpl"},
      {"createdAt": "2026-02-01T02:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `claude` (`claude-opus-5-5`)_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 0"},
      {"createdAt": "2026-02-01T01:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `grok` (`grok-4.7`)_\n\nPass 1 (`CHANGES_REQUESTED`): needs a test\n\nPass 2\nVerdict: APPROVED\nImportant: 0 · Nits: 0"}
    ]
  },
  {
    "number": 51,
    "title": "Fix stats parsing",
    "closedAt": "2026-02-02T04:00:00Z",
    "comments": [
      {"createdAt": "2026-02-02T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-02-02T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: `claude` (`claude-opus-5-5-medium`)_\n\nimpl"},
      {"createdAt": "2026-02-02T01:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `claude` (`claude-opus-5-5`)_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 0"}
    ]
  },
  {
    "number": 52,
    "title": "Kit rollout to the remaining repos",
    "closedAt": "2026-02-03T04:00:00Z",
    "comments": [
      {"createdAt": "2026-02-03T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-02-03T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimpl"},
      {"createdAt": "2026-02-03T01:00:00Z", "body": "## [REVIEW]\n\n_Contributor: human_\n\nRound 1 notes, no verdict yet.\nSelf-review: looks fine"},
      {"createdAt": "2026-02-03T02:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `claude` (`claude-opus-5-5`)_\n\nRound 3 check\nVerdict: APPROVED\nImportant: 0 · Nits: 0"}
    ]
  },
  {
    "number": 53,
    "title": "Add --repo to stats",
    "closedAt": "2026-02-04T04:00:00Z",
    "comments": [
      {"createdAt": "2026-02-04T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-02-04T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: `antigravity` (`gemini-4-hydrogen`)_\n\nimpl"},
      {"createdAt": "2026-02-04T01:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `claude` (`claude-opus-5-5`)_\n\nRound 1: APPROVED with nits\nImportant: 0 · Nits: 1\n\nRound 2: re-checked\nVerdict: APPROVED\nImportant: 0 · Nits: 0"}
    ]
  },
  {
    "number": 54,
    "title": "Migrate agent-workflow-kit consumers",
    "closedAt": "2026-02-05T04:00:00Z",
    "comments": [
      {"createdAt": "2026-02-05T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"}
    ]
  },
  {
    "number": 55,
    "title": "Summarised review with no round markers",
    "closedAt": "2026-02-06T04:00:00Z",
    "comments": [
      {"createdAt": "2026-02-06T00:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
      {"createdAt": "2026-02-06T00:30:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: `claude` (`claude-opus-5-5`)_\n\nimpl"},
      {"createdAt": "2026-02-06T01:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `antigravity` (`gemini-4-neon`)_\n\nAPPROVED after one round. The first review asked for changes; all were fixed."}
    ]
  }
]
JSON

export AWK_GH_ISSUE_LIST_JSON="$TMP_ROOT/stats-fields-issues.json"
: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow stats --json --repo prints the per-row fields" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" stats --json --repo deji/x
assert_log_contains "stats --json --repo reaches gh as -R deji/x" "issue list -R deji/x --state closed --limit 50"

python3 - "$TMP_ROOT/last.out" > "$TMP_ROOT/stats-fields.checks" <<'PY'
import json
import sys

results = []


def check(label, actual, expected):
    # type() too, so True never passes for 1 and None never for "<missing>".
    if type(actual) is type(expected) and actual == expected:
        results.append(("PASS", label, ""))
    else:
        results.append(
            ("FAIL", label, "expected %r, got %r" % (expected, actual))
        )


try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        payload = json.load(handle)
    rows = {row["number"]: row for row in payload["issues"]}
except (OSError, ValueError, KeyError, TypeError) as exc:
    print("FAIL|stats --json output parses|%s" % exc)
    sys.exit(0)

EXPECTED = {
    50: {
        "implementer_effort": "high",
        "reviewer_model": "grok-4.7",
        "self_review": False,
        "chore": True,
        "rounds_from_text": 2,
        "round1_verdict": "CHANGES REQUESTED",
        "review_unclear": False,
    },
    51: {
        "implementer_effort": "medium",
        "reviewer_model": "claude-opus-5-5",
        "self_review": True,
        "chore": False,
        "rounds_from_text": None,
        "round1_verdict": None,
        "review_unclear": False,
    },
    52: {
        "implementer_effort": None,
        "reviewer_model": None,
        "self_review": True,
        "chore": True,
        "rounds_from_text": 3,
        "round1_verdict": None,
        "review_unclear": True,
    },
    53: {
        "implementer_effort": None,
        "reviewer_model": "claude-opus-5-5",
        "self_review": False,
        "chore": False,
        "rounds_from_text": 2,
        "round1_verdict": "APPROVED",
        "review_unclear": False,
    },
    54: {
        "implementer_effort": None,
        "reviewer_model": None,
        "self_review": False,
        "chore": True,
        "rounds_from_text": None,
        "round1_verdict": None,
        "review_unclear": False,
    },
    55: {
        "implementer_effort": None,
        "reviewer_model": "gemini-4-neon",
        "self_review": False,
        "chore": False,
        "rounds_from_text": None,
        "round1_verdict": None,
        "review_unclear": True,
    },
}
for number in sorted(EXPECTED):
    row = rows.get(number, {})
    for name, expected in EXPECTED[number].items():
        check(
            "stats --json #%d %s is %r" % (number, name, expected),
            row.get(name, "<missing>"),
            expected,
        )

for status, label, detail in results:
    print("%s|%s|%s" % (status, label, detail))
PY

if [ ! -s "$TMP_ROOT/stats-fields.checks" ]; then
  no "stats --json per-row field checks ran" "the checker printed nothing"
fi
while IFS='|' read -r _field_status _field_label _field_detail; do
  if [ "$_field_status" = "PASS" ]; then
    ok "$_field_label"
  else
    no "$_field_label" "$_field_detail"
  fi
done < "$TMP_ROOT/stats-fields.checks"

unset AWK_GH_ISSUE_LIST_JSON

# --- UI evidence enabled through the environment override ------------------

printf 'synthetic-before-bytes\n' > "$TMP_ROOT/before.png"
printf 'synthetic-after-bytes\n' > "$TMP_ROOT/after.png"

evidence_root="$TMP_ROOT/evidence"
mkdir -p "$evidence_root"
run_in "$evidence_root" git init -q . || exit 1
run_in "$evidence_root" git config user.name "Fixture Human" || exit 1
run_in "$evidence_root" git config user.email "human@example.com" || exit 1
printf 'base\n' > "$evidence_root/README"
run_in "$evidence_root" git add README || exit 1
run_in "$evidence_root" git commit -q --no-verify -m "base" || exit 1
run_in "$evidence_root" git branch -M main || exit 1

# A clean feature branch compared against a custom default branch (trunk) is
# still detected as a UI change; without it before-shot would fail open.
branch_root="$TMP_ROOT/branch-evidence"
mkdir -p "$branch_root"
run_in "$branch_root" git init -q . || exit 1
run_in "$branch_root" git config user.name "Fixture Human" || exit 1
run_in "$branch_root" git config user.email "human@example.com" || exit 1
run_in "$branch_root" git checkout -q -b trunk || exit 1
printf 'base\n' > "$branch_root/README" || exit 1
run_in "$branch_root" git add README || exit 1
run_in "$branch_root" git commit -q --no-verify -m "base on trunk" || exit 1
run_in "$branch_root" git checkout -q -b feature || exit 1
mkdir -p "$branch_root/src/ui"
printf 'changed\n' > "$branch_root/src/ui/Screen.kt"
run_in "$branch_root" git add src/ui/Screen.kt || exit 1
run_in "$branch_root" git commit -q --no-verify -m "feat: change the screen" || exit 1

expect_fail "before-shot detects a UI change against a custom trunk branch" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_UI_EVIDENCE_ROOT="$branch_root" AWK_UI_EVIDENCE_PLAN="UI evidence: before-and-after" \
  "$ISSUE_WORKFLOW" before-shot 11 --attach "$TMP_ROOT/before.png#Before: old screen"

expect_fail "gh-issue-workflow fails closed on an invalid UI_PATH_REGEX" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='[unterminated' \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY

UI evidence: none" --agent t3-code --model gemini-4-neon

expect_fail "UI evidence enabled: a plan without a UI evidence line is rejected" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY" \
  --agent t3-code --model gemini-4-neon --effort high

expect_ok "UI evidence enabled: before-shot records a UI evidence: none decision" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_UI_EVIDENCE_ROOT="$evidence_root" AWK_UI_EVIDENCE_PLAN="UI evidence: none" \
  "$ISSUE_WORKFLOW" before-shot 8 --attach "$TMP_ROOT/before.png#Before: old screen"

expect_ok "UI evidence enabled: before-shot registers the pre-change screenshot" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_UI_EVIDENCE_ROOT="$evidence_root" AWK_UI_EVIDENCE_PLAN="UI evidence: before-and-after" \
  "$ISSUE_WORKFLOW" before-shot 7 --attach "$TMP_ROOT/before.png#Before: old screen"

: > "$AWK_GH_LOG"
expect_ok "UI evidence enabled: testing comment uploads Before+After with attribution" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_UI_EVIDENCE_ROOT="$evidence_root" AWK_UI_EVIDENCE_PLAN="UI evidence: before-and-after" \
  "$ISSUE_WORKFLOW" comment 7 testing "Verified on the emulator." \
  --attach "$TMP_ROOT/after.png#After: new screen" \
  --attach "$TMP_ROOT/before.png#Before: old screen" \
  --agent t3-code --model gemini-4-neon --effort high
assert_log_contains "UI evidence enabled: testing comment records the contributed attribution" \
  '_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_'
assert_log_contains "UI evidence enabled: testing comment forwards an attachment" "--attach"

: > "$AWK_GH_LOG"
expect_fail "UI evidence enabled: testing comment without the After shot is rejected" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_UI_EVIDENCE_ROOT="$evidence_root" AWK_UI_EVIDENCE_PLAN="UI evidence: before-and-after" \
  "$ISSUE_WORKFLOW" comment 7 testing "Only the before shot." \
  --attach "$TMP_ROOT/before.png#Before: old screen" \
  --agent t3-code --model gemini-4-neon
assert_log_lacks "UI evidence enabled: missing After shot never reaches gh" "issue comment"

: > "$AWK_GH_LOG"
expect_fail "UI evidence enabled: an unknown before screenshot is rejected" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_UI_EVIDENCE_ROOT="$evidence_root" AWK_UI_EVIDENCE_PLAN="UI evidence: before-and-after" \
  "$ISSUE_WORKFLOW" comment 7 testing "A different before shot." \
  --attach "$TMP_ROOT/after.png#After: new screen" \
  --attach "$TMP_ROOT/after.png#Before: different screen" \
  --agent t3-code --model gemini-4-neon
assert_log_lacks "UI evidence enabled: mismatched Before shot never reaches gh" "issue comment"

# A screenshot inside the evidence root is still in-repo even when the caller
# reaches it through a symlinked path (macOS /tmp -> /private/tmp and friends).
evidence_link="$TMP_ROOT/evidence-link"
ln -sfn "$evidence_root" "$evidence_link"
printf 'synthetic-in-repo-bytes\n' > "$evidence_root/inside.png"
: > "$AWK_GH_LOG"
expect_fail "UI evidence enabled: an in-repo screenshot is rejected through a symlinked path" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_UI_EVIDENCE_ROOT="$evidence_link" AWK_UI_EVIDENCE_PLAN="UI evidence: before-and-after" \
  "$ISSUE_WORKFLOW" comment 7 testing "Emulator verified." \
  --attach "$evidence_link/inside.png#Before: inside the evidence root" \
  --agent t3-code --model gemini-4-neon

# A failed plan lookup must not silently disable the UI gate.
expect_fail "UI evidence enabled: testing fails closed when gh issue view fails" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_GH_FAIL_ISSUE_VIEW=1 AWK_UI_EVIDENCE_ROOT="$evidence_root" \
  "$ISSUE_WORKFLOW" comment 9 testing "Verified on the emulator." \
  --agent t3-code --model gemini-4-neon

expect_fail "UI evidence enabled: testing fails closed without a plan line or receipt" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_UI_EVIDENCE_ROOT="$evidence_root" AWK_UI_EVIDENCE_PLAN="Plan body without a decision." \
  "$ISSUE_WORKFLOW" comment 10 testing "Verified on the emulator." \
  --agent t3-code --model gemini-4-neon

# A local receipt that recorded mode=none is enough even when gh cannot answer.
expect_ok "UI evidence enabled: a mode=none receipt lets testing proceed when gh fails" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ENABLED=true AWK_UI_PATH_REGEX='^src/ui/' \
  AWK_GH_FAIL_ISSUE_VIEW=1 AWK_UI_EVIDENCE_ROOT="$evidence_root" \
  "$ISSUE_WORKFLOW" comment 8 testing "No emulator UI was exercised." \
  --agent t3-code --model gemini-4-neon

# A plan that declares before-and-after is verified even when UI evidence is
# disabled for the repository: the declaration, not the mode, is the promise.
expect_fail "a plan that asks for before-and-after is enforced in a disabled repository" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_PLAN="UI evidence: before-and-after" \
  AWK_UI_EVIDENCE_ROOT="$evidence_root" \
  "$ISSUE_WORKFLOW" comment 8 testing "Emulator verified." --agent t3-code --model gemini-4-neon

# --- issue verification ---------------------------------------------------

cat > "$TMP_ROOT/issue-complete.json" <<'JSON'
{"number":6,"title":"[t3-code] Add the issue workflow","state":"OPEN","comments":[
{"body":"## [PLAN]\n\n_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_\n\nplan body"},
{"body":"## [IMPLEMENTATION]\n\n_Contributor: `opencode` (`deepseek-v4.1-flash`, effort: `high`)_\n\nimplementation body"},
{"body":"## [TESTING]\n\n_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_\n\ntesting body"},
{"body":"## [REVIEW]\n\n_Contributor: `grok` (`grok-4.7`, effort: `high`)_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 1"},
{"body":"## [LESSONS]\n\n_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_\n\n- The stage gate was untested. Encoded: test — scripts/test-workflow.sh stage gate"}]}
JSON

cat > "$TMP_ROOT/issue-incomplete.json" <<'JSON'
{"number":6,"title":"[t3-code] Add the issue workflow","state":"OPEN","comments":[
{"body":"## [PLAN]\n\n_Contributor: human_\n\nplan body"},
{"body":"## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimplementation body"},
{"body":"## [REVIEW]\n\n_Contributor: human_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 1"}]}
JSON

cat > "$TMP_ROOT/issue-stuffed-single.json" <<'JSON'
{"number":6,"title":"[t3-code] Add the issue workflow","state":"OPEN","comments":[
{"body":"## [PLAN]\n\n_Contributor: human_\n\n## [IMPLEMENTATION]\n\n## [TESTING]\n\n## [REVIEW]"}]}
JSON

cat > "$TMP_ROOT/issue-unattributed.json" <<'JSON'
{"number":6,"title":"[t3-code] Add the issue workflow","state":"OPEN","comments":[
{"body":"## [PLAN]\n\nplan body without contributor"},
{"body":"## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimplementation body"},
{"body":"## [TESTING]\n\n_Contributor: human_\n\ntesting body"},
{"body":"## [REVIEW]\n\n_Contributor: human_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 1"}]}
JSON

export AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-complete.json"
expect_ok "gh-issue-workflow verify passes when all five attributed stage comments exist" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-incomplete.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify fails when a stage is missing" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-stuffed-single.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects a single comment stuffing several stage headings" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-unattributed.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects a stage comment missing a _Contributor: line" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" verify 6

# --- lifecycle order: stages in sequence, plan before the first commit -------

cat > "$TMP_ROOT/issue-ordered.json" <<'JSON'
{"number":6,"title":"[t3-code] Add the issue workflow","state":"OPEN","comments":[
{"createdAt":"2026-01-01T10:00:00Z","body":"## [PLAN]\n\n_Contributor: human_\n\nplan"},
{"createdAt":"2026-01-01T11:00:00Z","body":"## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimpl"},
{"createdAt":"2026-01-01T12:00:00Z","body":"## [TESTING]\n\n_Contributor: human_\n\ntest"},
{"createdAt":"2026-01-01T13:00:00Z","body":"## [REVIEW]\n\n_Contributor: human_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 1"},
{"createdAt":"2026-01-01T14:00:00Z","body":"## [LESSONS]\n\n_Contributor: human_\n\n- Guard the order. Encoded: test — scripts/test-workflow.sh stage order"}]}
JSON

# [REVIEW] only 30 s before [TESTING]: stage times share GitHub's clock, so
# no skew allowance may hide it.
cat > "$TMP_ROOT/issue-review-first.json" <<'JSON'
{"number":6,"title":"[t3-code] Add the issue workflow","state":"OPEN","comments":[
{"createdAt":"2026-01-01T10:00:00Z","body":"## [PLAN]\n\n_Contributor: human_\n\nplan"},
{"createdAt":"2026-01-01T11:00:00Z","body":"## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimpl"},
{"createdAt":"2026-01-01T12:00:30Z","body":"## [TESTING]\n\n_Contributor: human_\n\ntest"},
{"createdAt":"2026-01-01T12:00:00Z","body":"## [REVIEW]\n\n_Contributor: human_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 1"},
{"createdAt":"2026-01-01T14:00:00Z","body":"## [LESSONS]\n\n_Contributor: human_\n\n- Guard the order. Encoded: test — scripts/test-workflow.sh stage order"}]}
JSON

# Implementation before the plan, with [TESTING] missing its timestamp.
cat > "$TMP_ROOT/issue-partial-times.json" <<'JSON'
{"number":6,"title":"[t3-code] Add the issue workflow","state":"OPEN","comments":[
{"createdAt":"2026-01-01T10:00:00Z","body":"## [PLAN]\n\n_Contributor: human_\n\nplan"},
{"createdAt":"2026-01-01T09:59:00Z","body":"## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimpl"},
{"body":"## [TESTING]\n\n_Contributor: human_\n\ntest"},
{"createdAt":"2026-01-01T13:00:00Z","body":"## [REVIEW]\n\n_Contributor: human_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 1"},
{"createdAt":"2026-01-01T14:00:00Z","body":"## [LESSONS]\n\n_Contributor: human_\n\n- Guard the order. Encoded: test — scripts/test-workflow.sh stage order"}]}
JSON

run_in "$repo_iw" env GIT_AUTHOR_DATE="2026-01-01T10:30:00Z" git commit -q --no-verify --allow-empty \
  -m "feat: after the plan" -m "Refs #6" || exit 1
# Another issue's commit must not count for #6 (#60 is not #6).
run_in "$repo_iw" env GIT_AUTHOR_DATE="2025-12-01T00:00:00Z" git commit -q --no-verify --allow-empty \
  -m "feat: unrelated" -m "Refs #60" || exit 1
# Prose mentioning "Refs #6" mid-line is not a reference.
run_in "$repo_iw" env GIT_AUTHOR_DATE="2025-12-02T00:00:00Z" git commit -q --no-verify --allow-empty \
  -m "test: reject a Refs #6 commit made before the plan" || exit 1
# Neither is a stash.
run_in "$repo_iw" sh -c 'echo stash > stash-me.txt && git add stash-me.txt && GIT_AUTHOR_DATE="2025-12-03T00:00:00Z" git stash push -q -m "$(printf "wip\n\nRefs #6")"' || exit 1

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-ordered.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify passes stages in order with the plan before the first commit" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ROOT="$repo_iw" "$ISSUE_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-first.json"
export AWK_GH_ISSUE_JSON
# Stage-order cases run against a repo with no Refs commits, so only the
# stage order can fail them.
repo_order=$(new_repo stage-order-only) || exit 1
expect_fail "gh-issue-workflow verify rejects a [REVIEW] posted 30 s before [TESTING]" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ROOT="$repo_order" "$ISSUE_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-partial-times.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify checks stage order even when one stage lacks a timestamp" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ROOT="$repo_order" "$ISSUE_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-ordered.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify fails closed when the evidence root is not a git repository" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ROOT="$TMP_ROOT" "$ISSUE_WORKFLOW" verify 6

# --- [LESSONS]: the fifth stage and its content rule ------------------------

repo_lessons=$(new_repo lessons-stage) || exit 1
repo_lessons_optout=$(new_repo lessons-opt-out) || exit 1
# The opt-out is read from that repository's own config, which needs the script
# to live there: REPO_ROOT is derived from the script's own path.
cp -R "$REPO_ROOT/scripts" "$repo_lessons_optout/scripts"
printf 'LESSONS_REQUIRED="false"\n' >> "$repo_lessons_optout/.agent-workflow.conf"
OPT_OUT_WORKFLOW="$repo_lessons_optout/scripts/gh-issue-workflow.sh"

# Write a five-stage issue whose [LESSONS] body is the argument.
write_lessons_issue() {
  _wi_path=$1
  _wi_body=$2
  _wi_time=${3:-2026-01-01T14:00:00Z}
  python3 - "$_wi_path" "$_wi_body" "$_wi_time" <<'PY'
import json
import sys

path, lessons, lessons_time = sys.argv[1], sys.argv[2], sys.argv[3]
stages = [
    ("2026-01-01T10:00:00Z", "PLAN", "plan"),
    ("2026-01-01T11:00:00Z", "IMPLEMENTATION", "impl"),
    ("2026-01-01T12:00:00Z", "TESTING", "test"),
    ("2026-01-01T13:00:00Z", "REVIEW", "Verdict: APPROVED\nImportant: 0 · Nits: 1"),
    (lessons_time, "LESSONS", lessons),
]
data = {"number": 6, "title": "[t3-code] Add the issue workflow", "state": "OPEN", "comments": []}
for when, stage, body in stages:
    data["comments"].append(
        {"createdAt": when, "body": "## [%s]\n\n_Contributor: human_\n\n%s" % (stage, body)}
    )
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle)
PY
}

cat > "$TMP_ROOT/issue-no-lessons.json" <<'JSON'
{"number":6,"title":"[t3-code] Add the issue workflow","state":"OPEN","comments":[
{"body":"## [PLAN]\n\n_Contributor: human_\n\nplan"},
{"body":"## [IMPLEMENTATION]\n\n_Contributor: human_\n\nimpl"},
{"body":"## [TESTING]\n\n_Contributor: human_\n\ntest"},
{"body":"## [REVIEW]\n\n_Contributor: human_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 1"}]}
JSON

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-no-lessons.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify requires [LESSONS] by default" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6
if grep -Fq 'comment 6 lessons' "$TMP_ROOT/last.err"; then
  ok "a missing [LESSONS] stage prints how to post it"
else
  no "a missing [LESSONS] stage prints how to post it" "stderr: $(last_error)"
fi

expect_ok "gh-issue-workflow verify accepts four stages when LESSONS_REQUIRED is false" \
  run_in "$repo_lessons_optout" bash "$OPT_OUT_WORKFLOW" verify 6

expect_ok "gh-issue-workflow verify honours AWK_LESSONS_REQUIRED=false" \
  run_in "$repo_lessons" env AWK_LESSONS_REQUIRED=false "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lesson-encoded.json" \
  "- Strict Mode calls updaters twice. Encoded: lint — viewer/eslint.config.js no-restricted-syntax"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lesson-encoded.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a lesson encoded at a lint rule" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lesson-kinds.json" \
  "- The lessons gate needs an offline case. Encoded: test, docs — scripts/test-workflow.sh lessons cases"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lesson-kinds.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts comma-separated lesson kinds" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lessons-empty.json" "We learned a lot this time."
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-empty.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects [LESSONS] with no lesson and no reason" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lessons-bare.json" "No new lessons:"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-bare.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects 'No new lessons:' without a reason" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lessons-none.json" "No new lessons: typo fix"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-none.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a reasoned 'No new lessons'" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

# Reasonable formats: prose that mentions "Encoded:", markdown emphasis or
# code spans, a bulleted "No new lessons", and a follow-up issue on its own.
for lessons_case in \
  "- Fixed the Encoded: parser in verify. Encoded: test — scripts/test-workflow.sh" \
  "- Strict Mode calls updaters twice. **Encoded:** \`lint\` — viewer/eslint.config.js" \
  "- No new lessons: a one-line typo fix" \
  "- The importer needs a schema check. Encoded: issue #12"; do
  write_lessons_issue "$TMP_ROOT/issue-lessons-format.json" "$lessons_case"
  AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-format.json"
  export AWK_GH_ISSUE_JSON
  expect_ok "gh-issue-workflow verify accepts: $lessons_case" \
    run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6
done

write_lessons_issue "$TMP_ROOT/issue-lessons-docs-bold-why.json" \
  "- Release notes must name the migration. Encoded: docs — docs/runbook.md. **Why not further left**: no machine can judge a good note"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-docs-bold-why.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a bold 'Why not further left' with its reason" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lessons-docs-bold-empty.json" \
  "- Release notes must name the migration. Encoded: docs — docs/runbook.md. **Why not further left:**"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-docs-bold-empty.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects a bold 'Why not further left:' with no reason" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lessons-docs.json" \
  "- Release notes must name the migration. Encoded: docs — docs/runbook.md"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-docs.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects a docs-only lesson without a reason" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lessons-docs-why.json" \
  "- Release notes must name the migration. Encoded: docs — docs/runbook.md. why not further left: no machine can judge a good note"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-docs-why.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a docs-only lesson that says why not further left" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lessons-memory-why.json" \
  "- The owner prefers terse reviews. Encoded: memory — personal notes. why not further left: a note for me"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-memory-why.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects a memory-only lesson even with a reason" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6
if grep -Fq 'only in private memory' "$TMP_ROOT/last.err"; then
  ok "a memory-only lesson explains that private memory is invisible to other agents"
else
  no "a memory-only lesson explains that private memory is invisible to other agents" "stderr: $(last_error)"
fi

write_lessons_issue "$TMP_ROOT/issue-lessons-docs-memory-why.json" \
  "- Release notes must name the migration. Encoded: docs, memory — docs/runbook.md. why not further left: no machine can judge a good note"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-docs-memory-why.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a docs, memory lesson that says why not further left" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

write_lessons_issue "$TMP_ROOT/issue-lessons-skill-memory.json" \
  "- Share the rule with every agent. Encoded: skill, memory — t3-cheap-workers/SKILL.md"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-skill-memory.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a skill, memory lesson" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

# [LESSONS] is the last stage, so it may not precede [REVIEW].
write_lessons_issue "$TMP_ROOT/issue-lessons-early.json" \
  "- Guard the order. Encoded: test — scripts/test-workflow.sh stage order" \
  "2026-01-01T12:30:00Z"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-lessons-early.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects [LESSONS] posted before [REVIEW]" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-no-lessons.json"
export AWK_GH_ISSUE_JSON
: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow close refuses an issue without [LESSONS]" \
  run_in "$repo_lessons" "$ISSUE_WORKFLOW" close 6
assert_log_lacks "gh-issue-workflow close does not close without [LESSONS]" "issue close"

run_in "$repo_iw" env GIT_AUTHOR_DATE="2026-01-01T09:00:00Z" git commit -q --no-verify --allow-empty \
  -m "feat: implemented before planning" -m "Refs #6" || exit 1
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-ordered.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects a Refs commit authored before the [PLAN]" \
  run_in "$repo_iw" env AWK_UI_EVIDENCE_ROOT="$repo_iw" "$ISSUE_WORKFLOW" verify 6
# The close tests below expect the last incomplete fixture.
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-unattributed.json"
export AWK_GH_ISSUE_JSON

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow close refuses an incomplete issue" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" close 6
assert_log_lacks "gh-issue-workflow close does not call gh issue close when incomplete" "issue close"

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-complete.json"
export AWK_GH_ISSUE_JSON
: > "$AWK_GH_LOG"
expect_ok "gh-issue-workflow close closes a verified issue" \
  run_in "$repo_iw" "$ISSUE_WORKFLOW" close 6
assert_log_contains "gh-issue-workflow close calls gh issue close" "issue close 6"

# --- coordinator tripwire: a coordinator model delegates implementation ------
#
# A coordinator (COORDINATOR_MODELS, default claude-opus-* gemini-4-neon*)
# plans, delegates and reviews. An [IMPLEMENTATION] stage it posts anyway must
# carry a 'Coordinator-implemented: <reason>' line; --human is exempt, and an
# empty COORDINATOR_MODELS disables the guard.

repo_coord=$(new_repo coordinator-tripwire) || exit 1
repo_coord_off=$(new_repo coordinator-tripwire-off) || exit 1
# The opt-out is read from that repository's own config, so the script must
# live there: REPO_ROOT is derived from the script's own path.
cp -R "$REPO_ROOT/scripts" "$repo_coord_off/scripts"
copy_kit_hooks "$repo_coord_off"
printf 'COORDINATOR_MODELS=""\n' >> "$repo_coord_off/.agent-workflow.conf"
COORD_OFF_WORKFLOW="$repo_coord_off/scripts/gh-issue-workflow.sh"

unset AWK_GH_ISSUE_JSON

: > "$AWK_GH_LOG"
expect_fail "gh-issue-workflow comment refuses a coordinator implementation stage" \
  run_in "$repo_coord" "$ISSUE_WORKFLOW" comment 6 implementation "Changed the harness." \
  --agent claude --model claude-opus-5-5 --effort high
if grep -Fq 'Coordinator-implemented:' "$TMP_ROOT/last.err"; then
  ok "the coordinator refusal names the required line"
else
  no "the coordinator refusal names the required line" "stderr: $(last_error)"
fi
if grep -Fq 't3-cheap-workers' "$TMP_ROOT/last.err"; then
  ok "the coordinator refusal names the skill rule"
else
  no "the coordinator refusal names the skill rule" "stderr: $(last_error)"
fi
assert_log_lacks "the refused coordinator implementation never reaches gh" "issue comment"

expect_ok "gh-issue-workflow comment accepts a coordinator stage with a reasoned exception" \
  run_in "$repo_coord" "$ISSUE_WORKFLOW" comment 6 implementation "Renamed one constant.
Coordinator-implemented: trivial, 12 lines" --agent claude --model claude-opus-5-5 --effort high

expect_fail "gh-issue-workflow comment rejects a 'Coordinator-implemented:' line with no reason" \
  run_in "$repo_coord" "$ISSUE_WORKFLOW" comment 6 implementation "Renamed one constant.
Coordinator-implemented: " --agent claude --model claude-opus-5-5 --effort high

expect_fail "gh-issue-workflow comment refuses a gemini-4-neon implementation stage" \
  run_in "$repo_coord" "$ISSUE_WORKFLOW" comment 6 implementation "Changed the harness." \
  --agent antigravity --model gemini-4-neon-medium --effort medium

expect_ok "gh-issue-workflow comment accepts two spaces after 'Coordinator-implemented:'" \
  run_in "$repo_coord" "$ISSUE_WORKFLOW" comment 6 implementation "Renamed one constant.
Coordinator-implemented:  trivial, 12 lines" --agent claude --model claude-opus-5-5 --effort high

expect_fail "gh-issue-workflow comment rejects 'Coordinator-implemented:' with nothing after it" \
  run_in "$repo_coord" "$ISSUE_WORKFLOW" comment 6 implementation "Renamed one constant.
Coordinator-implemented:" --agent claude --model claude-opus-5-5 --effort high

expect_ok "gh-issue-workflow comment accepts a cheap implementer without the line" \
  run_in "$repo_coord" "$ISSUE_WORKFLOW" comment 6 implementation "Implemented by a worker." \
  --agent opencode2 --model deepseek-v4.1-flash --effort high

expect_ok "gh-issue-workflow comment still lets a coordinator post the plan stage" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ENABLED=false \
  "$ISSUE_WORKFLOW" comment 6 plan "$PLAN_BODY" \
  --agent claude --model claude-opus-5-5 --effort high

expect_ok "an empty COORDINATOR_MODELS disables the comment tripwire" \
  run_in "$repo_coord_off" "$COORD_OFF_WORKFLOW" comment 6 implementation \
  "No tripwire in this repository." --agent claude --model claude-opus-5-5 --effort high

# An explicit empty environment override disables the tripwire even though the
# repository's own config lists coordinator models.
expect_ok "an empty AWK_COORDINATOR_MODELS disables the comment tripwire" \
  run_in "$repo_coord" env AWK_COORDINATOR_MODELS="" "$ISSUE_WORKFLOW" comment 6 implementation \
  "No tripwire through the environment." --agent claude --model claude-opus-5-5 --effort high

expect_ok "gh-issue-workflow comment exempts --human from the coordinator tripwire" \
  run_in "$repo_coord" "$ISSUE_WORKFLOW" comment 6 implementation "The human did this." --human

# Write a five-stage issue whose [IMPLEMENTATION] comment is the given body and
# contributor line, so verify's model parsing is exercised end to end.
write_impl_issue() {
  _ii_path=$1
  _ii_body=$2
  _ii_contributor=$3
  python3 - "$_ii_path" "$_ii_body" "$_ii_contributor" <<'PY'
import json
import sys

path, impl_body, contributor = sys.argv[1], sys.argv[2], sys.argv[3]
stages = [
    ("2026-01-01T10:00:00Z", "PLAN", "_Contributor: human_", "plan"),
    ("2026-01-01T11:00:00Z", "IMPLEMENTATION", contributor, impl_body),
    ("2026-01-01T12:00:00Z", "TESTING", "_Contributor: human_", "test"),
    ("2026-01-01T13:00:00Z", "REVIEW", "_Contributor: human_", "Verdict: APPROVED\nImportant: 0 · Nits: 1"),
    (
        "2026-01-01T14:00:00Z",
        "LESSONS",
        "_Contributor: human_",
        "- Guard the tripwire. Encoded: test — scripts/test-workflow.sh coordinator cases",
    ),
]
data = {"number": 6, "title": "[t3-code] Add the issue workflow", "state": "OPEN", "comments": []}
for when, stage, contributor_line, body in stages:
    data["comments"].append(
        {"createdAt": when, "body": "## [%s]\n\n%s\n\n%s" % (stage, contributor_line, body)}
    )
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle)
PY
}

coord_contributor='_Contributor: `claude` (`claude-opus-5-5`, effort: `high`)_'
write_impl_issue "$TMP_ROOT/issue-coordinator-impl.json" "Changed the harness." "$coord_contributor"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-coordinator-impl.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects a coordinator [IMPLEMENTATION] from the contributor line" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6
if grep -Fq 'claude-opus-5-5' "$TMP_ROOT/last.err"; then
  ok "the verify refusal names the coordinator model"
else
  no "the verify refusal names the coordinator model" "stderr: $(last_error)"
fi

write_impl_issue "$TMP_ROOT/issue-coordinator-reason.json" \
  "Renamed one constant.
Coordinator-implemented: trivial, 12 lines" "$coord_contributor"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-coordinator-reason.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a coordinator stage with a reasoned exception" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

write_impl_issue "$TMP_ROOT/issue-cheap-impl.json" "Implemented by a worker." \
  '_Contributor: `opencode2` (`deepseek-v4.1-flash`, effort: `high`)_'
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-cheap-impl.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a cheap implementer without the line" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-coordinator-impl.json"
export AWK_GH_ISSUE_JSON
expect_ok "an empty COORDINATOR_MODELS disables the verify tripwire" \
  run_in "$repo_coord_off" env AWK_UI_EVIDENCE_ROOT="$repo_coord_off" \
  bash "$COORD_OFF_WORKFLOW" verify 6

AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-coordinator-impl.json"
export AWK_GH_ISSUE_JSON
expect_ok "an empty AWK_COORDINATOR_MODELS disables the verify tripwire" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" AWK_COORDINATOR_MODELS="" \
  "$ISSUE_WORKFLOW" verify 6

write_impl_issue "$TMP_ROOT/issue-coordinator-two-spaces.json" \
  "Renamed one constant.
Coordinator-implemented:  trivial, 12 lines" "$coord_contributor"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-coordinator-two-spaces.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts two spaces after 'Coordinator-implemented:'" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

write_impl_issue "$TMP_ROOT/issue-coordinator-no-reason.json" \
  "Renamed one constant.
Coordinator-implemented:" "$coord_contributor"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-coordinator-no-reason.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify rejects 'Coordinator-implemented:' with nothing after it" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

# A hand-written contributor line may skip the backticks or vary the model's
# case; verify folds both before matching.
write_impl_issue "$TMP_ROOT/issue-coordinator-bare-contributor.json" "Changed the harness." \
  '_Contributor: claude (claude-opus-5-5)_'
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-coordinator-bare-contributor.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify reads an unbackticked model from the contributor line" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

write_impl_issue "$TMP_ROOT/issue-coordinator-uppercase.json" "Changed the harness." \
  '_Contributor: `claude` (`Claude-Opus-5-5`, effort: `high`)_'
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-coordinator-uppercase.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify matches a coordinator model case-insensitively" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6
if grep -Fq 'Claude-Opus-5-5' "$TMP_ROOT/last.err"; then
  ok "the case-insensitive refusal names the contributor's model as written"
else
  no "the case-insensitive refusal names the contributor's model as written" "stderr: $(last_error)"
fi

write_impl_issue "$TMP_ROOT/issue-human-impl.json" "The human did this." "_Contributor: human_"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-human-impl.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify exempts a human [IMPLEMENTATION]" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

# --- review gate: latest review APPROVED, Important 0, different model ------

write_review_issue() {
  _rv_path=$1
  _rv_impl=$2
  _rv_review_contributor=$3
  _rv_review_body=$4
  python3 - "$_rv_path" "$_rv_impl" "$_rv_review_contributor" "$_rv_review_body" <<'PY'
import json
import sys

path, impl_contributor, review_contributor, review_body = sys.argv[1:5]
stages = [
    ("2026-01-01T10:00:00Z", "PLAN", "_Contributor: human_", "plan"),
    ("2026-01-01T11:00:00Z", "IMPLEMENTATION", impl_contributor, "impl"),
    ("2026-01-01T12:00:00Z", "TESTING", "_Contributor: human_", "test"),
    ("2026-01-01T13:00:00Z", "REVIEW", review_contributor, review_body),
    (
        "2026-01-01T14:00:00Z",
        "LESSONS",
        "_Contributor: human_",
        "- Guard the review gate. Encoded: test — scripts/test-workflow.sh review gate",
    ),
]
data = {"number": 6, "title": "[t3-code] Add the issue workflow", "state": "OPEN", "comments": []}
for when, stage, contributor_line, body in stages:
    data["comments"].append(
        {"createdAt": when, "body": "## [%s]\n\n%s\n\n%s" % (stage, contributor_line, body)}
    )
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle)
PY
}

impl_worker='_Contributor: `opencode` (`deepseek-v4.1-flash`, effort: `high`)_'
review_author='_Contributor: `grok` (`grok-4.7`, effort: `high`)_'

write_review_issue "$TMP_ROOT/issue-review-approved.json" "$impl_worker" "$review_author" \
  "Verdict: APPROVED
Important: 0 · Nits: 1"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-approved.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts an approved non-author review" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

write_review_issue "$TMP_ROOT/issue-review-changes.json" "$impl_worker" "$review_author" \
  "Verdict: CHANGES REQUESTED
Important: 0 · Nits: 2"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-changes.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify refuses a latest review of CHANGES REQUESTED" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6
if grep -Fq 'comment' "$TMP_ROOT/last.err" && grep -Fq 'Verdict: APPROVED' "$TMP_ROOT/last.err"; then
  ok "the review refusal says what to post"
else
  no "the review refusal says what to post" "stderr: $(last_error)"
fi

write_review_issue "$TMP_ROOT/issue-review-important.json" "$impl_worker" "$review_author" \
  "Verdict: APPROVED
Important: 2 · Nits: 0"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-important.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify refuses an APPROVED review with Important > 0" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6
if grep -Fq 'Important: 2' "$TMP_ROOT/last.err"; then
  ok "the Important refusal names the count"
else
  no "the Important refusal names the count" "stderr: $(last_error)"
fi

write_review_issue "$TMP_ROOT/issue-review-same-model.json" "$impl_worker" \
  '_Contributor: `opencode2` (`deepseek-v4.1-flash`, effort: `high`)_' \
  "Verdict: APPROVED
Important: 0 · Nits: 0"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-same-model.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify refuses a review from the implementer model" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6
if grep -Fq 'deepseek-v4.1-flash' "$TMP_ROOT/last.err"; then
  ok "the same-model refusal names the model"
else
  no "the same-model refusal names the model" "stderr: $(last_error)"
fi

write_review_issue "$TMP_ROOT/issue-review-provider.json" \
  '_Contributor: `opencode` (`opencode-go/deepseek-v4.1-flash`, effort: `high`)_' \
  '_Contributor: `grok` (`deepseek-v4.1-flash`)_' \
  "Verdict: APPROVED
Important: 0 · Nits: 0"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-provider.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify refuses a provider-prefixed variant of the implementer model" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

write_review_issue "$TMP_ROOT/issue-review-effort.json" \
  '_Contributor: `antigravity` (`gemini-4-hydrogen-high`, effort: `high`)_' \
  '_Contributor: `claude` (`gemini-4-hydrogen-medium`, effort: `medium`)_' \
  "Verdict: APPROVED
Important: 0 · Nits: 0"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-effort.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify refuses an effort-suffixed variant of the implementer model" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

write_review_issue "$TMP_ROOT/issue-review-provider-other.json" \
  '_Contributor: `opencode` (`opencode-go/deepseek-v4.1-flash`, effort: `high`)_' \
  '_Contributor: `antigravity` (`gemini-4-neon`, effort: `medium`)_' \
  "Verdict: APPROVED
Important: 0 · Nits: 1"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-provider-other.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify accepts a provider-prefixed implementer with another model" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

write_review_issue "$TMP_ROOT/issue-review-impl-no-model.json" \
  '_Contributor: opencode_' "$review_author" \
  "Verdict: APPROVED
Important: 0 · Nits: 0"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-impl-no-model.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify refuses an implementation with no parseable model" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6
if grep -Fq '[IMPLEMENTATION]' "$TMP_ROOT/last.err"; then
  ok "the unparseable-model refusal names the [IMPLEMENTATION] stage"
else
  no "the unparseable-model refusal names the [IMPLEMENTATION] stage" "stderr: $(last_error)"
fi

write_review_issue "$TMP_ROOT/issue-review-review-no-model.json" "$impl_worker" \
  '_Contributor: opencode_' \
  "Verdict: APPROVED
Important: 0 · Nits: 0"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-review-no-model.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify refuses a review with no parseable model" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6
if grep -Fq '[REVIEW]' "$TMP_ROOT/last.err"; then
  ok "the unparseable-model refusal names the [REVIEW] stage"
else
  no "the unparseable-model refusal names the [REVIEW] stage" "stderr: $(last_error)"
fi

write_review_issue "$TMP_ROOT/issue-review-human.json" "$impl_worker" "_Contributor: human_" \
  "Verdict: APPROVED
Important: 0 · Nits: 0"
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-human.json"
export AWK_GH_ISSUE_JSON
expect_ok "gh-issue-workflow verify exempts a human review from the non-author model check" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

# The latest [REVIEW] decides: an older APPROVED does not rescue a newer one.
python3 - "$TMP_ROOT/issue-review-latest.json" <<'PY'
import json
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 6,
            "title": "[t3-code] Add the issue workflow",
            "state": "OPEN",
            "comments": [
                {"createdAt": "2026-01-01T10:00:00Z", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"},
                {"createdAt": "2026-01-01T11:00:00Z", "body": "## [IMPLEMENTATION]\n\n_Contributor: `opencode` (`deepseek-v4.1-flash`)_\n\nimpl"},
                {"createdAt": "2026-01-01T12:00:00Z", "body": "## [TESTING]\n\n_Contributor: human_\n\ntest"},
                {"createdAt": "2026-01-01T13:00:00Z", "body": "## [REVIEW]\n\n_Contributor: `grok` (`grok-4.7`)_\n\nVerdict: APPROVED\nImportant: 0 · Nits: 0"},
                {"createdAt": "2026-01-01T13:30:00Z", "body": "## [REVIEW]\n\n_Contributor: `grok` (`grok-4.7`)_\n\nVerdict: CHANGES REQUESTED\nImportant: 1 · Nits: 0"},
                {"createdAt": "2026-01-01T14:00:00Z", "body": "## [LESSONS]\n\n_Contributor: human_\n\n- Guard the review gate. Encoded: test — scripts/test-workflow.sh review gate"},
            ],
        },
        handle,
    )
PY
AWK_GH_ISSUE_JSON="$TMP_ROOT/issue-review-latest.json"
export AWK_GH_ISSUE_JSON
expect_fail "gh-issue-workflow verify checks the latest [REVIEW], not an older approval" \
  run_in "$repo_coord" env AWK_UI_EVIDENCE_ROOT="$repo_coord" "$ISSUE_WORKFLOW" verify 6

printf '\n== scripts/gh-triage.py ==\n'

repo_triage=$(new_repo triage) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
cp -R "$REPO_ROOT/scripts" "$repo_triage/scripts"
copy_kit_hooks "$repo_triage"
TRIAGE="$repo_triage/scripts/gh-triage.py"

python3 - "$TMP_ROOT/triage-list.json" "$TMP_ROOT/triage-labels.json" <<'PY'
import datetime
import json
import sys

now = datetime.datetime.now(datetime.timezone.utc)
def ts(minutes_ago: int) -> str:
    return (now - datetime.timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")

import os
owner = {"login": os.environ.get("STUB_LOGIN", "deji")}
stranger = {"login": "stranger"}
issues = [
    {
        "number": 10,
        "title": "Planned already",
        "state": "OPEN",
        "createdAt": ts(120),
        "url": "https://github.invalid/example/repo/issues/10",
        "labels": [],
        "author": owner,
        "comments": [{"createdAt": ts(100), "authorAssociation": "OWNER", "body": "## [PLAN]\n\n_Contributor: human_\n\nplan"}],
    },
    {
        "number": 11,
        "title": "Too new",
        "state": "OPEN",
        "createdAt": ts(2),
        "url": "https://github.invalid/example/repo/issues/11",
        "labels": [],
        "author": owner,
        "comments": [],
    },
    {
        "number": 12,
        "title": "Currently triaging",
        "state": "OPEN",
        "createdAt": ts(90),
        "url": "https://github.invalid/example/repo/issues/12",
        "labels": [{"name": "triaging"}],
        "author": owner,
        "comments": [],
    },
    {
        "number": 13,
        "title": "Unanswered needs-info",
        "state": "OPEN",
        "createdAt": ts(80),
        "url": "https://github.invalid/example/repo/issues/13",
        "labels": [{"name": "needs-info"}],
        "author": owner,
        "comments": [
            {"createdAt": ts(70), "authorAssociation": "OWNER", "body": "## [TRIAGE] needs-info\n\nPlease clarify.\n\n_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_"}
        ],
    },
    {
        "number": 14,
        "title": "Answered needs-info",
        "state": "OPEN",
        "createdAt": ts(60),
        "url": "https://github.invalid/example/repo/issues/14",
        "labels": [{"name": "needs-info"}],
        "author": owner,
        "comments": [
            {"createdAt": ts(50), "authorAssociation": "OWNER", "body": "## [TRIAGE] needs-info\n\nPlease clarify.\n\n_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_"},
            {"createdAt": ts(30), "authorAssociation": "OWNER", "body": "Here are the steps and files."},
        ],
    },
    {
        "number": 15,
        "title": "Oldest normal issue",
        "state": "OPEN",
        "createdAt": ts(150),
        "url": "https://github.invalid/example/repo/issues/15",
        "labels": [],
        "author": owner,
        "comments": [],
    },
    {
        "number": 16,
        "title": "Newer priority issue",
        "state": "OPEN",
        "createdAt": ts(30),
        "url": "https://github.invalid/example/repo/issues/16",
        "labels": [{"name": "priority"}],
        "author": owner,
        "comments": [],
    },
    {
        "number": 17,
        "title": "Recurring pattern record",
        "state": "OPEN",
        "createdAt": ts(200),
        "url": "https://github.invalid/example/repo/issues/17",
        "labels": [{"name": "pattern"}],
        "author": owner,
        "comments": [],
    },
    {
        "number": 18,
        "title": "Parked with owner reply",
        "state": "OPEN",
        "createdAt": ts(190),
        "url": "https://github.invalid/example/repo/issues/18",
        "labels": [{"name": "parked"}, {"name": "needs-info"}],
        "author": owner,
        "comments": [
            {"createdAt": ts(50), "authorAssociation": "OWNER", "body": "## [TRIAGE] needs-info\n\nPlease clarify.\n\n_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_"},
            {"createdAt": ts(30), "authorAssociation": "OWNER", "body": "Owner reply after needs-info."},
        ],
    },
    {
        "number": 19,
        "title": "Stranger issue",
        "state": "OPEN",
        "createdAt": ts(145),
        "url": "https://github.invalid/example/repo/issues/19",
        "labels": [],
        "author": stranger,
        "comments": [],
    },
    {
        "number": 20,
        "title": "Owner needs-info with stranger reply",
        "state": "OPEN",
        "createdAt": ts(175),
        "url": "https://github.invalid/example/repo/issues/20",
        "labels": [{"name": "needs-info"}],
        "author": owner,
        "comments": [
            {"createdAt": ts(100), "authorAssociation": "OWNER", "body": "## [TRIAGE] needs-info\n\nPlease clarify.\n\n_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_"},
            {"createdAt": ts(20), "authorAssociation": "NONE", "author": stranger, "body": "Stranger reply should not requeue."},
        ],
    },
    {
        "number": 21,
        "title": "Owner issue with stranger plan",
        "state": "OPEN",
        "createdAt": ts(155),
        "url": "https://github.invalid/example/repo/issues/21",
        "labels": [],
        "author": owner,
        "comments": [
            {"createdAt": ts(100), "authorAssociation": "NONE", "author": stranger, "body": "## [PLAN]\n\n_Contributor: human_\n\nstranger plan"},
        ],
    },
    {
        "number": 22,
        "title": "Trusted guest issue",
        "state": "OPEN",
        "createdAt": ts(170),
        "url": "https://github.invalid/example/repo/issues/22",
        "labels": [],
        "author": {"login": "trusted-guest"},
        "comments": [],
    },
    {
        "number": 23,
        "title": "[claude] Older agent-prefixed issue",
        "state": "OPEN",
        "createdAt": ts(180),
        "url": "https://github.invalid/example/repo/issues/23",
        "labels": [],
        "author": owner,
        "comments": [],
    },
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(issues, handle)
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    json.dump([{"name": "priority"}, {"name": "triaging"}], handle)
PY

export AWK_GH_ISSUE_LIST_JSON="$TMP_ROOT/triage-list.json"
export AWK_GH_LABEL_LIST_JSON="$TMP_ROOT/triage-labels.json"
cp "$repo_triage/.agent-workflow.conf" "$TMP_ROOT/triage-conf.orig"
: > "$AWK_GH_LOG"
expect_ok "gh-triage queue prints eligible issues with priority first" \
  run_in "$repo_triage" "$TRIAGE" queue
assert_log_lacks "gh-triage queue does not recreate existing priority label" "label create priority"
assert_log_lacks "gh-triage queue does not recreate existing triaging label" "label create triaging"
assert_log_contains "gh-triage queue creates missing needs-info label" "label create needs-info"
assert_log_contains "gh-triage queue creates missing parked label" "label create parked"
assert_log_contains "gh-triage queue creates missing pattern label" "label create pattern"
assert_log_contains "gh-triage queue creates missing duplicate label" "label create duplicate"

queue_numbers=$(python3 -c 'import json,sys; print(",".join(str(r["number"]) for r in json.load(open(sys.argv[1]))))' "$TMP_ROOT/last.out")
if [ "$queue_numbers" = "16,21,15" ]; then
  ok "gh-triage queue filters ineligible issues and orders priority, owner-filed, then oldest"
else
  no "gh-triage queue filters ineligible issues and orders priority, owner-filed, then oldest" "got: $queue_numbers"
fi

: > "$AWK_GH_LOG"
expect_ok "gh-triage queue works with an explicit --limit" \
  run_in "$repo_triage" "$TRIAGE" queue --limit 10
queue_all_numbers=$(python3 -c 'import json,sys; print(",".join(str(r["number"]) for r in json.load(open(sys.argv[1]))))' "$TMP_ROOT/last.out")
if [ "$queue_all_numbers" = "16,21,15,14,23" ]; then
  ok "gh-triage queue sorts older agent-prefixed issue after owner-filed eligible issues"
else
  no "gh-triage queue sorts older agent-prefixed issue after owner-filed eligible issues" "got: $queue_all_numbers"
fi
if grep -Fq '"number": 15' "$TMP_ROOT/last.out"; then
  ok "gh-triage queue keeps an issue from the owner"
else
  no "gh-triage queue keeps an issue from the owner" "$(head -c 300 "$TMP_ROOT/last.out")"
fi
assert_out_lacks "gh-triage queue skips an issue from an untrusted author" '"number": 19'
assert_out_lacks "gh-triage queue ignores an untrusted comment when deciding to requeue" '"number": 20'
if grep -Fq '"number": 21' "$TMP_ROOT/last.out"; then
  ok "gh-triage queue ignores a [PLAN] posted by an untrusted author"
else
  no "gh-triage queue ignores a [PLAN] posted by an untrusted author" "$(head -c 300 "$TMP_ROOT/last.out")"
fi
assert_out_lacks "gh-triage queue ignores issues not in TRIAGE_TRUSTED_AUTHORS" '"number": 22'

printf 'TRIAGE_TRUSTED_AUTHORS="trusted-guest"\n' >> "$repo_triage/.agent-workflow.conf"
: > "$AWK_GH_LOG"
expect_ok "gh-triage queue trusts logins in TRIAGE_TRUSTED_AUTHORS" \
  run_in "$repo_triage" "$TRIAGE" queue --limit 10
if grep -Fq '"number": 22' "$TMP_ROOT/last.out"; then
  ok "gh-triage queue includes an issue from TRIAGE_TRUSTED_AUTHORS"
else
  no "gh-triage queue includes an issue from TRIAGE_TRUSTED_AUTHORS" "$(head -c 300 "$TMP_ROOT/last.out")"
fi
cp "$TMP_ROOT/triage-conf.orig" "$repo_triage/.agent-workflow.conf"

# AGENT_LOGINS issues are trusted and sort as agent-filed even without a title prefix.
python3 - "$TMP_ROOT/triage-machine-list.json" <<'PY'
import datetime
import json
import os
import sys

now = datetime.datetime.now(datetime.timezone.utc)
def ts(minutes_ago: int) -> str:
    return (now - datetime.timedelta(minutes=minutes_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")

owner = {"login": os.environ.get("STUB_LOGIN", "deji")}
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump([
        {"number": 41, "title": "Older machine issue without prefix", "state": "OPEN", "createdAt": ts(180),
         "url": "https://github.invalid/example/repo/issues/41", "labels": [], "author": {"login": "FIXTURE-MACHINE"}, "comments": []},
        {"number": 42, "title": "Newer owner issue", "state": "OPEN", "createdAt": ts(60),
         "url": "https://github.invalid/example/repo/issues/42", "labels": [], "author": owner, "comments": []},
        {"number": 43, "title": "Unknown author issue", "state": "OPEN", "createdAt": ts(200),
         "url": "https://github.invalid/example/repo/issues/43", "labels": [], "author": {"login": "stranger"}, "comments": []},
    ], handle)
PY
export AWK_GH_ISSUE_LIST_JSON="$TMP_ROOT/triage-machine-list.json"
printf 'AGENT_LOGINS="fixture-machine"\n' >> "$repo_triage/.agent-workflow.conf"
expect_ok "gh-triage queue trusts AGENT_LOGINS and sorts machine-authored issues after owner-filed" \
  run_in "$repo_triage" "$TRIAGE" queue --limit 10
machine_queue=$(python3 -c 'import json,sys; print(",".join(str(r["number"]) for r in json.load(open(sys.argv[1]))))' "$TMP_ROOT/last.out")
if [ "$machine_queue" = "42,41" ]; then
  ok "gh-triage queue puts owner-filed #42 ahead of older unprefixed machine #41 and drops stranger #43"
else
  no "gh-triage queue puts owner-filed #42 ahead of older unprefixed machine #41 and drops stranger #43" "got: $machine_queue"
fi
export AWK_GH_ISSUE_LIST_JSON="$TMP_ROOT/triage-list.json"
cp "$TMP_ROOT/triage-conf.orig" "$repo_triage/.agent-workflow.conf"

sed 's/^OWNER_LOGIN=".*"$/OWNER_LOGIN=""/' "$TMP_ROOT/triage-conf.orig" > "$repo_triage/.agent-workflow.conf"
: > "$AWK_GH_LOG"
expect_exit 1 "gh-triage queue fails closed when the owner login cannot resolve" \
  run_in "$repo_triage" "$TRIAGE" queue
if grep -Fq "[FAIL]" "$TMP_ROOT/last.err" && grep -Fiq "owner" "$TMP_ROOT/last.err"; then
  ok "gh-triage queue names the unresolved owner login"
else
  no "gh-triage queue names the unresolved owner login" "$(head -c 300 "$TMP_ROOT/last.err")"
fi
assert_log_lacks "gh-triage queue fails closed before creating labels" "label create"
printf '{"owner":{"login":"%s"}}\n' "$STUB_LOGIN" > "$TMP_ROOT/repo-owner.json"
export AWK_GH_REPO_OWNER_JSON="$TMP_ROOT/repo-owner.json"
: > "$AWK_GH_LOG"
expect_ok "gh-triage queue falls back to gh repo view owner when OWNER_LOGIN is empty" \
  run_in "$repo_triage" "$TRIAGE" queue --limit 10
if grep -Fq '"number": 15' "$TMP_ROOT/last.out" && ! grep -Fq '"number": 19' "$TMP_ROOT/last.out"; then
  ok "gh-triage queue applies the resolved owner login"
else
  no "gh-triage queue applies the resolved owner login" "$(head -c 300 "$TMP_ROOT/last.out")"
fi
unset AWK_GH_REPO_OWNER_JSON
cp "$TMP_ROOT/triage-conf.orig" "$repo_triage/.agent-workflow.conf"
unset AWK_GH_ISSUE_LIST_JSON AWK_GH_LABEL_LIST_JSON

python3 - "$TMP_ROOT/triage-parked-list.json" "$TMP_ROOT/triage-parked-timeline.tsv" <<'PY'
import datetime
import json
import sys

now = datetime.datetime.now(datetime.timezone.utc)
def ts(days_ago: int) -> str:
    return (now - datetime.timedelta(days=days_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")

issues = [
    {
        "number": 30,
        "title": "synthetic parked one",
        "state": "OPEN",
        "url": "https://github.invalid/example/repo/issues/30",
        "author": {"login": "example"},
        "labels": [{"name": "parked"}],
        "comments": [
            {"createdAt": ts(5), "authorAssociation": "OWNER", "body": "Reparked after a release.\n\nUnpark when: synthetic newer condition\n"},
            {"createdAt": ts(60), "authorAssociation": "MEMBER", "body": "Parked at first.\n\nUnpark when: synthetic older condition"},
        ],
    },
    {
        "number": 31,
        "title": "synthetic parked two",
        "state": "OPEN",
        "url": "https://github.invalid/example/repo/issues/31",
        "author": {"login": "example"},
        "labels": [{"name": "parked"}],
        "comments": [{"createdAt": ts(10), "authorAssociation": "OWNER", "body": "No condition recorded here."}],
    },
    {
        "number": 32,
        "title": "synthetic not parked",
        "state": "OPEN",
        "url": "https://github.invalid/example/repo/issues/32",
        "labels": [{"name": "bug"}],
        "comments": [],
    },
    {
        "number": 33,
        "title": "synthetic parked with stranger condition",
        "state": "OPEN",
        "url": "https://github.invalid/example/repo/issues/33",
        "author": {"login": "example"},
        "labels": [{"name": "parked"}],
        "comments": [
            {"createdAt": ts(20), "authorAssociation": "OWNER", "body": "Unpark when: synthetic owner condition"},
            {"createdAt": ts(5), "authorAssociation": "NONE", "author": {"login": "stranger"}, "body": "Unpark when: synthetic stranger condition"},
        ],
    },
    {
        "number": 34,
        "title": "synthetic stranger parked title",
        "state": "OPEN",
        "url": "https://github.invalid/example/repo/issues/34",
        "author": {"login": "stranger"},
        "labels": [{"name": "parked"}],
        "comments": [],
    },
]
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(issues, handle)
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    handle.write(f"parked\t{ts(400)}\n")
    handle.write(f"parked\t{ts(40)}\n")
    handle.write(f"bug\t{ts(1)}\n")
PY

export AWK_GH_TIMELINE_TSV="$TMP_ROOT/triage-parked-timeline.tsv"
export AWK_GH_ISSUE_LIST_JSON="$TMP_ROOT/triage-parked-list.json"
: > "$AWK_GH_LOG"
expect_ok "gh-triage parked lists open parked issues with days parked" \
  run_in "$repo_triage" "$TRIAGE" parked
assert_out_contains "gh-triage parked uses the newest parked event" "example/repo#30  parked 40d"
assert_out_contains "gh-triage parked takes the newest Unpark when condition" "Unpark when: synthetic newer condition"
assert_out_contains "gh-triage parked marks an issue with no condition" "no unpark condition"
assert_out_contains "gh-triage parked ignores an untrusted Unpark when comment" "Unpark when: synthetic owner condition"
assert_out_lacks "gh-triage parked never prints an untrusted Unpark when condition" "synthetic stranger condition"
assert_out_lacks "gh-triage parked never prints an untrusted issue title" "synthetic stranger parked title"
assert_out_contains "gh-triage parked marks an untrusted issue title as omitted" "[issue from untrusted author @stranger omitted]"
assert_out_contains "gh-triage parked still prints a trusted issue title" "synthetic parked one"
if grep -Fq "example/repo#32" "$TMP_ROOT/last.out"; then
  no "gh-triage parked excludes issues without the parked label" "stdout lists example/repo#32"
else
  ok "gh-triage parked excludes issues without the parked label"
fi
assert_log_lacks "gh-triage parked does not create labels" "label create"
assert_log_lacks "gh-triage parked does not edit issues" "issue edit"
assert_log_lacks "gh-triage parked does not post comments" "issue comment"

: > "$AWK_GH_LOG"
expect_ok "gh-triage parked --json prints one object per parked issue" \
  run_in "$repo_triage" "$TRIAGE" parked --json
if python3 - "$TMP_ROOT/last.out" <<'PY'
import json
import sys

rows = json.load(open(sys.argv[1]))
by_number = {row["number"]: row for row in rows}
assert len(rows) == 4, rows
assert by_number[34]["title"] == "[issue from untrusted author @stranger omitted]", by_number[34]
assert all(row["repo"] == "example/repo" for row in rows), rows
assert by_number[30]["days_parked"] == 40, by_number[30]
assert by_number[30]["unpark_when"] == "Unpark when: synthetic newer condition", by_number[30]
assert by_number[31]["days_parked"] == 40, by_number[31]
assert by_number[31]["unpark_when"] is None, by_number[31]
assert by_number[33]["unpark_when"] == "Unpark when: synthetic owner condition", by_number[33]
PY
then
  ok "gh-triage parked --json reports days parked and a null condition"
else
  no "gh-triage parked --json reports days parked and a null condition" "$(head -c 300 "$TMP_ROOT/last.out")"
fi

mkdir -p "$TMP_ROOT/parked-rollout"
cat > "$TMP_ROOT/parked-rollout/repos.txt" <<'EOF'
# synthetic rollout list
example/kept main
example/excluded main deploy-doc=docs/deploy.md
EOF
cat > "$TMP_ROOT/parked-rollout/excluded-repos" <<'EOF'
# parked repositories
example/excluded
EOF
: > "$AWK_GH_LOG"
expect_ok "gh-triage parked reads --repos-file and skips excluded-repos" \
  run_in "$repo_triage" "$TRIAGE" parked --repos-file "$TMP_ROOT/parked-rollout/repos.txt"
assert_log_contains "gh-triage parked queries the kept repo" "issue list -R example/kept"
assert_log_lacks "gh-triage parked skips the excluded repo" "example/excluded"

expect_exit 1 "gh-triage parked fails when --repos-file is missing" \
  run_in "$repo_triage" "$TRIAGE" parked --repos-file "$TMP_ROOT/parked-missing-repos"
if grep -Fq "[FAIL]" "$TMP_ROOT/last.err"; then
  ok "gh-triage parked reports a missing repos file as [FAIL]"
else
  no "gh-triage parked reports a missing repos file as [FAIL]" "$(head -c 200 "$TMP_ROOT/last.err")"
fi

: > "$AWK_GH_LOG"
expect_exit 1 "gh-triage parked exits 1 when one repo fails" \
  run_in "$repo_triage" env AWK_GH_FAIL_ISSUE_LIST=1 "$TRIAGE" parked
if grep -Fq "[FAIL] example/repo:" "$TMP_ROOT/last.err"; then
  ok "gh-triage parked names the failing repo"
else
  no "gh-triage parked names the failing repo" "$(head -c 200 "$TMP_ROOT/last.err")"
fi
unset AWK_GH_TIMELINE_TSV AWK_GH_ISSUE_LIST_JSON

python3 - "$TMP_ROOT/triage-search.json" <<'PY'
import json
import os
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(
        [
            {
                "number": 60,
                "title": "Trusted search result",
                "state": "OPEN",
                "url": "https://github.invalid/example/repo/issues/60",
                "author": {"login": os.environ.get("STUB_LOGIN", "deji")},
                "labels": [],
            },
            {
                "number": 61,
                "title": "Stranger search secret",
                "state": "OPEN",
                "url": "https://github.invalid/example/repo/issues/61",
                "author": {"login": "stranger"},
                "labels": [],
            },
            {
                "number": 62,
                "title": "Missing author search secret",
                "state": "OPEN",
                "url": "https://github.invalid/example/repo/issues/62",
                "labels": [],
            },
        ],
        handle,
    )
PY
export AWK_GH_ISSUE_LIST_JSON="$TMP_ROOT/triage-search.json"
: > "$AWK_GH_LOG"
expect_ok "gh-triage search lists trusted issues" \
  run_in "$repo_triage" "$TRIAGE" search keywords
assert_out_contains "gh-triage search keeps a trusted issue" "#60 [OPEN] Trusted search result"
assert_out_lacks "gh-triage search omits an untrusted issue" "Stranger search secret"
assert_out_lacks "gh-triage search omits an issue with no author" "Missing author search secret"
unset AWK_GH_ISSUE_LIST_JSON

python3 - "$TMP_ROOT/triage-ineligible.json" "$TMP_ROOT/triage-answered.json" "$TMP_ROOT/triage-claimed.json" "$TMP_ROOT/triage-parked.json" "$TMP_ROOT/triage-stranger.json" "$TMP_ROOT/triage-owner-stranger-plan.json" <<'PY'
import datetime
import json
import sys

now = datetime.datetime.now(datetime.timezone.utc)
ts = (now - datetime.timedelta(minutes=60)).strftime("%Y-%m-%dT%H:%M:%SZ")

import os
owner = {"login": os.environ.get("STUB_LOGIN", "deji")}
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 13,
            "title": "Unanswered needs-info",
            "state": "OPEN",
            "createdAt": ts,
            "labels": [{"name": "needs-info"}],
            "author": owner,
            "comments": [
                {"createdAt": ts, "authorAssociation": "OWNER", "body": "## [TRIAGE] needs-info\n\nQuestion?\n\n_Contributor: `t3-code` (`gemini-4-neon`)_"}
            ],
        },
        handle,
    )
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 14,
            "title": "Answered needs-info",
            "state": "OPEN",
            "createdAt": ts,
            "labels": [{"name": "needs-info"}],
            "author": owner,
            "comments": [
                {"createdAt": ts, "authorAssociation": "OWNER", "body": "## [TRIAGE] needs-info\n\nQuestion?\n\n_Contributor: `t3-code` (`gemini-4-neon`)_"},
                {"createdAt": ts, "authorAssociation": "OWNER", "body": "Owner reply."},
            ],
        },
        handle,
    )
with open(sys.argv[3], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 14,
            "title": "Answered needs-info",
            "state": "OPEN",
            "createdAt": ts,
            "labels": [{"name": "triaging"}],
            "author": owner,
            "comments": [],
        },
        handle,
    )
with open(sys.argv[4], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 18,
            "title": "Parked with owner reply",
            "state": "OPEN",
            "createdAt": ts,
            "labels": [{"name": "parked"}, {"name": "needs-info"}],
            "author": owner,
            "comments": [
                {"createdAt": ts, "authorAssociation": "OWNER", "body": "## [TRIAGE] needs-info\n\nQuestion?\n\n_Contributor: `t3-code` (`gemini-4-neon`)_"},
                {"createdAt": ts, "authorAssociation": "OWNER", "body": "Owner reply."},
            ],
        },
        handle,
    )
with open(sys.argv[5], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 40,
            "title": "Stranger issue",
            "state": "OPEN",
            "createdAt": ts,
            "labels": [],
            "author": {"login": "stranger"},
            "comments": [],
        },
        handle,
    )
with open(sys.argv[6], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 41,
            "title": "Owner issue with stranger plan",
            "state": "OPEN",
            "createdAt": ts,
            "labels": [],
            "author": owner,
            "comments": [
                {"createdAt": ts, "authorAssociation": "NONE", "author": {"login": "stranger"}, "body": "## [PLAN]\n\n_Contributor: human_\n\nstranger plan"},
            ],
        },
        handle,
    )
PY

export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-ineligible.json"
: > "$AWK_GH_LOG"
expect_exit 2 "gh-triage claim exits 2 on an ineligible issue" \
  run_in "$repo_triage" "$TRIAGE" claim 13
assert_log_lacks "gh-triage claim leaves an ineligible issue unchanged" "issue edit"

export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-parked.json"
: > "$AWK_GH_LOG"
expect_exit 2 "gh-triage claim exits 2 on a parked issue" \
  run_in "$repo_triage" "$TRIAGE" claim 18
assert_log_lacks "gh-triage claim leaves a parked issue unchanged" "issue edit"

export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-stranger.json"
: > "$AWK_GH_LOG"
expect_exit 2 "gh-triage claim exits 2 on an issue from an untrusted author" \
  run_in "$repo_triage" "$TRIAGE" claim 40
assert_log_lacks "gh-triage claim leaves an untrusted issue unchanged" "issue edit"

export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-owner-stranger-plan.json"
: > "$AWK_GH_LOG"
expect_ok "gh-triage claim ignores a [PLAN] posted by an untrusted author" \
  run_in "$repo_triage" "$TRIAGE" claim 41
assert_log_contains "gh-triage claim claims an owner issue despite an untrusted plan" "issue edit 41 --add-label triaging"

python3 - "$TMP_ROOT/triage-view-trusted.json" "$TMP_ROOT/triage-view-stranger.json" <<'PY'
import json
import os
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 50,
            "title": "Owner issue title",
            "body": "Owner issue body.",
            "state": "OPEN",
            "labels": [{"name": "bug"}],
            "author": {"login": os.environ.get("STUB_LOGIN", "deji")},
            "comments": [
                {"author": {"login": os.environ.get("STUB_LOGIN", "deji")}, "authorAssociation": "OWNER", "createdAt": "2026-01-01T10:00:00Z", "body": "Trusted comment body."},
                {"author": {"login": "stranger"}, "authorAssociation": "NONE", "createdAt": "2026-01-01T11:00:00Z", "body": "Stranger comment secret."},
                {"author": {"login": "stranger"}, "createdAt": "2026-01-01T12:00:00Z", "body": "Missing association secret."},
            ],
        },
        handle,
    )
with open(sys.argv[2], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 51,
            "title": "Stranger issue title",
            "body": "Stranger issue body secret.",
            "state": "OPEN",
            "labels": [{"name": "needs-info"}, {"name": "bug"}],
            "author": {"login": "stranger"},
            "comments": [
                {"author": {"login": "stranger"}, "authorAssociation": "NONE", "createdAt": "2026-01-01T11:00:00Z", "body": "Stranger untrusted comment secret."},
            ],
        },
        handle,
    )
PY
export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-view-trusted.json"
: > "$AWK_GH_LOG"
expect_ok "gh-triage view prints a trusted issue" \
  run_in "$repo_triage" "$TRIAGE" view 50
assert_out_contains "gh-triage view prints the issue title" "Owner issue title"
assert_out_contains "gh-triage view prints the issue body" "Owner issue body."
assert_out_contains "gh-triage view prints a trusted comment" "Trusted comment body."
assert_out_contains "gh-triage view replaces an untrusted comment body" "[comment from untrusted author @stranger omitted]"
assert_out_lacks "gh-triage view omits an untrusted comment body" "Stranger comment secret."
assert_out_lacks "gh-triage view omits a comment with no association" "Missing association secret."

export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-view-stranger.json"
: > "$AWK_GH_LOG"
expect_exit 2 "gh-triage view exits 2 on an untrusted issue" \
  run_in "$repo_triage" "$TRIAGE" view 51
assert_out_contains "gh-triage view omits an untrusted issue body" "[issue from untrusted author @stranger omitted]"
assert_out_contains "gh-triage view shows an untrusted issue number and labels" "#51 labels: needs-info, bug"
assert_out_lacks "gh-triage view omits an untrusted issue title" "Stranger issue title"
assert_out_lacks "gh-triage view omits an untrusted issue body text" "Stranger issue body secret."
assert_out_lacks "gh-triage view omits an untrusted issue comment" "Stranger untrusted comment secret."

export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-answered.json"
: > "$AWK_GH_LOG"
expect_ok "gh-triage claim claims an answered needs-info issue" \
  run_in "$repo_triage" "$TRIAGE" claim 14
assert_log_contains "gh-triage claim adds triaging" "issue edit 14 --add-label triaging"
assert_log_contains "gh-triage claim removes needs-info" "--remove-label needs-info"

export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-claimed.json"
cat > "$TMP_ROOT/plan-missing.md" <<'MD'
### Goal & fit
Fix the issue.

### Related issues
none
MD
: > "$AWK_GH_LOG"
expect_fail "gh-triage finish ready rejects a plan missing required sections" \
  run_in "$repo_triage" "$TRIAGE" finish ready 14 \
  --body-file "$TMP_ROOT/plan-missing.md" --agent t3-code --model gemini-4-neon --effort high
assert_log_lacks "gh-triage finish ready does not post an incomplete plan" "issue comment"

cat > "$TMP_ROOT/plan-no-prior-art.md" <<'MD'
### Goal & fit
Fix the issue cleanly within the kit architecture.

### Related issues
none

### Files
- scripts/gh-triage.py

### Steps
1. Work on a branch and edit scripts/gh-triage.py.

### Verification
./scripts/test-workflow.sh

### Shift-left guardrail
Add an offline test case in scripts/test-workflow.sh.
MD
: > "$AWK_GH_LOG"
expect_fail "gh-triage finish ready rejects a plan missing ### Prior art" \
  run_in "$repo_triage" "$TRIAGE" finish ready 14 \
  --body-file "$TMP_ROOT/plan-no-prior-art.md" --agent t3-code --model gemini-4-neon --effort high
assert_log_lacks "gh-triage finish ready does not post a plan missing ### Prior art" "issue comment"

cat > "$TMP_ROOT/plan-good.md" <<'MD'
### Goal & fit
Fix the issue cleanly within the kit architecture.

### Related issues
none

### Prior art
none found

### Files
- scripts/gh-triage.py

### Order
1. Work on a branch and edit scripts/gh-triage.py.

### Risks
- Low: a single template and helper change.

### Proof
./scripts/test-workflow.sh

### Shift-left guardrail
Add an offline test case in scripts/test-workflow.sh.
MD
awk '/^### Order$/{skip=1; next} /^### /{skip=0} !skip' \
  "$TMP_ROOT/plan-good.md" > "$TMP_ROOT/plan-no-order.md"
: > "$AWK_GH_LOG"
expect_fail "gh-triage finish ready rejects a plan missing ### Order" \
  run_in "$repo_triage" "$TRIAGE" finish ready 14 \
  --body-file "$TMP_ROOT/plan-no-order.md" --agent t3-code --model gemini-4-neon --effort high
assert_log_lacks "gh-triage finish ready does not post a plan missing ### Order" "issue comment"
if grep -Fq 'plan is missing required section heading(s)' "$TMP_ROOT/last.err"; then
  ok "gh-triage finish ready names the missing section heading itself"
else
  no "gh-triage finish ready names the missing section heading itself" "stderr: $(last_error)"
fi

: > "$AWK_GH_LOG"
expect_ok "gh-triage finish ready posts through gh-issue-workflow.sh and clears triaging" \
  run_in "$repo_triage" "$TRIAGE" finish ready 14 \
  --body-file "$TMP_ROOT/plan-good.md" --agent t3-code --model gemini-4-neon --effort high
assert_log_contains "gh-triage finish ready posts ## [PLAN]" "## [PLAN]"
assert_log_contains "gh-triage finish ready includes contributor attribution" '_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_'
assert_log_contains "gh-triage finish ready removes triaging" "issue edit 14 --remove-label triaging"

# UI evidence enabled: plan must declare UI evidence: before-and-after|none.
: > "$AWK_GH_LOG"
expect_fail "gh-triage finish ready requires UI evidence line when UI_EVIDENCE_ENABLED=true" \
  run_in "$repo_triage" env AWK_UI_EVIDENCE_ENABLED=true "$TRIAGE" finish ready 14 \
  --body-file "$TMP_ROOT/plan-good.md" --agent t3-code --model gemini-4-neon --effort high
assert_log_lacks "gh-triage finish ready does not post when UI evidence line is missing" "issue comment"

cat > "$TMP_ROOT/questions.md" <<'MD'
Which default limit do you prefer?
MD
: > "$AWK_GH_LOG"
expect_ok "gh-triage finish needs-info posts attributed ## [TRIAGE] comment and sets labels" \
  run_in "$repo_triage" "$TRIAGE" finish needs-info 14 \
  --body-file "$TMP_ROOT/questions.md" --agent t3-code --model gemini-4-neon --effort high --rfc
assert_log_contains "gh-triage finish needs-info starts with ## [TRIAGE] needs-info" "## [TRIAGE] needs-info"
assert_log_contains "gh-triage finish needs-info ends with contributor line" '_Contributor: `t3-code` (`gemini-4-neon`, effort: `high`)_'
assert_log_contains "gh-triage finish needs-info adds needs-info and rfc" "--add-label needs-info --add-label rfc"

printf 'Leak sk_live_%s\n' 'abcdefghijklmnopqrstuvwx' > "$TMP_ROOT/secret-triage.md"
: > "$AWK_GH_LOG"
expect_fail "gh-triage finish needs-info scrubber rejects a secret-looking body" \
  run_in "$repo_triage" "$TRIAGE" finish needs-info 14 \
  --body-file "$TMP_ROOT/secret-triage.md" --agent t3-code --model gemini-4-neon
assert_log_lacks "gh-triage finish scrubber blocks gh call on secret body" "issue comment"

cat > "$TMP_ROOT/dup.md" <<'MD'
Same root cause and reproduction steps.
MD
: > "$AWK_GH_LOG"
expect_ok "gh-triage finish duplicate closes the issue as not planned" \
  run_in "$repo_triage" "$TRIAGE" finish duplicate 14 --original 4 \
  --body-file "$TMP_ROOT/dup.md" --agent t3-code --model gemini-4-neon --effort medium
assert_log_contains "gh-triage finish duplicate prefixes Duplicate of #4." "Duplicate of #4."
assert_log_contains "gh-triage finish duplicate adds duplicate label" "--add-label duplicate"
assert_log_contains "gh-triage finish duplicate closes as not planned" "issue close 14 --reason not planned"

: > "$AWK_GH_LOG"
expect_fail "gh-triage finish wontfix fails when the close call fails" \
  run_in "$repo_triage" env AWK_GH_FAIL_ISSUE_CLOSE=1 "$TRIAGE" finish wontfix 14 --prior 4 \
  --body-file "$TMP_ROOT/dup.md" --agent t3-code --model gemini-4-neon --effort medium
assert_log_contains "gh-triage finish wontfix adds wontfix label" "--add-label wontfix"
assert_log_lacks "gh-triage finish wontfix keeps the triaging lock when close fails" "--remove-label triaging"

: > "$AWK_GH_LOG"
expect_ok "gh-triage finish wontfix retry completes after a failed close" \
  run_in "$repo_triage" "$TRIAGE" finish wontfix 14 --prior 4 \
  --body-file "$TMP_ROOT/dup.md" --agent t3-code --model gemini-4-neon --effort medium
if awk '/issue close 14/ {c=NR} /issue edit 14 --remove-label triaging/ {r=NR} END {exit !(c && r && c < r)}' "$AWK_GH_LOG"; then
  ok "gh-triage finish wontfix closes before releasing the triaging lock"
else
  no "gh-triage finish wontfix closes before releasing the triaging lock" "$(tr '\n' '|' < "$AWK_GH_LOG")"
fi

: > "$AWK_GH_LOG"
expect_ok "gh-triage release removes triaging when no plan exists" \
  run_in "$repo_triage" "$TRIAGE" release 14
assert_log_contains "gh-triage release removes triaging" "issue edit 14 --remove-label triaging"

python3 - "$TMP_ROOT/triage-planned.json" <<'PY'
import json
import os
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(
        {
            "number": 14,
            "title": "Already planned",
            "state": "OPEN",
            "labels": [{"name": "triaging"}],
            "author": {"login": os.environ.get("STUB_LOGIN", "deji")},
            "comments": [{"body": "## [PLAN]\n\n_Contributor: human_\n\nplan", "authorAssociation": "OWNER"}],
        },
        handle,
    )
PY
export AWK_GH_ISSUE_JSON="$TMP_ROOT/triage-planned.json"
: > "$AWK_GH_LOG"
expect_exit 2 "gh-triage release skips when a ## [PLAN] already exists" \
  run_in "$repo_triage" "$TRIAGE" release 14
assert_log_lacks "gh-triage release leaves issue unchanged when plan exists" "issue edit"
unset AWK_GH_ISSUE_JSON

printf '\n== .githooks/pre-commit and .githooks/pre-push (NUL-safe diff scan) ==\n'

install_repo_hooks() {
  _h_repo=$1
  mkdir -p "$_h_repo/.githooks"
  cp "$REPO_ROOT/.githooks/commit-msg" "$_h_repo/.githooks/commit-msg"
  cp "$REPO_ROOT/.githooks/pre-commit" "$_h_repo/.githooks/pre-commit"
  cp "$REPO_ROOT/.githooks/pre-push" "$_h_repo/.githooks/pre-push"
  chmod +x "$_h_repo/.githooks/commit-msg" "$_h_repo/.githooks/pre-commit" "$_h_repo/.githooks/pre-push"
}

write_nul_blob() {
  python3 -c 'import sys; sys.stdout.buffer.write(b"x" * 9000 + b"\x00" + sys.argv[1].encode("utf-8") + b"\n")' "$2" > "$1"
}

repo_pc_nul=$(new_repo pre-commit-nul) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
install_repo_hooks "$repo_pc_nul"

# a. Repro from deji/agent-evals#41: a.md has a local home path, b.md has NUL after byte 8000.
printf '/%s/%s\n' 'Users' 'alice' > "$repo_pc_nul/a.md"
write_nul_blob "$repo_pc_nul/b.md" ""
run_in "$repo_pc_nul" git add a.md b.md
expect_fail "pre-commit refuses staged local home path alongside file with NUL after byte 8000" \
  run_in "$repo_pc_nul" sh .githooks/pre-commit
assert_err_contains "pre-commit NUL repro reports local home path refusal" \
  "pre-commit: detected potential secret, private key, token, or private local home path"
run_in "$repo_pc_nul" git reset -q HEAD -- a.md b.md
rm -f "$repo_pc_nul/a.md" "$repo_pc_nul/b.md"

# b. Merge-conflict marker bypass (step 3) alongside NUL after byte 8000.
printf '%s HEAD\n' '<<<<<<<' > "$repo_pc_nul/a.md"
write_nul_blob "$repo_pc_nul/b.md" ""
run_in "$repo_pc_nul" git add a.md b.md
expect_fail "pre-commit refuses staged conflict marker alongside file with NUL after byte 8000" \
  run_in "$repo_pc_nul" sh .githooks/pre-commit
assert_err_contains "pre-commit NUL conflict test reports conflict marker refusal" \
  "pre-commit: detected unresolved Git merge conflict markers"
run_in "$repo_pc_nul" git reset -q HEAD -- a.md b.md
rm -f "$repo_pc_nul/a.md" "$repo_pc_nul/b.md"

# c. Non-synthetic email bypass (step 4b) alongside NUL after byte 8000.
printf '%s@%s.%s\n' 'real' 'person' 'org' > "$repo_pc_nul/a.md"
write_nul_blob "$repo_pc_nul/b.md" ""
run_in "$repo_pc_nul" git add a.md b.md
expect_fail "pre-commit refuses staged non-synthetic email alongside file with NUL after byte 8000" \
  run_in "$repo_pc_nul" sh .githooks/pre-commit
assert_err_contains "pre-commit NUL email test reports non-synthetic email refusal" \
  "pre-commit: detected non-synthetic email address in staged changes:"
run_in "$repo_pc_nul" git reset -q HEAD -- a.md b.md
rm -f "$repo_pc_nul/a.md" "$repo_pc_nul/b.md"

# d. Same-line payload after NUL byte past byte 8000.
_nul_home=$(printf '/%s/%s' 'Users' 'alice')
write_nul_blob "$repo_pc_nul/b.md" "$_nul_home"
run_in "$repo_pc_nul" git add b.md
expect_fail "pre-commit refuses local home path appearing after NUL byte on the same line" \
  run_in "$repo_pc_nul" sh .githooks/pre-commit
assert_err_contains "pre-commit same-line post-NUL test reports local home path refusal" \
  "pre-commit: detected potential secret, private key, token, or private local home path"
run_in "$repo_pc_nul" git reset -q HEAD -- b.md
rm -f "$repo_pc_nul/b.md"

# e. Benign control: NUL after byte 8000 + clean text, plus synthetic email followed by NUL + extra.
python3 -c 'import sys; sys.stdout.buffer.write(b"x" * 9000 + b"\x00clean text\nuser@example.test\x00extra\n")' > "$repo_pc_nul/b.md"
run_in "$repo_pc_nul" git add b.md
expect_ok "pre-commit accepts clean file with NUL after byte 8000 and synthetic email before NUL" \
  run_in "$repo_pc_nul" sh .githooks/pre-commit
run_in "$repo_pc_nul" git reset -q HEAD -- b.md
rm -f "$repo_pc_nul/b.md"

# f. pre-push bypass: commit 00-nul.md (9000 x + NUL) + z-leak.md (local home path) with --no-verify.
#    00-nul.md sorts before z-leak.md so shells that truncate $(...) at NUL drop z-leak.md too.
repo_pp_nul=$(new_repo pre-push-nul) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
install_repo_hooks "$repo_pp_nul"
write_nul_blob "$repo_pp_nul/00-nul.md" ""
printf '/%s/%s\n' 'Users' 'alice' > "$repo_pp_nul/z-leak.md"
run_in "$repo_pp_nul" git add 00-nul.md z-leak.md
run_in "$repo_pp_nul" git commit -q --no-verify -m "test: nul diff bypass" -m "Refs #6"
pp_nul_oid=$(run_in "$repo_pp_nul" git rev-parse HEAD)
pp_zero_oid="0000000000000000000000000000000000000000"
printf 'refs/heads/main %s refs/heads/main %s\n' "$pp_nul_oid" "$pp_zero_oid" > "$TMP_ROOT/pp-nul-refs.txt"
expect_fail "pre-push refuses committed local home path alongside file with NUL after byte 8000" \
  run_in "$repo_pp_nul" sh -c 'sh .githooks/pre-push < "$1"' _ "$TMP_ROOT/pp-nul-refs.txt"
assert_err_contains "pre-push NUL bypass test reports local home path refusal" \
  "pre-push: detected potential secret, private key, token, or private local home path"

# Same-line post-NUL payload in a committed diff also fails pre-push.
repo_pp_nul_inline=$(new_repo pre-push-nul-inline) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
install_repo_hooks "$repo_pp_nul_inline"
write_nul_blob "$repo_pp_nul_inline/b.md" "$_nul_home"
run_in "$repo_pp_nul_inline" git add b.md
run_in "$repo_pp_nul_inline" git commit -q --no-verify -m "test: inline nul bypass" -m "Refs #6"
pp_inline_oid=$(run_in "$repo_pp_nul_inline" git rev-parse HEAD)
printf 'refs/heads/main %s refs/heads/main %s\n' "$pp_inline_oid" "$pp_zero_oid" > "$TMP_ROOT/pp-inline-refs.txt"
expect_fail "pre-push refuses committed local home path after NUL byte on the same line" \
  run_in "$repo_pp_nul_inline" sh -c 'sh .githooks/pre-push < "$1"' _ "$TMP_ROOT/pp-inline-refs.txt"
assert_err_contains "pre-push inline post-NUL test reports local home path refusal" \
  "pre-push: detected potential secret, private key, token, or private local home path"

# Clean commit with 9000 x + NUL + clean text and synthetic email before NUL passes pre-push.
repo_pp_nul_clean=$(new_repo pre-push-nul-clean) || {
  printf 'cannot create a fixture repository\n' >&2
  exit 1
}
install_repo_hooks "$repo_pp_nul_clean"
python3 -c 'import sys; sys.stdout.buffer.write(b"x" * 9000 + b"\x00clean text\nuser@example.test\x00extra\n")' > "$repo_pp_nul_clean/b.md"
run_in "$repo_pp_nul_clean" git add b.md
run_in "$repo_pp_nul_clean" git commit -q --no-verify -m "test: clean nul blob" -m "Refs #6"
pp_clean_oid=$(run_in "$repo_pp_nul_clean" git rev-parse HEAD)
printf 'refs/heads/main %s refs/heads/main %s\n' "$pp_clean_oid" "$pp_zero_oid" > "$TMP_ROOT/pp-clean-refs.txt"
expect_ok "pre-push accepts clean commit with NUL after byte 8000 and synthetic email before NUL" \
  run_in "$repo_pp_nul_clean" sh -c 'sh .githooks/pre-push < "$1"' _ "$TMP_ROOT/pp-clean-refs.txt"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
if [ "$FAIL" -ne 0 ]; then
  exit 1
fi
exit 0
