#!/usr/bin/env bash
# scripts/agent-commit.sh — commit helper for build agents (bots).
#
# A bot commit is never anonymous. This helper:
#   * requires an explicit bot identity in the reserved `.invalid` TLD,
#   * refuses unsafe `git commit` options that would rewrite or skip the hooks,
#   * appends a `Co-authored-by:` trailer naming the human owner,
#   * commits through `git commit`, so `.githooks/commit-msg` still runs.
#
# usage:
#   scripts/agent-commit.sh (--author-name NAME --author-email EMAIL |
#                            GIT_AUTHOR_NAME=NAME GIT_AUTHOR_EMAIL=EMAIL)
#                           (-m MESSAGE [-m MESSAGE ...] | -F FILE)
#                           [git commit options] [-- pathspec ...]
#
# Environment:
#   GIT_AUTHOR_NAME / GIT_AUTHOR_EMAIL        bot identity (must be a pair)
#   GIT_COMMITTER_NAME / GIT_COMMITTER_EMAIL  optional different committer (pair)
#   AWK_CO_AUTHOR_NAME                        owner display name
#                                             (default: OWNER_NAME from
#                                             .agent-workflow.conf)
#   AWK_CO_AUTHOR_EMAIL                       owner address; resolved through
#                                             `gh api users/<login>` when
#                                             OWNER_LOGIN is set, or `gh api user`
#                                             when unset
#   AWK_EXPECTED_OWNER_LOGIN                  expected GitHub login (default:
#                                             OWNER_LOGIN from
#                                             .agent-workflow.conf)
#
# The bot email must end in `.invalid` and must not be a GitHub noreply address.
# Examples: `t3-code@bots.invalid`, `claude-opus@bots.invalid`.

set -u
set -o pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SCRIPT_REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
CONF_FILE="$SCRIPT_REPO_ROOT/.agent-workflow.conf"

# Read one KEY="VALUE" pair from .agent-workflow.conf. The file is data only
# and is never sourced, so a value can never execute code.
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

usage() {
  cat <<'USAGE'
usage:
  scripts/agent-commit.sh (--author-name NAME --author-email EMAIL |
                           GIT_AUTHOR_NAME=NAME GIT_AUTHOR_EMAIL=EMAIL)
                          (-m MESSAGE [-m MESSAGE ...] | -F FILE)
                          [git commit options] [-- pathspec ...]

Environment:
  GIT_AUTHOR_NAME / GIT_AUTHOR_EMAIL        bot identity (must be a pair)
  GIT_COMMITTER_NAME / GIT_COMMITTER_EMAIL  optional different committer (pair)
  AWK_CO_AUTHOR_NAME                        owner display name
  AWK_CO_AUTHOR_EMAIL                       owner address; resolved through
                                            `gh api users/<login>` or
                                            `gh api user` when unset
  AWK_EXPECTED_OWNER_LOGIN                  expected GitHub login

The bot email must end in `.invalid` and must not be a GitHub noreply address.
Examples: `t3-code@bots.invalid`, `claude-opus@bots.invalid`.
USAGE
}

die() {
  printf 'agent-commit: %s\n' "$1" >&2
  exit 1
}

author_name_arg=""
author_email_arg=""
msg_file=""
msg_args=0
forwarded=()
clean_tmp=""
final_tmp=""

# Remove every temp file this run creates, however it ends.
cleanup() {
  if [ -n "${msg_file:-}" ]; then rm -f "$msg_file"; fi
  if [ -n "${clean_tmp:-}" ]; then rm -f "$clean_tmp"; fi
  if [ -n "${final_tmp:-}" ]; then rm -f "$final_tmp"; fi
  return 0
}
trap cleanup EXIT INT TERM HUP

