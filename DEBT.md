# Project Debt

## [ ] Debt KI-V54D: Parallel list functions run sequentially on Zig 0.16

**Status:** Open
**Kind:** performance
**Where:** `src/stdlib/list.zig:301`, `src/stdlib/list.zig:356`, `src/stdlib/list.zig:417`
**Due when:** when a program needs the speedup · when Zig's std offers a thread pool again

**Description:** Zig 0.16 removed `std.Thread.Pool`, so `listParallelMap`, `listParallelFilter` and `listParallelFold` fall back to a plain loop. Results are the same; large lists get no speedup. Philip chose to merge the port without it (`docs/decisions/2026-12-31-port-merges-without-parallel-lists.md`).

**Payment:** Split the work across threads again, through `std.Io` or threads spawned directly, and remove the three `TODO(0.16)` comments. The 0.15 version is `git show a026eba:src/stdlib/list.zig`.

**Verified by:** a test that a builtin function mapped over a list above `parallel_threshold` runs on more than one thread and returns the sequential result — answer key: the sequential path's output.

**Found by:** the Zig 0.16 port on chore/zig-0.16-port, 2026-12-31.
