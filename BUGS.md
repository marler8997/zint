# Real bugs found by zint

Every confirmed bug zint has found, so we can track what the checks are worth. "Confirmed" means
reproduced, or verified by reading the code with a concrete trigger. Likely-but-unconfirmed
findings stay in DESIGN.md until they're confirmed.

| # | Project | Location | Check | Bug | Evidence | Status |
|---|---|---|---|---|---|---|
| 1 | Zig 0.17.0 (aro) | `lib/compiler/aro/aro/Parser.zig:1499` | invalidation | K&R definition whose parameter is a function pointer: `param_buf` slice written after the inner parameter list grows it | repro + fix tested | [zig-bugs](https://github.com/marler8997/zig-bugs/tree/master/compiler/aro-knr-param-use-after-free) |
| 2 | Zig 0.17.0 (SPIR-V) | `src/codegen/spirv/CodeGen.zig:1482` | invalidation | nested array constant: `id_scratch` slice written after the inner row grows it | repro + fix tested | [zig-bugs](https://github.com/marler8997/zig-bugs/tree/master/compiler/spirv-nested-array-constant-use-after-free) |
| 3 | Zig 0.17.0 (sparc64) | `src/codegen/sparc64/CodeGen.zig:1499` | invalidation | deep `else if` chain: `else_branch` pointer read after nested `airCondBr` grows `branch_stack` | repro + fix tested | [zig-bugs](https://github.com/marler8997/zig-bugs/tree/master/compiler/sparc64-else-if-chain-use-after-free) |
| 4 | Zig 0.17.0 (SPIR-V) | `src/codegen/spirv/CodeGen.zig:2060` | invalidation | tuple type with a tuple field: `member_types` slice written after the field type grows `id_scratch` | repro + fix tested; release compiler segfaults occasionally | [zig-bugs](https://github.com/marler8997/zig-bugs/tree/master/compiler/spirv-tuple-type-use-after-free) |
| 5 | Zig 0.17.0 (SPIR-V) | `src/codegen/spirv/CodeGen.zig:8683` | invalidation | call with a constant aggregate argument: `params` slice written after `resolve(arg)` grows `id_scratch` | repro + fix tested; release compiler segfaults occasionally | [zig-bugs](https://github.com/marler8997/zig-bugs/tree/master/compiler/spirv-call-constant-arg-use-after-free) |
| 6 | ghostty `ae0dc1b7` | `src/apprt/gtk/winproto/wayland/Globals.zig:78` | missing-errdefer (leak); the dangling listeners are what context-lifetime catches | `Globals` leaks on a failed roundtrip; `deinit` frees it while the registry and bound globals still have it as listener data | regression test for the leak fails before / passes after, on real libwayland | fix on local branch `gtkWaylandLeakFix`, not submitted |
| 7 | ghostty `e6076b3a` | `src/apprt/gtk/winproto/wayland.zig:270` | context-lifetime | `Window.deinit` doesn't destroy a pending xdg-activation token whose listener data is the `Window` | code reading; trigger is closing a window before the token's `done` event | not fixed |
