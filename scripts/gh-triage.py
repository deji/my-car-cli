#!/usr/bin/env python3
"""Queue, claim, finish, and release helpers for scheduled issue triage.

Exit codes:
  0  command applied
  2  issue not eligible (left unchanged)
  1  usage or gh failure
"""

from __future__ import annotations

import argparse
import datetime
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CONF_FILE = REPO_ROOT / ".agent-workflow.conf"
COMMIT_MSG_HOOK = REPO_ROOT / ".githooks" / "commit-msg"
WORKFLOW_SCRIPT = REPO_ROOT / "scripts" / "gh-issue-workflow.sh"

DEFAULT_LIMIT = 3
DEFAULT_MIN_AGE_MINUTES = 15

TRIAGE_LABELS: tuple[tuple[str, str, str], ...] = (
    ("triaging", "fbca04", "Claimed by scheduled issue triage"),
    ("needs-info", "d876e3", "Waiting on owner clarification"),
    ("rfc", "cfd3d7", "Design decision needed from owner"),
    ("priority", "b60205", "Prioritised in the triage queue"),
    ("parked", "c5def5", "Parked by the owner; triage skips it"),
    ("pattern", "5319e7", "Recurring problem record; triage skips it"),
    ("duplicate", "cfd3d7", "Duplicate of an existing issue"),
    ("wontfix", "ffffff", "Closed as not planned"),
)

PLAN_SECTIONS: tuple[str, ...] = (
    "goal & fit",
    "related issues",
    "prior art",
    "files",
    "order",
    "risks",
    "proof",
    "shift-left guardrail",
)

AGENT_RE = re.compile(r"^[a-z0-9][a-z0-9-]*$")
MODEL_RE = re.compile(r"^[a-z0-9][a-z0-9._/-]*$")
AGENT_PREFIX_RE = re.compile(r"^\[[^\]\s][^\]]*\]\s")
VALID_EFFORTS = frozenset({"low", "medium", "high", "xhigh", "default"})
PLAN_HEADER_RE = re.compile(r"^## \[PLAN\][ \t]*$")
TRUSTED_ASSOCIATIONS = frozenset({"OWNER", "MEMBER", "COLLABORATOR"})
TRIAGE_HEADER_RE = re.compile(r"^## \[TRIAGE\][^\n]*\n?")
AGENT_CONTRIBUTOR_RE = re.compile(r"^_Contributor:[ \t]+`", re.MULTILINE)
HEADING_RE = re.compile(r"^#{1,6}[ \t]+(.+?)[ \t]*$")


class UsageArgumentParser(argparse.ArgumentParser):
    """ArgumentParser that exits with code 1 instead of 2 on CLI errors."""

    def error(self, message: str) -> None:
        self.print_usage(sys.stderr)
        sys.stderr.write(f"[FAIL] {message}\n")
        raise SystemExit(1)


def parse_conf(path: Path) -> dict[str, str]:
    """Parse KEY="VALUE" pairs from .agent-workflow.conf without sourcing."""
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
            value = value[1:-1]
        value = value.replace('\\"', '"').replace("\\'", "'").replace("\\\\", "\\")
        if key:
            values[key] = value
    return values


def conf_int(conf: dict[str, str], key: str, default: int, *, minimum: int) -> int:
    raw = conf.get(key, "").strip()
    if not raw:
        return default
    try:
        parsed = int(raw)
    except ValueError as exc:
        raise ValueError(f"{key} in .agent-workflow.conf must be an integer (got {raw!r})") from exc
    if parsed < minimum:
        raise ValueError(f"{key} in .agent-workflow.conf must be >= {minimum} (got {parsed})")
    return parsed


def ui_evidence_enabled(conf: dict[str, str]) -> bool:
    raw = (
        os.environ.get("AWK_UI_EVIDENCE_ENABLED")
        or conf.get("UI_EVIDENCE_ENABLED", "false")
    )
    return raw.strip().lower() == "true"


def parse_time(value: str | None) -> float | None:
    if not value:
        return None
    text = value.strip()
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt.timestamp()


def label_names(issue: dict) -> set[str]:
    names: set[str] = set()
    for label in issue.get("labels") or []:
        if isinstance(label, dict):
            name = str(label.get("name") or "").strip()
        else:
            name = str(label or "").strip()
        if name:
            names.add(name.lower())
    return names


