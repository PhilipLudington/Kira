# Kira Compiler Bugs
<!-- format: bug 1 -->

## [x] Bug 1: Cross-module type imports fail to resolve

**Status:** Fixed

**Root cause:** Import aliases were always created with `is_public = false`, regardless of the original symbol's visibility. When module B imported a public type from module C, the import alias in B's scope was private. Any module A that tried to import that type through B (e.g., `import B.{ TypeName }`) received "Cannot import private symbol" because the visibility check only looked at the alias, not the original symbol.

**Fix:** Added `isEffectivelyPublic()` helper to both the Resolver and ModuleLoader that follows import alias chains to check the original symbol's visibility. Applied this check in all four import visibility gates: selective imports and whole-module imports in both `resolveImportDecl` (resolver) and `resolveModuleImport` (loader).

**Affected files:** `src/symbols/resolver.zig`, `src/modules/loader.zig`

---

## [x] Bug 2: Compiler segfault on deep nesting with many imported symbols

**Status:** Fixed

**Root cause:** The parser, resolver, type checker, and IR lowerer all used unbounded recursion for nested expressions, statements, blocks, and patterns. With deeply nested code, the process stack would overflow causing a segfault with no diagnostic output. (The interpreter already had a recursion limit of 1000, and the module loader had an import depth limit of 64, but the compilation passes had no such guards.)

**Fix:** Added a `nesting_depth` counter and `max_nesting_depth` limit (256) to all four compilation passes: Parser (`parseExpression`, `parseBlock`), Resolver (`resolveStatement`, `resolveExpression`), TypeChecker (`checkExpression`, `checkStatement`), and Lowerer (`lowerExpression`, `lowerStatement`). When the limit is hit, each pass reports a clear diagnostic error instead of segfaulting.

**Affected files:** `src/parser/parser.zig`, `src/symbols/resolver.zig`, `src/typechecker/checker.zig`, `src/ir/lower.zig`

---

## [x] Bug 3: Match arm bindings silently shadow module-level functions

**Status:** Fixed

**Root cause:** When the explicit shadowing requirement (`shadow` keyword) was added to Kira, match arm pattern bindings were given the same restriction as `let`/`var` bindings — `allow_shadow` was hardcoded to `false` in both the resolver and type checker for match arms. However, match arm bindings are inherently scoped (each arm creates its own block scope) and pattern variable names are often constrained by the data being destructured, making the `shadow` keyword requirement overly burdensome and a breaking change for existing code.

**Fix:** Changed `allow_shadow` from `false` to `true` for match arm pattern resolution in all four call sites: match statements and match expressions in both the resolver (`resolvePattern`) and type checker (`addPatternBindings`). Match arm bindings now implicitly allow shadowing outer scope names without requiring the `shadow` keyword.

**Affected files:** `src/symbols/resolver.zig`, `src/typechecker/checker.zig`

---

## [ ] Bug KI-SS65: An HTTP body with a declared length can use up all memory

**Status:** Open

**Deferred:** after the Zig 0.16 port — Zig 0.15 builds did the same, and the fix needs a decision on the allowed body size.

**System:** HTTP body reading — netRead, netHttpRequest, parseContentLength in `src/stdlib/net.zig`; kira_net_http_request, the C client `src/codegen.zig` emits for `kira build`

**Description:** `std.net.read` stops at 1 MB and `std.net.http_request` at 10 MB while they look for the end of the headers. Once a `Content-Length` header is found, neither limit applies: the body is read until the declared length arrives or the other side stops. The other side can declare any length and keep sending.

**Steps to reproduce:**
1. Run a local server that answers with `Content-Length: 9000000000000` and then streams zero bytes.
2. Call `std.net.http_request` on it from a Kira program and watch the program's memory.

**Expected:** The call returns an error once the body passes a fixed limit.

**Actual:** Memory grows for as long as data arrives: 600 MB sent took the program to 2.3 GB. `std.net.read` has the same loop on the server side; that side was read, not run. The compiled client has no limit on any response, with or without a declared length, and no timeout (read, not run).

**Open decision:** Which body sizes to allow. Honest bodies with a declared length over 1 MB (requests) and 10 MB (responses) work today, so applying the header limits to them would refuse them.

**Verified by:** The steps above, against **Expected**.

**Found by:** /qa-review fix-check on chore/zig-0.16-port, 2026-12-31 — security-checker and code-reviewer-b; the client side reproduced by the main loop.

---

## [ ] Bug KI-A6BZ: A compiled program's HTTP request sends stack memory when the URL is long

**Status:** Open

**Deferred:** after the Zig 0.16 port — the port does not change this code, and Zig 0.15 builds emit the same C.

**System:** compiled HTTP client — kira_net_http_request, emitted by emitPreamble in `src/codegen.zig`

