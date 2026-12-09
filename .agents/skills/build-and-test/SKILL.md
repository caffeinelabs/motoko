---
name: build-and-test
description: Build the Motoko compiler (moc) and run tests in the motoko repo. Use when the user asks to build, compile, rebuild, run tests, run test-runner, or verify changes to OCaml source files.
---

# Build and Test — Motoko Compiler

## Environment Setup

The repo uses [nix-direnv](https://github.com/nix-community/nix-direnv) to
automatically load the nix dev environment. The `.envrc` at the repo root calls
`use flake`, and nix-direnv caches the result in `.direnv/`.

### Setup snippet (run once per shell session)

```bash
cd "$(git rev-parse --show-toplevel)"
eval "$(direnv export bash 2>/dev/null)"
unalias moc 2>/dev/null
```

This navigates to the repo root (works from any subdirectory or worktree),
then loads the cached nix environment (~500ms, instant after first run). PATH is
set so GNU tools (`paste`, `sed`, `grep`) take precedence over macOS system tools,
and all project env vars (`MOTOKO_BASE`, `MOTOKO_CORE`, etc.) are set. Shell state
persists across subsequent calls, so this only needs to run once.

**Important**: The `unalias moc` is still needed. The user's shell may have
`moc` aliased to a mops-installed version (e.g. `moc=$(mops toolchain bin moc)`).
In zsh, **aliases take precedence over PATH**, so even with the correct PATH,
`run-test` would silently use the wrong `moc`. Always verify with `which moc` —
it should print the local `bin/moc` or `src/moc` path, not a mops path.

**Important**: Stay in the repo root. Both `test-runner` and `dune build --root src`
expect to be run from there. `test-runner` will fail silently if the expected
test directories are not found relative to cwd.

## Building

The dune project root is `src/`, not the repo root.

```bash
# Full build — all native exes, JS targets, and inline tests (recommended)
dune build --root src

# Fast build — only the moc native binary
dune build --root src exes/moc.exe
```

Use `dune build` (all targets) to catch errors in JS targets (`moc.js`,
`moc_interpreter.js`) and other executables (`mo-ld`, `didc`, etc.)
that `dune build exes/moc.exe` would miss.

`src/moc` is a symlink to `_build/default/exes/moc.exe`.

Alternatively, `src/Makefile` wraps dune with convenient targets:

```bash
make -C src          # build all native exes + grammar (equivalent to dune build)
make -C src moc      # build just moc
```

The user typically runs `dune build -w` in a separate terminal for continuous rebuilds.
If the user says they have a watch build running, skip the build step — `src/moc` is
already up to date.

## Running Tests

Tests live in `test/` with subdirectories per category: `fail/`, `run/`, `run-drun/`,
`trap/`, etc. Use `test-runner` (a Rust tool in the nix shell) to run tests. It wraps
`run-test`, runs tests in parallel (8 threads), and automatically applies the
correct flags per test category (`-t` for fail, `-d` for run-drun, etc.).

**All `test-runner` commands must be run from the repo root. Always pass `-b`
for batch mode** (the interactive picker doesn't work for agents).

### Examples

```bash
test-runner -baf fail/             # all fail tests + accept changes (~25s)
test-runner -baf contextual-dot    # word match — all tests with "contextual-dot" in the path
test-runner -baf "lambda.*"        # regex match
test-runner -bf fail/              # run without accepting (check for diffs)
```

### Flags

| Flag | Purpose |
|------|---------|
| `-a` | Accept: update `ok/` files with actual output |
| `-f <pattern>` | Filter tests by name (word match or regex) |
| `--in-file` | Match filter against test *output* file contents instead of names |
| `--just-tc` | Typecheck only (overrides per-category defaults) |

Never update expected output manually — always use `-a` to accept changes.

**Avoid running full `run/` or `run-drun/` suites locally** — `run/` takes ~1–2
minutes, `run-drun/` significantly longer. The full `fail/` suite is fine (~25
seconds). For `run/` and `run-drun/`, prefer running only the specific tests
relevant to your change:

```bash
test-runner -baf some-test         # targeted by name pattern
```

### Pitfalls

- **`-f` and `-j` take a value, so put a value-taking flag last in a group.**
  `-baf fail/` works, but `-bfa fail/` reads `a` as the filter and `fail/` as a
  path, and reports `No tests matched the filter "a"`. Write
  `test-runner -ba -j 8 test/fail` or `test-runner -ba -j 8 -f fail/`.
- **Rebuild after your last `src/` edit, then accept.** A build that started
  before an edit, such as a background or watch build, records the old behavior
  in the goldens you accept against it.
- **Build the RTS.** `rts/mo-rts.wasm` and `rts/mo-rts-debug.wasm` are not
  checked in. Run `make -C rts` in a fresh worktree and after pulling RTS
  changes. Without them every compile step fails, and `-a` overwrites goldens
  with the failure. To recover, build the RTS, re-run the same accepting
  command, and check `git status --short test/` for leftovers.
- **An unexpected new `.tc.ret.ok` in `test/run/ok/` or `test/run-drun/ok/`
  means the test stopped at a type error**, so its run steps never ran. Check
  for one after accepting.

### Writing tests

- Extend the test that already covers the feature instead of adding an
  overlapping file: grep the goldens for the error code or message, and the
  `.mo` files for the construct. A flag such as `-W`/`-A` needs no test of its
  own if an existing test already passes it.
- Append new cases at the end of the file, so the line numbers in the existing
  goldens don't shift.
- To run one test against the debug RTS, add `//MOC-FLAG --sanity-checks`:
  `moc` links `mo-rts-debug.wasm` when sanity checks are on. RTS
  `debug_assert!`s and IDL bounds checks then trap deterministically in every
  CI job, instead of only in the `run-debug` and `drun-debug` jobs.

### Unit tests and other suites

- `make -C src unit-tests` defaults to `--profile=release`, which skips the
  `ppx_expect` inline tests, such as the parser recovery tests in
  `src/mo_frontend/test_recovery.ml`. Run them as CI does:
  `make -C src unit-tests DUNE_OPTS=--display=short`, and accept with
  `make -C src unit-tests-accept DUNE_OPTS=--display=short`.
- `test/mo-idl` needs `make -C src didc` first. An accepting run without it
  overwrites the `*.didc*.ok` goldens with the missing-binary error. To recover,
  build `didc`, re-run, and check `git status --short test/`.
- These CI checks don't need a `moc` build and run quickly:
  `nix build --no-link -L .#check-error-codes .#check-grammar .#check-formatting`.

## JS Tests

```bash
nix build .#js.moc .#js.moc_interpreter .#js.didc -L
```

Builds JS artifacts and runs matching tests in `test/` (e.g. `test/test-moc.js`).

## Test File Conventions

- `//MOC-FLAG --some-flag`: extra flags passed to `moc`
- `//MOC-ENV VAR=value`: environment variables for the test
- `//SKIP ext`: skip a specific output extension
- `//FILTER ext <cmd>`: pipe test output for phase `ext` through `<cmd>` before
  comparing (e.g. `//FILTER comp grep -e passed`)
- `//CALL ingress <method> "DIDL\x00\x00"`, `//CALL query <method> <payload>`,
  `//CALL upgrade ""`: `test-runner` turns these into calls on the test's
  canister (it fills in the canister ID) and runs them on PocketIC after
  installing it. **Without a `//CALL` line, a `run-drun/` test only installs
  the canister**: its methods are never invoked, and a test of a method
  silently passes with empty output.
- `//OR-CALL`: like `//CALL` but removes the line when interpreting, allowing
  different behaviour between interpreter and `drun`
- Expected outputs go in `ok/` subdirectory as `testname.ext.ok`
- Actual outputs go in `_out/` (gitignored)

## Troubleshooting

**`test-runner should be run from the top-level repo directory`**:
You are not in the repo root. `test-runner` checks for `test/` subdirectories
relative to cwd and runs nothing if they are missing. Run
`cd "$(git rev-parse --show-toplevel)"` first.

**`paste: illegal option` or `sed: first RE may not be empty`**:
Nix environment not loaded. Run the setup snippet above. If `direnv export`
fails, check that `direnv allow` was run in the repo root.

**`library not found for -lm`**:
Nix environment not loaded. Run the setup snippet above.

**`moc: target src/moc not built yet`**:
Run `dune build --root src exes/moc.exe`.

**Wrong `moc` version (from mops/system)**:
Run `unalias moc 2>/dev/null`. In zsh, aliases shadow PATH lookups, so a mops alias
will win even with the correct PATH. Verify with `which moc` — it should show the
local `bin/moc` or `src/moc` path, not a mops path.