new_tmp() {
  mktemp "${TMPDIR:-/tmp}/agent-workflow-commit-$1.XXXXXX"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --author-name)
      [ $# -ge 2 ] || die "--author-name needs a value"
      author_name_arg=$2
      shift 2
      ;;
    --author-name=*)
      author_name_arg=${1#*=}
      shift
      ;;
    --author-email)
      [ $# -ge 2 ] || die "--author-email needs a value"
      author_email_arg=$2
      shift 2
      ;;
    --author-email=*)
      author_email_arg=${1#*=}
      shift
      ;;
    -m|--message)
      [ $# -ge 2 ] || die "$1 needs a value"
      [ -n "$msg_file" ] || msg_file=$(new_tmp msg) || die "cannot create a temp file"
      printf '%s\n\n' "$2" >> "$msg_file"
      msg_args=1
      shift 2
      ;;
    -m?*)
      [ -n "$msg_file" ] || msg_file=$(new_tmp msg) || die "cannot create a temp file"
      printf '%s\n\n' "${1#-m}" >> "$msg_file"
      msg_args=1
      shift
      ;;
    --message=*)
      [ -n "$msg_file" ] || msg_file=$(new_tmp msg) || die "cannot create a temp file"
      printf '%s\n\n' "${1#*=}" >> "$msg_file"
      msg_args=1
      shift
      ;;
    -F|--file)
      [ $# -ge 2 ] || die "$1 needs a value"
      [ -f "$2" ] || die "message file not found: $2"
      [ -n "$msg_file" ] || msg_file=$(new_tmp msg) || die "cannot create a temp file"
      cat "$2" >> "$msg_file"
      printf '\n' >> "$msg_file"
      msg_args=1
      shift 2
      ;;
    --file=*)
      [ -f "${1#*=}" ] || die "message file not found: ${1#*=}"
      [ -n "$msg_file" ] || msg_file=$(new_tmp msg) || die "cannot create a temp file"
      cat "${1#*=}" >> "$msg_file"
      printf '\n' >> "$msg_file"
      msg_args=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -a|--all|--allow-empty|-q|--quiet|--dry-run|-v|--verbose)
      forwarded+=("$1")
      shift
      ;;
    --)
      # Everything after `--` is a pathspec and is forwarded verbatim.
      forwarded+=("--")
      shift
      while [ $# -gt 0 ]; do
        forwarded+=("$1")
        shift
      done
      ;;
    -*)
      die "refusing to forward unapproved git commit option: $1 (allowed: -a, --all, --allow-empty, -q, --quiet, --dry-run, -v, --verbose)"
      ;;
    *)
      forwarded+=("$1")
      shift
      ;;
  esac
done

[ "$msg_args" -eq 1 ] || die "a commit message is required (-m MESSAGE or -F FILE)"

msg_tmp=$msg_file
clean_tmp=$(new_tmp clean) || die "cannot create a temp file"
final_tmp=$(new_tmp final) || die "cannot create a temp file"

[ -s "$msg_tmp" ] || die "the commit message is empty"

# --- identity -------------------------------------------------------------

if [ -n "$author_name_arg" ] && [ -z "$author_email_arg" ]; then
  die "--author-name requires --author-email"
fi
if [ -z "$author_name_arg" ] && [ -n "$author_email_arg" ]; then
  die "--author-email requires --author-name"
fi

author_name=${author_name_arg:-${GIT_AUTHOR_NAME:-}}
author_email=${author_email_arg:-${GIT_AUTHOR_EMAIL:-}}

if [ -z "$author_name_arg" ] && [ -z "$author_email_arg" ]; then
  if [ -n "${GIT_AUTHOR_NAME:-}" ] && [ -z "${GIT_AUTHOR_EMAIL:-}" ]; then
    die "GIT_AUTHOR_NAME is set without GIT_AUTHOR_EMAIL; pass the bot identity as a pair"
  fi
  if [ -z "${GIT_AUTHOR_NAME:-}" ] && [ -n "${GIT_AUTHOR_EMAIL:-}" ]; then
    die "GIT_AUTHOR_EMAIL is set without GIT_AUTHOR_NAME; pass the bot identity as a pair"
  fi
fi

if [ -z "$author_name" ] || [ -z "$author_email" ]; then
  die "explicit bot identity required: pass --author-name/--author-email or set GIT_AUTHOR_NAME/GIT_AUTHOR_EMAIL"
fi

if [ -n "${GIT_COMMITTER_NAME:-}" ] && [ -n "${GIT_COMMITTER_EMAIL:-}" ]; then
  committer_name=$GIT_COMMITTER_NAME
  committer_email=$GIT_COMMITTER_EMAIL