**Description:** The emitted C formats the request into a 4096-byte buffer with `snprintf`, then sends the length `snprintf` returns. That length is the untruncated one, so a longer request reads past the buffer.

**Steps to reproduce:**
1. `kira build` a program that calls `std.net.http_request` with an 8,000-character path, and compile the emitted C with `-fsanitize=address`.
2. Run it against a local server that logs what it receives.

**Expected:** The call returns an error, or sends the whole request.

**Actual:** AddressSanitizer reports a stack-buffer-overflow in `send`. Without it, the server received 8,054 bytes, and those past the first 4,096 were not from the URL.

**Verified by:** The steps above, against **Expected**.

**Found by:** /qa-review fix-check on chore/zig-0.16-port, 2026-12-31 — security-checker; reproduced by the main loop.

---

## [ ] Bug KI-5BAH: A compiled program's HTTP request accepts line breaks in the URL

**Status:** Open

**Deferred:** after the Zig 0.16 port — the port does not change this code, and Zig 0.15 builds emit the same C.

**System:** compiled HTTP client — kira_net_http_request, emitted by emitPreamble in `src/codegen.zig`

**Description:** The emitted C copies the URL's host and path into the request without checking for CR or LF, so untrusted text in a URL can add header lines or a second request. The interpreter refuses such a URL with `InvalidUrl`.

**Steps to reproduce:**
1. `kira build` a program that requests `http://127.0.0.1:PORT/a HTTP/1.1\r\nX-Injected: yes\r\nX: `, and compile the emitted C.
2. Run it against a local server that logs what it receives.

**Expected:** The call returns an error and sends nothing, as `kira run` does.

**Actual:** The server receives `X-Injected: yes` as a header line of its own.

**Verified by:** The steps above, against **Expected**.

**Found by:** /qa-review fix-check on chore/zig-0.16-port, 2026-12-31 — security-checker; reproduced by the main loop.

---

## [ ] Bug KI-CSPD: A compiled program sends https requests unencrypted

**Status:** Open

**Deferred:** after the Zig 0.16 port — the port does not change this code, and Zig 0.15 builds emit the same C.

**System:** compiled HTTP client — kira_net_http_request, emitted by emitPreamble in `src/codegen.zig`

**Description:** For an `https://` URL the emitted C only changes the default port to 443. It then sends the request as plain text, so anyone on the network path can read the URL and forge the response.

**Steps to reproduce:**
1. `kira build` a program that requests `https://127.0.0.1:PORT/?token=x`, and compile the emitted C.
2. Run it against a local server that logs what it receives.

**Expected:** The request is encrypted, or the call returns an error.

**Actual:** The server receives `GET /?token=x HTTP/1.1` as plain text, and the call returns `Ok`.

**Verified by:** The steps above, against **Expected**.

**Found by:** /qa-review fix-check on chore/zig-0.16-port, 2026-12-31 — security-checker; reproduced by the main loop.

---

## [ ] Bug KI-8PZE: A compiled program sends every HTTP request as a GET

**Status:** Open

**Deferred:** after the Zig 0.16 port — the port does not change this code, and Zig 0.15 builds emit the same C.

**System:** compiled HTTP client — kira_net_http_request, emitted by emitPreamble in `src/codegen.zig`

**Description:** The emitted C reads only the URL from the request record. It ignores the method, headers, body and timeout.

**Steps to reproduce:**
1. `kira build` a program that calls `std.net.http_request` with method `POST` and body `Some("hi")`, and compile the emitted C.
2. Run it against a local server that logs what it receives.

**Expected:** The server receives a `POST` with the body `hi`, as from `kira run`.

**Actual:** The server receives `GET /p HTTP/1.1` with no body, and the call returns `Ok`. Headers and timeout were read in the code, not run.

**Verified by:** The steps above, against **Expected**.

**Found by:** /qa-review fix-check on chore/zig-0.16-port, 2026-12-31 — code-reviewer-b; reproduced by the main loop.

---

## [ ] Bug KI-627Q: HTTP responses sent in chunks are returned undecoded

**Status:** Open

**Deferred:** after the Zig 0.16 port — Zig 0.15 builds did the same, and decoding is new code whose size limit depends on the decision in Bug KI-SS65.

**System:** HTTP body reading — netRead, netHttpRequest, parseContentLength in `src/stdlib/net.zig`; kira_net_http_request, the C client `src/codegen.zig` emits for `kira build`

**Description:** `std.net.http_request` sends HTTP/1.1 requests, so a server may answer with `Transfer-Encoding: chunked`. The client does not decode that form. The chunk sizes stay in the body, and a chunked response cut off partway is returned as `Ok`.

**Steps to reproduce:**
1. Run a local server that answers with `Transfer-Encoding: chunked` and the body `hello` as one chunk.
2. Call `std.net.http_request` on it.

