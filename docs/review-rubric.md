# Review rubric

This rubric is managed by agent-workflow-kit — do not edit it, because
`agent-workflow-migrate upgrade` rewrites it. Every `[REVIEW]` comment follows
it, and the kit checks the closing lines.

## Three passes

Read the diff and the issue in this order.

1. **Bugs.** Logic errors, unhandled edge cases, and regressions in existing
   behaviour. Trace each changed branch and each caller that relies on the old
   behaviour.
2. **Security.** Injection (shell, SQL, HTML, argument, path), authentication
   or authorisation gaps, and secrets or PII written to logs, errors, comments,
   fixtures, or commits.
3. **Compliance.** Compare the diff against the issue's `[PLAN]`. A fix that
   edits an existing test is **Important** unless the plan explicitly allows
   it. A regression test that would still pass with the fix reverted is also
   **Important**.

## Important versus Nit

**Important** means broken behaviour, a data leak, or a policy breach. Every
Important finding blocks an `APPROVED` verdict and must be resolved and
re-reviewed.

Everything else is a **nit**. List at most 5 nits; count any beyond that in the
tally rather than listing them.

Do not report:

- anything CI, hooks, or linters already enforce;
- formatting or style trivia a formatter owns;
- generated paths (build output, lockfiles unless the plan requires them,
  vendored copies).

## Comment shape

End every `[REVIEW]` comment with a verdict line and a tally line:

```text
Verdict: APPROVED
Important: 0 · Nits: 2
```

or:

```text
Verdict: CHANGES REQUESTED
Important: 1 · Nits: 3
```

`Verdict: APPROVED` is refused when Important is greater than 0. `verify` and
`close` require the latest `[REVIEW]` to be `Verdict: APPROVED` with
`Important: 0`, from a model that differs from the latest `[IMPLEMENTATION]`
(either side being `--human` exempts only that model check).
