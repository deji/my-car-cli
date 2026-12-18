# Worker notes

This file holds only what is specific to this repository. Orchestration lives in
the global `t3-cheap-workers` (T3 Code) and `orca-cheap-workers` (Orca) skills,
and the workflow reference is `docs/agent-workflow.md`; nothing from those
belongs here. `agent-workflow-migrate upgrade` keeps this file unless
`--refresh-workers-doc` is passed, so fill in the placeholders and keep them
current.

**This repository is public.** Everything committed, and every issue, PR and
comment, is readable by anyone.

## File ownership

- Workers may edit: `src/my_car_cli/`, `tests/`, `BUGS.md`, `README.md`.
- Workers must not edit: kit-managed files (`.agent-workflow.conf`,
  `.githooks/`, `scripts/`, `docs/agent-workflow.md`, `docs/review-rubric.md`,
  `.github/`), or `pyproject.toml` and `uv.lock` unless the brief asks for a
  dependency change.

## Acceptance gates

```bash
uv run pytest
./scripts/test-workflow.sh
```

There is no app-level gate an agent can run. Every `my-car` command (`login`,
`status`, `config`, `logout`) reads or changes the owner's real account data in
`~/.my-car-cli/`. Agents never run them; the owner checks live behaviour by
hand.

## Commits

Workers do not commit. The coordinator commits through
`./scripts/agent-commit.sh`.

## Deploy

None. The CLI is installed locally from the checkout.

## Local traps

- `~/.my-car-cli/` holds the owner's real token, config (VIN), cache and
  browser profile (live session cookies). Never read, print, copy, delete or
  commit anything from it.
- HAR captures contain live session tokens and stay out of the repository
  (`*.har` is ignored). Never paste values from one into code, tests, issues or
  comments; use synthetic placeholders such as `<callback-uuid>`.
- No real VIN, number plate, location, account email or token in fixtures,
  `BUGS.md`, issues or PR text.

## Triage notes

Auth flow and API calls live in `src/my_car_cli/auth.py` and `api.py`; read
`BUGS.md` before planning, since it logs every attempted fix.
