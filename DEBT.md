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

---

## [ ] Debt KI-MUG9: `src/compat.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/compat.zig`
**Due when:** touching `src/compat.zig`

**Description:** The Zig 0.16 shim was born at 1125 code lines. A split gets its own branch, so the review that found this did not hold the port for it.

**Payment:** Move the file-system code (lines 192-989 at 094e9db: flags, `Stat`, `File`, `Dir`, `cwd`, `selfExePath`) to `src/compat/fs.zig`, re-exported from `compat.zig` so callers do not change.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-6VPQ: `src/typechecker/checker.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/typechecker/checker.zig`
**Due when:** touching `src/typechecker/checker.zig`

**Description:** 6841 code lines and growing. The Zig 0.16 port did not change its size.

**Payment:** Move `checkStdCallByPath` (about 520 lines) to `src/typechecker/std_calls.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-Y66Y: `src/main.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/main.zig`
**Due when:** touching `src/main.zig`

**Description:** 2836 code lines and growing. The Zig 0.16 port added 29, nearly all a private `FixedBufferWriter` that repeats `compat.FixedBufferWriter`.

**Payment:** Use `compat.FixedBufferWriter` and delete the private copy, then move the REPL (`runRepl` to `evalType`, about 540 lines) to `src/repl.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-7V34: `src/ir/lower.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/ir/lower.zig`
**Due when:** touching `src/ir/lower.zig`

**Description:** 2815 code lines and growing. The Zig 0.16 port did not change its size.

**Payment:** Move `resolveStdBuiltin` and the `tryResolve*Builtin` helpers (about 350 lines) to `src/ir/lower_builtins.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-GMER: `src/codegen.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/codegen.zig`
**Due when:** touching `src/codegen.zig`

**Description:** 2789 code lines and growing. The Zig 0.16 port added 2.

**Payment:** Move `emitPreamble` (about 840 lines) to `src/codegen_preamble.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-BN2C: `src/parser/parser.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/parser/parser.zig`
**Due when:** touching `src/parser/parser.zig`

**Description:** 2624 code lines. The Zig 0.16 port did not change its size.

**Payment:** Move literal, interpolation and escape parsing (about 350 lines) to `src/parser/literals.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-AGQ8: `src/interpreter/interpreter.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/interpreter/interpreter.zig`
**Due when:** touching `src/interpreter/interpreter.zig`

**Description:** 2160 code lines. The Zig 0.16 port did not change its size.

**Payment:** Move the `matchPattern` and `bindPattern` cluster (about 450 lines) to `src/interpreter/pattern_match.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-G6ZH: `src/symbols/resolver.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/symbols/resolver.zig`
**Due when:** touching `src/symbols/resolver.zig`

**Description:** 1588 code lines. The Zig 0.16 port did not change its size.

**Payment:** Move `resolveImports` and `resolveImportDecl` (about 160 lines) to `src/symbols/import_resolver.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-257V: `src/interop/klar.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/interop/klar.zig`
**Due when:** touching `src/interop/klar.zig`

**Description:** 1566 code lines and growing. The Zig 0.16 port did not change its size.

**Payment:** Move the library and string wrappers (about 190 lines) to `src/interop/klar_wrappers.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-W7R2: `src/typechecker/pattern_compiler.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/typechecker/pattern_compiler.zig`
**Due when:** touching `src/typechecker/pattern_compiler.zig`

**Description:** 1314 code lines. The Zig 0.16 port did not change its size.

**Payment:** Move `PatternSpace` and its overlap and cover functions (about 290 lines) to `src/typechecker/pattern_space.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-QPWG: `src/formatter.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/formatter.zig`
**Due when:** touching `src/formatter.zig`

**Description:** 1207 code lines, flat since it was created. The Zig 0.16 port did not change its size.

**Payment:** Move declaration formatting (about 315 lines) to `src/formatter_decls.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.

---

## [ ] Debt KI-9B8U: `src/lsp/server.zig` is over the size limit

**Status:** Open
**Kind:** extraction
**Where:** `src/lsp/server.zig`
**Due when:** touching `src/lsp/server.zig`

**Description:** 1019 code lines and growing. The Zig 0.16 port added 1.

**Payment:** Move `JsonBuf` and the JSON append helpers (about 130 lines) to `src/lsp/json_buf.zig`.

**Verified by:** `./run-tests.sh`, unchanged — answer key: the same tests pass before and after the move.

**Found by:** /qa-review on chore/zig-0.16-port, 2026-12-31 — file-size-checker's reading, not re-verified.
