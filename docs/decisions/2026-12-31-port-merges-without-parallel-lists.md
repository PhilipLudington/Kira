# The Zig 0.16 port merges without parallel list functions (2026-12-31)

**Decided by:** Philip, 2026-12-31 · **Status:** Decided
**Led to:** Debt KI-V54D

## What prompted it
Kira's parallel map, filter and fold used a thread pool from Zig's standard library. Zig
0.16 removed that pool, so the port runs these functions one item at a time.

## What we weighed
- **Merge without it** — programs give the same results, but large lists get no speedup.
  The missing speedup is recorded as owed work. Chosen.
- **Restore it first** — the port would wait while a replacement thread pool was written.

## What we decided, and why
Philip chose "Merge without it", the recommended option. The functions stay correct, and
only their speed is affected, so the port does not wait for it.

## What it does not settle
How to bring the speedup back. Debt KI-V54D covers that, and is due when a program needs
the speed or when Zig's standard library offers a thread pool again.