elif [ -n "${GIT_COMMITTER_NAME:-}" ] || [ -n "${GIT_COMMITTER_EMAIL:-}" ]; then
  die "GIT_COMMITTER_NAME and GIT_COMMITTER_EMAIL must be set together"
else
  committer_name=$author_name
  committer_email=$author_email
fi

validate_name() {
  _name=$1
  _which=$2
  [ -n "$_name" ] || die "$_which name is empty"
  case "$_name" in
    *'<'*|*'>'*) die "$_which name must not contain '<' or '>'" ;;
  esac
  if printf '%s' "$_name" | grep -q '[[:cntrl:]]'; then
    die "$_which name must not contain control characters"
  fi
  _trimmed=$(printf '%s' "$_name" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
  [ -n "$_trimmed" ] || die "$_which name is blank"
}

validate_bot_email() {
  _email=$1
  _which=$2
  case "$_email" in
    *@users.noreply.github.com|noreply@github.com)
      die "$_which email must not be a GitHub noreply address; use <agent>@bots.invalid"
      ;;
  esac
  case "$_email" in
    *.invalid) ;;
    *) die "$_which email '$1' must end in .invalid (for example <agent>@bots.invalid)" ;;
  esac
  if ! printf '%s' "$_email" | grep -Eq '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.invalid$'; then
    die "$_which email is not a valid address"
  fi
}

validate_name "$author_name" "author"
validate_bot_email "$author_email" "author"
validate_name "$committer_name" "committer"
validate_bot_email "$committer_email" "committer"

# --- owner co-author ------------------------------------------------------

to_lower() {
  printf '%s' "$1" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz'
}

conf_agent_logins=$(conf_get AGENT_LOGINS "")

is_machine_login() {
  _ml_cand=$(to_lower "$1")
  [ -n "$_ml_cand" ] || return 1
  [ -n "$conf_agent_logins" ] || return 1
  while IFS= read -r _ml_entry; do
    [ -n "$_ml_entry" ] || continue
    if [ "$_ml_cand" = "$_ml_entry" ]; then
      return 0
    fi
  done <<EOF
$(printf '%s\n' "$conf_agent_logins" | tr '[:space:]' '\n' | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
EOF
  return 1
}

is_machine_email() {
  _me_addr=$(to_lower "$1")
  case "$_me_addr" in
    *@users.noreply.github.com)
      _me_local=${_me_addr%@users.noreply.github.com}
      case "$_me_local" in
        *+*)
          _me_digits=${_me_local%%+*}
          _me_login=${_me_local#*+}
          case "$_me_digits" in
            ''|*[!0-9]*) return 1 ;;
          esac
          ;;
        *)
          _me_login=$_me_local
          ;;
      esac
      case "$_me_login" in
        ''|*+*|*@*|*[[:space:]]*) return 1 ;;
      esac
      is_machine_login "$_me_login"
      return $?
      ;;
  esac
  return 1
}

conf_owner_name=$(conf_get OWNER_NAME "Repository Owner")
conf_owner_login=$(conf_get OWNER_LOGIN "")

owner_name=${AWK_CO_AUTHOR_NAME:-$conf_owner_name}
owner_email=${AWK_CO_AUTHOR_EMAIL:-}
expected_login=${AWK_EXPECTED_OWNER_LOGIN:-$conf_owner_login}

