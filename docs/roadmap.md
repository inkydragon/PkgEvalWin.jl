# Status and remaining work

This page replaces the milestone checklist with implemented capabilities and
explicit limits. Detailed behavior belongs to the linked guides.

## Implemented

| Capability | Reference |
|---|---|
| Explicit package inputs and compatible registry version selection | [Usage](usage.md) |
| Local/installed Julia discovery and host fingerprints | [Architecture](architecture.md) |
| Fresh or slot depots, isolated job environment | [Architecture](architecture.md#environment-and-depots) |
| Concurrent workers and Windows Job Object supervision | [Architecture](architecture.md#supervision) |
| Host classification/inactivity callables | [API](api.md) |
| Durable attempts, package-level resume, transient retries | [Recovery](recovery-and-cache.md) |
| Cross-process root locking and safe baseline publication | [Caches](recovery-and-cache.md#baseline-result-cache) |
| Diff with independent result/version changes | [Results](results.md#diff-results) |
| Protocol version rejection and retained resolver evidence | [Protocol](results.md#schemas) |
| CLI/configuration checks and backend-specific resource reporting | [Usage](usage.md#resource-options) |

Implementation status does not establish a passed test on every Julia or
Windows version. See [Validation](validation.md) for the actual observations.

## Not implemented

- Full dependency solving during planning or a fully pinned OS/external environment.
- Automatic downloads of release, nightly, or PR Julia builds; Windows source builds.
- Baseline TTL/capacity eviction or full depot content-hash validation.
- Shared package/artifact promotion or a shared compiled-cache correctness gate.
- Usable process-tree I/O accounting; current values are `missing`.
- A general backend framework, containers, AppContainer, VM, or network isolation.
- CPU quotas/pinning as a supported configuration or CLI feature.
- GUI/interactive desktop support or a compatibility layer for POSIX-only packages.
- Registry-wide scheduling, maintained skip/slow tables, DataFrame/Nanosoldier
  integration, dashboards, or an agent skill.

These are possible extensions, not commitments or reserved CLI options.
Keep the host scheduler, standalone runner, and Job Object design until a
concrete need justifies a broader abstraction. New cache or backend behavior
should have targeted lifecycle, evidence-retention, and cleanup checks.

## Historical context

The original M1-M4 plan mixed completed steps, old test counts, and proposed
interfaces. Its useful behavior is now documented in the guides above; initial
rationale and review follow-up are retained in [History](history/README.md).