def unpark_line(body: str) -> str | None:
    """Return the last line starting with 'Unpark when:', stripped."""
    found: str | None = None
    for line in normalise_text(body).splitlines():
        stripped = line.lstrip()
        if stripped.startswith("Unpark when:"):
            found = stripped.strip()
    return found


def unpark_condition(issue: dict) -> str | None:
    """Return the condition from the newest trusted comment that states one."""
    candidates: list[dict] = []
    for comment in trusted_comments(issue):
        if unpark_line(str(comment.get("body") or "")) is not None:
            candidates.append(comment)
    if not candidates:
        return None
    best = candidates[-1]
    best_ts: float | None = None
    for comment in candidates:
        ts = parse_time(comment.get("createdAt"))
        if ts is not None and (best_ts is None or ts >= best_ts):
            best_ts = ts
            best = comment
    return unpark_line(str(best.get("body") or ""))


def normalise_text(text: str) -> str:
    return text.replace("\r\n", "\n").replace("\r", "\n").rstrip()


def has_plan_comment(issue: dict) -> bool:
    for comment in trusted_comments(issue):
        body = normalise_text(str(comment.get("body") or "")).lstrip("\n")
        if not body:
            continue
        first_line = body.splitlines()[0]
        if PLAN_HEADER_RE.match(first_line):
            return True
    return False


def newest_comment(issue: dict) -> dict | None:
    comments = trusted_comments(issue)
    if not comments:
        return None
    best_idx = -1
    best_ts: float | None = None
    has_any_ts = False
    for idx, comment in enumerate(comments):
        ts = parse_time(comment.get("createdAt"))
        if ts is not None:
            has_any_ts = True
            if best_ts is None or ts >= best_ts:
                best_ts = ts
                best_idx = idx
    if has_any_ts:
        return comments[best_idx]
    return comments[-1]


def in_triage_queue(
    issue: dict,
    *,
    now_ts: float,
    min_age_minutes: int,
    trusted_logins: frozenset[str],
) -> bool:
    if not is_trusted_issue(issue, trusted_logins):
        return False
    if str(issue.get("state") or "OPEN").upper() != "OPEN":
        return False
    created_ts = parse_time(issue.get("createdAt"))
    if created_ts is None:
        return False
    if (now_ts - created_ts) < (min_age_minutes * 60):
        return False
    names = label_names(issue)
    if "triaging" in names or "pattern" in names or "parked" in names:
        return False
    if has_plan_comment(issue):
        return False
    if "needs-info" in names:
        latest = newest_comment(issue)
        if latest is None:
            return False
        latest_body = normalise_text(str(latest.get("body") or ""))
        if AGENT_CONTRIBUTOR_RE.search(latest_body):
            return False
    return True


def has_agent_prefix(title: object) -> bool:
    return bool(AGENT_PREFIX_RE.match(" ".join(str(title or "").split())))


def is_agent_filed(issue: dict, agent_logins: frozenset[str]) -> bool:
    if has_agent_prefix(issue.get("title")):
        return True
    login = entry_author_login(issue).lower()
    return bool(login) and login in agent_logins


def select_queue(
    issues: list[dict],
    *,
    limit: int,
    now_ts: float,
    min_age_minutes: int,
    trusted_logins: frozenset[str],
    agent_logins: frozenset[str] = frozenset(),
) -> list[dict]:
    eligible = [
        issue
        for issue in issues
        if in_triage_queue(
            issue,
            now_ts=now_ts,
            min_age_minutes=min_age_minutes,
            trusted_logins=trusted_logins,
        )
    ]
    eligible.sort(
        key=lambda issue: (
            0 if "priority" in label_names(issue) else 1,
            1 if is_agent_filed(issue, agent_logins) else 0,
            parse_time(issue.get("createdAt")) or 0.0,
            int(issue.get("number") or 0),
        )
    )
    return eligible[:limit]


def queue_rows(issues: list[dict]) -> list[dict]:
    return [
        {
            "number": issue.get("number"),
            "title": issue.get("title") or "",
            "createdAt": issue.get("createdAt") or "",
            "url": issue.get("url") or "",
        }
        for issue in issues
    ]


def _run(args: list[str], *, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        args,
        cwd=REPO_ROOT,
        env=env,
        check=False,
        capture_output=True,
        text=True,
    )


class GhError(Exception):
    """A recoverable gh failure for commands that keep going."""


