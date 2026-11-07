# M4 review follow-up

The original review referenced the worktree after `3595e9c`, before the
stability refactor. It mixed observations, proposed abstractions, and milestone
counts. This record reconciles its findings with protocol 2; it does not turn
unimplemented suggestions into requirements.

## Findings addressed

| Review finding | Current behavior |
|---|---|
| Cache cleanup could race another run | Root PID locks cover execution, planning, registry preparation, diff, and cache mutation. |
| I/O appeared to be zero | Unavailable I/O is `missing`; reserved Job Object fields are not activity signals. |
| Peak memory was named RSS | The result field is `peak_job_memory`, with backend-specific semantics. |
| Version changes hid regressions | Diff keeps outcome status and `version_changed` separately. |
| Automatic baseline reuse lacked lifecycle protection | Prepared registry identity, ordered/configuration-sensitive keys, retained failed runs, and recoverable publication are implemented. |
| Job lifecycle code was hard to review | Result, environment, execution, and report helpers are separate modules; formatting helpers are shared. |
| Runner/controller contracts could drift | Runner, resolver, plan, result, run, and diff schemas are versioned; unsupported formats fail explicitly. |
| CLI mapping and validation could silently fail | Commands reject inapplicable/conflicting/duplicate options and forward resource settings; resume reads saved settings. |
| Missing supervisor/recovery tests | Tests now cover memory/process caps, descendants, policy failures, forced host termination, attempts, retries, and root locking. |

The stability changes were committed as `674140d`, `43397e3`, `4aa0889`, and
`1b5c814`; [Validation](../validation.md) records what was actually exercised.
Implementation and observed validation are separate claims.

## Deferred suggestions

Full dependency solving, cache TTL/capacity eviction, complete depot integrity
checks, shared cache promotion, richer I/O statistics, and external integrations
remain deferred. See the [roadmap](../roadmap.md) for the current boundary.

The review also suggested a backend abstraction. The implementation still
uses explicit local/Job Object dispatch; no general backend framework is
required merely to match an old diagram. Other possible optimizations, such
as caching resolved plans and avoiding deep cache-size walks, need measured
benefit before implementation.

The original review's 66/72 test counts and earlier soak outcomes describe
older snapshots. They are not current-suite totals. Source and acceptance
commands from that review remain in Git history as described in the
[history index](README.md).