if [ -z "$owner_email" ]; then
  if [ -n "$expected_login" ]; then
    # A case pattern sees the whole value; grep would accept any one valid line.
    case "$expected_login" in
      -*|*-|*[!A-Za-z0-9-]*) die "expected owner login '$expected_login' is not a valid GitHub login" ;;
    esac
    if is_machine_login "$expected_login"; then
      die "expected owner login '$expected_login' is a machine account (listed in AGENT_LOGINS); refusing to attribute the commit"
    fi
    gh_out=$(gh api "users/$expected_login" --jq '[.id, .login] | @tsv' 2>/dev/null) || die "cannot resolve the owner co-author: set AWK_CO_AUTHOR_EMAIL, or authenticate gh so 'gh api users/$expected_login' works"
    gh_id=$(printf '%s\n' "$gh_out" | awk 'NR == 1 { print $1 }')
    gh_login=$(printf '%s\n' "$gh_out" | awk 'NR == 1 { print $2 }')
    case "$gh_id" in
      ''|*[!0-9]*) die "gh api users/$expected_login did not return a numeric account id" ;;
    esac
    [ -n "$gh_login" ] || die "gh api users/$expected_login did not return a login"
    if [ "$(to_lower "$gh_login")" != "$(to_lower "$expected_login")" ]; then
      die "gh account '$gh_login' is not the expected owner '$expected_login'; refusing to attribute the commit"
    fi
    if is_machine_login "$gh_login"; then
      die "gh account '$gh_login' is a machine account (listed in AGENT_LOGINS); refusing to attribute the commit"
    fi
  else
    gh_out=$(gh api user --jq '[.id, .login] | @tsv' 2>/dev/null) || die "cannot resolve the owner co-author: set AWK_CO_AUTHOR_EMAIL, or authenticate gh so 'gh api user' works"
    gh_id=$(printf '%s\n' "$gh_out" | awk 'NR == 1 { print $1 }')
    gh_login=$(printf '%s\n' "$gh_out" | awk 'NR == 1 { print $2 }')
    case "$gh_id" in
      ''|*[!0-9]*) die "gh api user did not return a numeric account id" ;;
    esac
    [ -n "$gh_login" ] || die "gh api user did not return a login"
    if is_machine_login "$gh_login"; then
      die "gh account '$gh_login' is a machine account (listed in AGENT_LOGINS); set OWNER_LOGIN or AWK_CO_AUTHOR_EMAIL to attribute the human owner"
    fi
  fi
  owner_email="${gh_id}+${gh_login}@users.noreply.github.com"
fi

if is_machine_email "$owner_email"; then
  die "owner co-author email '$owner_email' is a machine identity (listed in AGENT_LOGINS); refusing to attribute the commit"
fi

validate_name "$owner_name" "owner co-author"
if ! printf '%s' "$owner_email" | grep -Eq '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+$'; then
  die "owner co-author email is not a valid address"
fi

# --- message --------------------------------------------------------------

git stripspace < "$msg_tmp" > "$clean_tmp" || die "cannot normalize the commit message"
[ -s "$clean_tmp" ] || die "the commit message is empty"

if ! git interpret-trailers --if-exists addIfDifferent --where end \
    --trailer "Co-authored-by: ${owner_name} <${owner_email}>" "$clean_tmp" > "$final_tmp"; then
  die "cannot append the Co-authored-by trailer"
fi

# Never allow ambient skip flags or UI-evidence overrides to bypass the
# commit-msg guard: the repository's own configured gates always apply.
unset AWK_SKIP_ISSUE_REF AWK_SKIP_ATTRIBUTION
unset AWK_UI_EVIDENCE_ENABLED AWK_UI_PATH_REGEX

REPO_TOP=$(git rev-parse --show-toplevel 2>/dev/null || true)

# Validate the composed message directly with the tracked commit-msg hook so
# even a checkout without core.hooksPath configured cannot skip it.
if [ -f "$SCRIPT_REPO_ROOT/.githooks/commit-msg" ]; then
  GIT_AUTHOR_NAME="$author_name" \
  GIT_AUTHOR_EMAIL="$author_email" \
  GIT_COMMITTER_NAME="$committer_name" \
  GIT_COMMITTER_EMAIL="$committer_email" \
  sh "$SCRIPT_REPO_ROOT/.githooks/commit-msg" "$final_tmp" || exit $?
fi

git_hook_opts=()
if [ -n "$REPO_TOP" ] && [ -d "$REPO_TOP/.githooks" ]; then
  git_hook_opts=(-c "core.hooksPath=$REPO_TOP/.githooks")
fi

GIT_AUTHOR_NAME="$author_name" \
GIT_AUTHOR_EMAIL="$author_email" \
GIT_COMMITTER_NAME="$committer_name" \
GIT_COMMITTER_EMAIL="$committer_email" \
git ${git_hook_opts[@]+"${git_hook_opts[@]}"} commit -F "$final_tmp" ${forwarded[@]+"${forwarded[@]}"}
