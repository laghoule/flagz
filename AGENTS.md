# AGENTS.md

## Project

`flagz` is a Zig 0.17.1 port of Go's `flag` package. It provides an
instance-based `FlagSet` with typed errors, set-owned storage, Go-compatible
parsing and diagnostics, and custom flag values.

Read `README.md` first. It is the source of truth for the public API, ownership,
error messages, and deliberate differences from Go's `flag` package.

## Commands

Run these before finishing a change:

```sh
zig fmt --check src build.zig build.zig.zon
zig build test
zig build test -Doptimize=ReleaseSafe
```

Useful local commands:

```sh
zig build
zig build run -- -v -count 2 -ratio 1.5 -delay 500ms -name Zig
```

## Code style

- Follow [TigerStyle](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/TIGER_STYLE.md).
- Prefer explicit invariants, assertions, bounded functions, and simple control
  flow.
- Keep functions small and names clear, with units in names where applicable.
- Place unit tests next to the declaration they cover rather than at the end
  of the file. Inside a container, avoid local names that shadow declarations
  in that container (for example, use `flag_set` in `FlagSet` tests instead
  of `set`).
- Preserve existing naming and comment conventions; avoid unrelated rewrites.

## Architecture

- `src/root.zig`: public exports.
- `src/flag.zig`: `FlagSet`, `Flag`, `Value`, registration, parsing, and usage.
- `src/parse.zig`: Go-compatible scalar parsing and formatting.
- `src/main.zig`: demo CLI using the library.
- `build.zig`: library module, demo executable, and test steps.

## Invariants and compatibility

- Preserve Go-compatible parsing, formatting, and diagnostic behavior unless a
  change is intentional and documented.
- Keep the deliberate divergences listed in `README.md` intact; update both the
  README and tests if behavior intentionally changes.
- Failed registration must leave caller-provided targets unchanged. Failed
  parsing or setting must preserve the previous built-in value.
- Keep allocation ownership consistent with `README.md`: set-owned allocations
  are released by `FlagSet.deinit`, while caller-owned storage stays borrowed.
- Add or update unit tests for every behavior change.

## Workflow and repository rules

- Keep changes focused and avoid modifying unrelated files.
- Do not edit the license terms in `LICENSE`.
- GitHub Actions are pinned to full commit SHAs; preserve SHA pinning when
  editing workflows. Dependabot manages action updates.
- Do not commit, push, or rewrite Git history unless explicitly requested.