**Expected:** The body is `hello`. A response that ends before its last chunk is an error.

**Actual:** The call returns `Ok` with a 15-character body that includes the chunk framing.

**Verified by:** The steps above, against **Expected**.

**Found by:** /qa-review fix-check on chore/zig-0.16-port, 2026-12-31 — code-reviewer-b, by a run.

---

## [ ] Bug KI-TXG3: An HTTP request that times out never reports a timeout

**Status:** Open

**Deferred:** after the Zig 0.16 port — Zig 0.15 builds did the same, and the fix needs a decision on the error's name.

**System:** HTTP client errors — netHttpRequest, makeHttpError in `src/stdlib/net.zig`

**Description:** When the server sends nothing before the `timeout`, `std.net.http_request` returns `ConnectionFailed("read failed")`. A program cannot tell a slow server from a broken connection. `makeHttpError` has a case for a variant named `Timeout`, but nothing calls it with that name.

**Steps to reproduce:**
1. Run a local server that accepts a connection and never answers.
2. Call `std.net.http_request` on it with a timeout of 50 ms.

**Expected:** The call returns the timeout variant of `HttpError`.

**Actual:** The call returns `ConnectionFailed("read failed")`. The test "http_request returns an error when the read times out" pins this today.

**Open decision:** The variant's name. `makeHttpError` says `Timeout`; `examples/kira_dash.ki` declares and matches `HttpTimeout`.

**Verified by:** The steps above, against **Expected**.

**Found by:** /qa-review fix-check on chore/zig-0.16-port, 2026-12-31 — code-reviewer-b, by a run.

---

## [ ] Bug KI-7AAG: A tab after "Content-Length:" makes the length go unread

**Status:** Open

**Deferred:** after the Zig 0.16 port — Zig 0.15 builds did the same, and it matters only when the server also keeps the connection open.

**System:** HTTP body reading — netRead, netHttpRequest, parseContentLength in `src/stdlib/net.zig`; kira_net_http_request, the C client `src/codegen.zig` emits for `kira build`

**Description:** `parseContentLength` trims only spaces around the number. HTTP also allows a tab there, and a header with one is treated as if it declared no length.

**Steps to reproduce:**
1. Run a local server that answers with `Content-Length:\t5` and the body `hello`, then keeps the connection open.
2. Call `std.net.http_request` on it.

**Expected:** The call returns `Ok` with the body `hello`.

**Actual:** The call waits for the timeout and returns `InvalidResponse("Response ended early")`. It works when the server closes the connection.

**Verified by:** The steps above, against **Expected**.

**Found by:** /qa-review fix-check on chore/zig-0.16-port, 2026-12-31 — code-reviewer-b, by a run.

---

## [ ] Bug KI-WUDF: `kira build` fails on kira-http with undefined variable 'std'

**Status:** Open

**System:** build lowering — cause not yet traced; the message comes from `kira build` in `src/main.zig` and `src/ir/lower.zig`

**Description:** `kira build` fails on two kira-http files that `kira check` accepts. The files tried in the other libraries generate C. The error names the file being built, but the position 519:73 is not in it: `src/client.ki` has 399 lines. It matches line 519 of the imported `src/url.ki`, where `std.string.from_char` is called inside a `match` arm.

**Steps to reproduce:**
1. In kira-http, run `kira build src/client.ki`, then `kira build src/server.ki`.

**Expected:** Both generate C, since `kira check` passes.

**Actual:** Both stop with `undefined variable 'std'` at 519:73.

**Verified by:** The steps above, against **Expected**.

**Found by:** Kira session, mail `bug-build-undefined-std`, 2026-12-30; reproduced on Zig 0.16 on 2027-01-01.

---

## [ ] Bug KI-GDUG: `std.string.length` crashes the interpreter on invalid UTF-8

**Status:** Open

**System:** string length — stringLength in `src/stdlib/string.zig`

**Description:** `stringLength` assumes every string is valid UTF-8 and counts characters without checking. A string with an invalid byte crashes the interpreter. This is what stops `test_json_testsuite.ki` and `fuzz_json.ki` in kira-json, whose "stack overflow" bugs are really this one.

**Steps to reproduce:**
1. In kira-json, run `kira run tests/fuzz_json.ki` or `kira run tests/test_json_testsuite.ki`.

**Expected:** No crash on invalid UTF-8.

**Actual:** The interpreter panics. In `fuzz_json.ki` it is `attempt to unwrap error: Utf8InvalidStartByte`, during `test_fuzz_edge_cases`.

**Verified by:** The steps above, against **Expected**.

**Found by:** Kira session, mail `bug-string-length-utf8`, 2026-12-30; reproduced on Zig 0.16 on 2027-01-01.