def _gh_json_result(args: list[str]) -> object:
    """Like _gh_json, but raises GhError instead of exiting."""
    result = _run(["gh", *args])
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        raise GhError(detail or f"gh {' '.join(args[:2])} exited {result.returncode}")
    try:
        return json.loads(result.stdout)
    except ValueError as exc:
        raise GhError(f"invalid JSON from gh: {exc}") from exc


class TrustError(Exception):
    """The repository owner login could not be resolved; fail closed."""


def resolve_owner_login(conf: dict[str, str]) -> str:
    """Return OWNER_LOGIN, or the owner login from gh repo view; empty is an error."""
    configured = str(conf.get("OWNER_LOGIN") or "").strip()
    if configured:
        return configured
    try:
        payload = _gh_json_result(["repo", "view", "--json", "owner"])
    except GhError as exc:
        raise TrustError(
            "cannot resolve repository owner login: OWNER_LOGIN is empty and "
            f"gh repo view failed: {exc}"
        ) from exc
    owner = payload.get("owner") if isinstance(payload, dict) else None
    login = ""
    if isinstance(owner, dict):
        login = str(owner.get("login") or "").strip()
    elif isinstance(owner, str):
        login = owner.strip()
    if not login:
        raise TrustError(
            "cannot resolve repository owner login: set OWNER_LOGIN in "
            ".agent-workflow.conf or make gh repo view --json owner return owner.login"
        )
    return login


def agent_logins_from_conf(conf: dict[str, str]) -> frozenset[str]:
    return frozenset(
        login.strip().lower()
        for login in str(conf.get("AGENT_LOGINS") or "").split()
        if login.strip()
    )


def resolve_trusted_logins(conf: dict[str, str]) -> frozenset[str]:
    logins = {resolve_owner_login(conf).lower()}
    for login in str(conf.get("TRIAGE_TRUSTED_AUTHORS") or "").split():
        if login.strip():
            logins.add(login.strip().lower())
    logins.update(agent_logins_from_conf(conf))
    return frozenset(logins)


def entry_author_login(entry: object) -> str:
    if not isinstance(entry, dict):
        return ""
    author = entry.get("author")
    if isinstance(author, dict):
        return str(author.get("login") or "").strip()
    if isinstance(author, str):
        return author.strip()
    return ""


def is_trusted_issue(issue: object, trusted_logins: frozenset[str]) -> bool:
    login = entry_author_login(issue).lower()
    return bool(login) and login in trusted_logins


def is_trusted_comment(comment: object) -> bool:
    if not isinstance(comment, dict):
        return False
    association = str(comment.get("authorAssociation") or "").strip().upper()
    return association in TRUSTED_ASSOCIATIONS


def trusted_comments(issue: dict) -> list[dict]:
    return [
        comment
        for comment in (issue.get("comments") or [])
        if isinstance(comment, dict) and is_trusted_comment(comment)
    ]


def label_list(issue: dict) -> list[str]:
    names: list[str] = []
    for label in issue.get("labels") or []:
        if isinstance(label, dict):
            name = str(label.get("name") or "").strip()
        else:
            name = str(label or "").strip()
        if name:
            names.append(name)
    return names


def _gh_json(args: list[str]) -> object:
    result = _run(["gh", *args])
    if result.returncode != 0:
        if result.stderr:
            sys.stderr.write(result.stderr)
        elif result.stdout:
            sys.stderr.write(result.stdout)
        else:
            sys.stderr.write(f"[FAIL] gh {' '.join(args[:2])} exited {result.returncode}\n")
        raise SystemExit(1)
    try:
        return json.loads(result.stdout)
    except ValueError as exc:
        sys.stderr.write(f"[FAIL] invalid JSON from gh: {exc}\n")
        raise SystemExit(1)


def _gh_ok(args: list[str]) -> None:
    result = _run(["gh", *args])
    if result.returncode != 0:
        sys.stderr.write(result.stderr or result.stdout or f"[FAIL] gh failed ({result.returncode})\n")
        raise SystemExit(1)


def ensure_triage_labels() -> None:
    payload = _gh_json(["label", "list", "--limit", "200", "--json", "name"])
    if not isinstance(payload, list):
        sys.stderr.write("[FAIL] gh label list did not return a list\n")
        raise SystemExit(1)
    existing = set()
    for item in payload:
        if isinstance(item, dict):
            name = str(item.get("name") or "").strip().lower()
            if name:
                existing.add(name)
    for name, color, description in TRIAGE_LABELS:
        if name not in existing:
            _gh_ok(
                [
                    "label",
                    "create",
                    name,
                    "--color",
                    color,
                    "--description",
                    description,
                ]
            )


