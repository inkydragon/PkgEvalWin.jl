# Documentation

These guides describe the implemented protocol-2 behavior. Source code remains
the authority for exact fields and option handling.

| Guide | Contents |
|---|---|
| [Usage](usage.md) | Installation, package inputs, commands, options, exit codes |
| [Julia API](api.md) | Configuration, evaluation, classification, inactivity hooks |
| [Architecture](architecture.md) | Scheduler, runner, supervision, environment boundaries |
| [Results and protocol](results.md) | Run layout, schemas, phases, metrics, diff results |
| [Recovery and caches](recovery-and-cache.md) | Resume, retries, locks, baseline reuse, cleanup |
| [Testing](testing.md) | Package tests, fixtures, CI configuration |
| [Windows testing](windows-testing.md) | Native PowerShell and WSL workflows |
| [Validation record](validation.md) | Dated observations and evidence boundaries |
| [Roadmap](roadmap.md) | Implemented capabilities and remaining work |
| [History](history/README.md) | Initial rationale, review follow-up, discussion draft |

Start with [Usage](usage.md). Historical proposals are kept separate from the
current interface; they are not specifications for supported options.