def fetch_issue(number: int) -> dict:
    payload = _gh_json(
        [
            "issue",
            "view",
            str(number),
            "--json",
            "number,title,state,labels,createdAt,url,comments,author",
        ]
    )
    if not isinstance(payload, dict):
        sys.stderr.write("[FAIL] gh issue view did not return an object\n")
        raise SystemExit(1)
    return payload


def validate_attribution(agent: str, model: str, effort: str | None) -> str:
    if not AGENT_RE.match(agent):
        raise ValueError(f"--agent must match ^[a-z0-9][a-z0-9-]*$ (got: {agent})")
    if not MODEL_RE.match(model):
        raise ValueError(f"--model must match ^[a-z0-9][a-z0-9._/-]*$ (got: {model})")
    if effort:
        if effort not in VALID_EFFORTS:
            raise ValueError(f"--effort must be one of: {', '.join(sorted(VALID_EFFORTS))}")
        return f"_Contributor: `{agent}` (`{model}`, effort: `{effort}`)_"
    return f"_Contributor: `{agent}` (`{model}`)_"


def validate_plan_body(body: str, *, require_ui_evidence: bool) -> None:
    text = normalise_text(body).strip()
    if not text:
        raise ValueError("plan body is empty")
    found_headings: set[str] = set()
    for line in text.splitlines():
        match = HEADING_RE.match(line.strip())
        if not match:
            continue
        heading = re.sub(r"[ \t]+", " ", match.group(1).rstrip(":")).strip().lower()
        found_headings.add(heading)
    missing = [section for section in PLAN_SECTIONS if section not in found_headings]
    if missing:
        raise ValueError(f"plan is missing required section heading(s): {', '.join(missing)}")

    lines = [line.strip() for line in text.splitlines()]
    before_count = sum(1 for line in lines if line == "UI evidence: before-and-after")
    none_count = sum(1 for line in lines if line == "UI evidence: none")
    if before_count > 0 and none_count > 0:
        raise ValueError("plan cannot contain both 'UI evidence: before-and-after' and 'UI evidence: none'")
    if require_ui_evidence:
        if before_count + none_count != 1:
            raise ValueError(
                "UI_EVIDENCE_ENABLED is true: plan must contain exactly one "
                "'UI evidence: before-and-after' or 'UI evidence: none' line"
            )


def check_hygiene_text(text: str) -> None:
    if not COMMIT_MSG_HOOK.is_file():
        raise ValueError(f"missing hygiene hook: {COMMIT_MSG_HOOK}")
    env = dict(os.environ)
    env["AWK_SKIP_ISSUE_REF"] = "1"
    env["AWK_SKIP_ATTRIBUTION"] = "1"
    fd, tmp_path = tempfile.mkstemp(prefix="gh-triage-hygiene-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as handle:
            handle.write(text)
            if not text.endswith("\n"):
                handle.write("\n")
        result = _run(["sh", str(COMMIT_MSG_HOOK), tmp_path], env=env)
    finally:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        raise ValueError(f"hygiene check failed: {detail}" if detail else "hygiene check failed")


def compose_triage_comment(
    kind: str,
    body: str,
    contributor: str,
    *,
    original: int | None = None,
    prior: int | None = None,
) -> str:
    text = normalise_text(body).strip()
    if not text:
        raise ValueError("comment body is empty")
    for line in text.splitlines():
        if PLAN_HEADER_RE.match(line.strip()):
            raise ValueError(f"{kind} comment must not contain a ## [PLAN] heading")
    if "## Implementation Plan" in text:
        raise ValueError(f"{kind} comment must not contain a plan")

    if TRIAGE_HEADER_RE.match(text):
        text = TRIAGE_HEADER_RE.sub("", text, count=1).lstrip("\n")
    if not text:
        raise ValueError("comment body is empty")

    if kind == "duplicate":
        if original is None or original <= 0:
            raise ValueError("duplicate requires a positive --original issue number")
        prefix = f"Duplicate of #{original}.\n\n"
    elif kind == "wontfix":
        if prior is None or prior <= 0:
            raise ValueError("wontfix requires a positive --prior issue number")
        prefix = f"Closed as a repeat of #{prior}.\n\n"
    elif kind == "needs-info":
        prefix = ""
    else:
        raise ValueError(f"unknown triage finish kind: {kind}")

    return f"## [TRIAGE] {kind}\n\n{prefix}{text}\n\n{contributor}\n"


def comment_already_exists(issue: dict, comment_text: str) -> bool:
    wanted = normalise_text(comment_text)
    for item in trusted_comments(issue):
        if normalise_text(str(item.get("body") or "")) == wanted:
            return True
    return False


def cmd_queue(limit_override: int | None) -> int:
    try:
        conf = parse_conf(CONF_FILE)
        limit = (
            limit_override
            if limit_override is not None
            else conf_int(conf, "TRIAGE_LIMIT", DEFAULT_LIMIT, minimum=1)
        )
        if limit <= 0:
            raise ValueError("--limit must be >= 1")
        min_age = conf_int(conf, "TRIAGE_MIN_AGE_MINUTES", DEFAULT_MIN_AGE_MINUTES, minimum=0)
        trusted_logins = resolve_trusted_logins(conf)
        agent_logins = agent_logins_from_conf(conf)
    except (ValueError, TrustError) as exc:
        sys.stderr.write(f"[FAIL] {exc}\n")
        return 1

    ensure_triage_labels()
    payload = _gh_json(
        [
            "issue",
            "list",
            "--state",
            "open",
            "--limit",
            "100",
            "--json",
            "number,title,labels,createdAt,url,comments,author",
        ]
    )
    if not isinstance(payload, list):
        sys.stderr.write("[FAIL] gh issue list did not return a list\n")
        return 1

    now_ts = datetime.datetime.now(datetime.timezone.utc).timestamp()
    selected = select_queue(
        payload,
        limit=limit,
        now_ts=now_ts,
        min_age_minutes=min_age,
        trusted_logins=trusted_logins,
        agent_logins=agent_logins,
    )
    rows = queue_rows(selected)
    json.dump(rows, sys.stdout, indent=2)
    sys.stdout.write("\n")
    sys.stderr.write(f"[OK] queue {len(rows)}\n")
    return 0


def cmd_claim(number: int) -> int:
    if number <= 0:
        sys.stderr.write("[FAIL] issue number must be positive\n")
        return 1
    try:
        conf = parse_conf(CONF_FILE)
        min_age = conf_int(conf, "TRIAGE_MIN_AGE_MINUTES", DEFAULT_MIN_AGE_MINUTES, minimum=0)
        trusted_logins = resolve_trusted_logins(conf)
    except (ValueError, TrustError) as exc:
        sys.stderr.write(f"[FAIL] {exc}\n")
        return 1

    issue = fetch_issue(number)
    now_ts = datetime.datetime.now(datetime.timezone.utc).timestamp()
    if not in_triage_queue(
        issue,
        now_ts=now_ts,
        min_age_minutes=min_age,
        trusted_logins=trusted_logins,
    ):
        sys.stderr.write(f"[SKIP] #{number} is not eligible for triage\n")
        return 2

    edit = ["issue", "edit", str(number), "--add-label", "triaging"]
    if "needs-info" in label_names(issue):
        edit.extend(["--remove-label", "needs-info"])
    _gh_ok(edit)
    sys.stderr.write(f"[OK] claimed #{number}\n")
    return 0


def cmd_view(number: int) -> int:
    if number <= 0:
        sys.stderr.write("[FAIL] issue number must be positive\n")
        return 1
    try:
        conf = parse_conf(CONF_FILE)
        trusted_logins = resolve_trusted_logins(conf)
    except TrustError as exc:
        sys.stderr.write(f"[FAIL] {exc}\n")
        return 1

    payload = _gh_json(
        [
            "issue",
            "view",
            str(number),
            "--json",
            "number,title,body,author,labels,state,comments",
        ]
    )
    if not isinstance(payload, dict):
        sys.stderr.write("[FAIL] gh issue view did not return an object\n")
        return 1
    issue_number = payload.get("number") or number
    labels = ", ".join(label_list(payload)) or "none"
    login = entry_author_login(payload) or "unknown"
    if not is_trusted_issue(payload, trusted_logins):
        sys.stdout.write(f"[issue from untrusted author @{login} omitted]\n")
        sys.stdout.write(f"#{issue_number} labels: {labels}\n")
        return 2

    title = " ".join(str(payload.get("title") or "").split())
    state = str(payload.get("state") or "").strip()
    lines = [f"#{issue_number} {title}"]
    if state:
        lines.append(f"state: {state}")
    lines.append(f"labels: {labels}")
    lines.extend(["", str(payload.get("body") or "")])
    for idx, comment in enumerate(payload.get("comments") or [], 1):
        if not isinstance(comment, dict):
            continue
        c_login = entry_author_login(comment) or "unknown"
        if is_trusted_comment(comment):
            c_body = str(comment.get("body") or "")
        else:
            c_body = f"[comment from untrusted author @{c_login} omitted]"
        lines.extend(["", f"--- comment {idx} by @{c_login} ---", c_body])
    sys.stdout.write("\n".join(lines) + "\n")
    return 0


def cmd_search(words: list[str]) -> int:
    query = " ".join(words).strip()
    if not query:
        sys.stderr.write("[FAIL] search needs at least one word\n")
        return 1
    try:
        conf = parse_conf(CONF_FILE)
        trusted_logins = resolve_trusted_logins(conf)
    except TrustError as exc:
        sys.stderr.write(f"[FAIL] {exc}\n")
        return 1
    payload = _gh_json(
        [
            "issue",
            "list",
            "--state",
            "all",
            "--search",
            query,
            "--limit",
            "50",
            "--json",
            "number,title,state,url,author,labels",
        ]
    )
    if not isinstance(payload, list):
        sys.stderr.write("[FAIL] gh issue list did not return a list\n")
        return 1
    for issue in payload:
        if not is_trusted_issue(issue, trusted_logins):
            continue
        number = issue.get("number")
        state = str(issue.get("state") or "").strip().upper()
        title = " ".join(str(issue.get("title") or "").split())
        url = str(issue.get("url") or "").strip()
        state_part = f"[{state}] " if state else ""
        suffix = f" {url}" if url else ""
        sys.stdout.write(f"#{number} {state_part}{title}{suffix}\n")
    return 0


def cmd_finish(number: int, kind: str, body_file: Path, ns: argparse.Namespace) -> int:
    if number <= 0:
        sys.stderr.write("[FAIL] issue number must be positive\n")
        return 1
    if ns.rfc and kind != "needs-info":
        sys.stderr.write("[FAIL] --rfc is only valid with finish needs-info\n")
        return 1
    if ns.original is not None and kind != "duplicate":
        sys.stderr.write("[FAIL] --original is only valid with finish duplicate\n")
        return 1
    if ns.prior is not None and kind != "wontfix":
        sys.stderr.write("[FAIL] --prior is only valid with finish wontfix\n")
        return 1

    try:
        conf = parse_conf(CONF_FILE)
        contributor = validate_attribution(ns.agent, ns.model, ns.effort)
        body_text = body_file.read_text(encoding="utf-8")
        if kind == "ready":
            validate_plan_body(body_text, require_ui_evidence=ui_evidence_enabled(conf))
        else:
            comment = compose_triage_comment(
                kind,
                body_text,
                contributor,
                original=ns.original,
                prior=ns.prior,
            )
            check_hygiene_text(comment)
    except (OSError, ValueError) as exc:
        sys.stderr.write(f"[FAIL] {exc}\n")
        return 1

    issue = fetch_issue(number)
    names = label_names(issue)
    if str(issue.get("state") or "").upper() != "OPEN" or "triaging" not in names:
        sys.stderr.write(f"[SKIP] #{number} is not claimed for triage\n")
        return 2
    try:
        trusted_logins = resolve_trusted_logins(conf)
    except TrustError as exc:
        sys.stderr.write(f"[FAIL] {exc}\n")
        return 1
    if not is_trusted_issue(issue, trusted_logins):
        sys.stderr.write(f"[SKIP] #{number} is from an untrusted author\n")
        return 2

    if kind == "ready":
        if not WORKFLOW_SCRIPT.is_file():
            sys.stderr.write(f"[FAIL] missing workflow script: {WORKFLOW_SCRIPT}\n")
            return 1
        cmd = [
            str(WORKFLOW_SCRIPT),
            "comment",
            str(number),
            "plan",
            f"@{body_file}",
            "--agent",
            ns.agent,
            "--model",
            ns.model,
        ]
        if ns.effort:
            cmd.extend(["--effort", ns.effort])
        result = _run(cmd)
        if result.returncode != 0:
            sys.stderr.write(result.stderr or result.stdout or "[FAIL] failed to post plan comment\n")
            return 1
        _gh_ok(["issue", "edit", str(number), "--remove-label", "triaging"])
        sys.stderr.write(f"[OK] finish ready #{number}\n")
        return 0

    if comment_already_exists(issue, comment):
        sys.stderr.write(f"[SKIP] identical triage comment already on #{number}\n")
    else:
        _gh_ok(["issue", "comment", str(number), "--body", comment])

    add_labels: list[str]
    close_reason: str | None = None
    if kind == "needs-info":
        add_labels = ["needs-info", "rfc"] if ns.rfc else ["needs-info"]
    elif kind == "duplicate":
        add_labels = ["duplicate"]
        close_reason = "not planned"
    else:
        add_labels = ["wontfix"]
        close_reason = "not planned"

    if not close_reason:
        edit = ["issue", "edit", str(number), "--remove-label", "triaging"]
        for label in add_labels:
            edit.extend(["--add-label", label])
        _gh_ok(edit)
    else:
        # Release the triaging lock last. If the close fails, the issue keeps
        # its lock, so it stays out of the queue and a retry of this same
        # finish (the comment is deduplicated) can complete the close.
        edit = ["issue", "edit", str(number)]
        for label in add_labels:
            edit.extend(["--add-label", label])
        _gh_ok(edit)
        _gh_ok(["issue", "close", str(number), "--reason", close_reason])
        _gh_ok(["issue", "edit", str(number), "--remove-label", "triaging"])

    sys.stderr.write(f"[OK] finish {kind} #{number}\n")
    return 0


def cmd_release(number: int) -> int:
    if number <= 0:
        sys.stderr.write("[FAIL] issue number must be positive\n")
        return 1
    issue = fetch_issue(number)
    names = label_names(issue)
    if "triaging" not in names or has_plan_comment(issue):
        sys.stderr.write(f"[SKIP] #{number} is not a releasable triage claim\n")
        return 2
    _gh_ok(["issue", "edit", str(number), "--remove-label", "triaging"])
    sys.stderr.write(f"[OK] released #{number}\n")
    return 0


def read_repo_list(path: Path) -> list[str]:
    """Read the first field of each non-blank, non-comment line."""
    repos: list[str] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split()
        if fields:
            repos.append(fields[0])
    return repos


def resolve_repos(repos_file: Path | None) -> list[str]:
    """Return the repositories to inspect, minus any excluded-repos entries."""
    if repos_file is None:
        payload = _gh_json_result(["repo", "view", "--json", "nameWithOwner"])
        if not isinstance(payload, dict):
            raise GhError("gh repo view did not return an object")
        repo = str(payload.get("nameWithOwner") or "").strip()
        if not repo:
            raise GhError("gh repo view did not return nameWithOwner")
        return [repo]
    if not repos_file.is_file():
        raise FileNotFoundError(f"repos file not found: {repos_file}")
    repos = read_repo_list(repos_file)
    excluded_path = repos_file.parent / "excluded-repos"
    excluded: set[str] = set()
    if excluded_path.is_file():
        excluded = {repo.lower() for repo in read_repo_list(excluded_path)}
    return [repo for repo in repos if repo.lower() not in excluded]


def parked_since(repo: str, number: int) -> float | None:
    """Return the newest timestamp at which the parked label was added."""
    result = _run(
        [
            "gh",
            "api",
            "--paginate",
            f"repos/{repo}/issues/{number}/timeline",
            "--jq",
            '.[] | select(.event == "labeled") | [.label.name, .created_at] | @tsv',
        ]
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or "").strip()
        raise GhError(detail or f"gh api timeline exited {result.returncode}")
    newest: float | None = None
    for line in result.stdout.splitlines():
        name, _, stamp = line.partition("\t")
        if name.strip().lower() != "parked":
            continue
        ts = parse_time(stamp)
        if ts is not None and (newest is None or ts > newest):
            newest = ts
    return newest


def cmd_parked(repos_file: Path | None, as_json: bool) -> int:
    try:
        repos = resolve_repos(repos_file)
    except (OSError, GhError) as exc:
        sys.stderr.write(f"[FAIL] {exc}\n")
        return 1

    conf = parse_conf(CONF_FILE)
    extra_logins = {
        login.strip().lower()
        for login in (
            [str(conf.get("OWNER_LOGIN") or "")]
            + str(conf.get("TRIAGE_TRUSTED_AUTHORS") or "").split()
            + str(conf.get("AGENT_LOGINS") or "").split()
        )
        if login.strip()
    }

    now_ts = datetime.datetime.now(datetime.timezone.utc).timestamp()
    rows: list[dict] = []
    failed = False
    for repo in repos:
        trusted_logins = frozenset(extra_logins | {repo.split("/", 1)[0].lower()})
        try:
            payload = _gh_json_result(
                [
                    "issue",
                    "list",
                    "-R",
                    repo,
                    "--state",
                    "open",
                    "--label",
                    "parked",
                    "--limit",
                    "100",
                    "--json",
                    "number,title,url,labels,comments,author",
                ]
            )
            if not isinstance(payload, list):
                raise GhError("gh issue list did not return a list")
            repo_rows: list[dict] = []
            for issue in payload:
                if not isinstance(issue, dict) or "parked" not in label_names(issue):
                    continue
                try:
                    number = int(issue.get("number") or 0)
                except (TypeError, ValueError):
                    continue
                if number <= 0:
                    continue
                since = parked_since(repo, number)
                days = None if since is None else int((now_ts - since) // 86400)
                repo_rows.append(
                    {
                        "repo": repo,
                        "number": number,
                        "title": (
                            issue.get("title") or ""
                            if is_trusted_issue(issue, trusted_logins)
                            else f"[issue from untrusted author @{entry_author_login(issue) or 'unknown'} omitted]"
                        ),
                        "url": issue.get("url") or "",
                        "days_parked": days,
                        "unpark_when": unpark_condition(issue),
                    }
                )
            repo_rows.sort(key=lambda row: row["number"])
            rows.extend(repo_rows)
        except GhError as exc:
            sys.stderr.write(f"[FAIL] {repo}: {exc}\n")
            failed = True

    if as_json:
        json.dump(rows, sys.stdout, indent=2)
        sys.stdout.write("\n")
    else:
        for row in rows:
            days = "?" if row["days_parked"] is None else str(row["days_parked"])
            condition = row["unpark_when"] or "no unpark condition"
            sys.stdout.write(f"{row['repo']}#{row['number']}  parked {days}d  {row['title']}\n")
            sys.stdout.write(f"    {condition}\n")
        sys.stderr.write(f"[OK] parked {len(rows)}\n")
    return 1 if failed else 0


def build_parser() -> argparse.ArgumentParser:
    parser = UsageArgumentParser(description="Scheduled issue triage helpers")
    sub = parser.add_subparsers(dest="command", required=True)

    queue = sub.add_parser("queue", help="List queued issues, priority then owner-filed then oldest")
    queue.add_argument("--limit", type=int, default=None)

    claim = sub.add_parser("claim", help="Claim an eligible issue with triaging")
    claim.add_argument("number", type=int)

    view = sub.add_parser("view", help="Show one issue and its comments")
    view.add_argument("number", type=int)

    search = sub.add_parser("search", help="Search open and closed issues")
    search.add_argument("words", nargs="+")

    finish = sub.add_parser("finish", help="Post triage outcome, update labels, and close if needed")
    finish.add_argument(
        "kind",
        choices=("ready", "needs-info", "duplicate", "wontfix"),
    )
    finish.add_argument("number", type=int)
    finish.add_argument("--body-file", type=Path, required=True)
    finish.add_argument("--agent", required=True)
    finish.add_argument("--model", required=True)
    finish.add_argument("--effort", default=None)
    finish.add_argument("--rfc", action="store_true")
    finish.add_argument("--original", type=int, default=None)
    finish.add_argument("--prior", type=int, default=None)

    release = sub.add_parser("release", help="Remove triaging when no plan exists yet")
    release.add_argument("number", type=int)

    parked = sub.add_parser(
        "parked",
        help="List open parked issues with days parked and the Unpark when: condition (read-only)",
    )
    parked.add_argument("--repos-file", type=Path, default=None)
    parked.add_argument("--json", dest="as_json", action="store_true")
    return parser


def main(argv: list[str] | None = None) -> int:
    ns = build_parser().parse_args(argv)
    if ns.command == "queue":
        return cmd_queue(ns.limit)
    if ns.command == "claim":
        return cmd_claim(ns.number)
    if ns.command == "view":
        return cmd_view(ns.number)
    if ns.command == "search":
        return cmd_search(ns.words)
    if ns.command == "finish":
        body_file = ns.body_file.resolve()
        return cmd_finish(ns.number, ns.kind, body_file, ns)
    if ns.command == "release":
        return cmd_release(ns.number)
    if ns.command == "parked":
        return cmd_parked(ns.repos_file, ns.as_json)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
