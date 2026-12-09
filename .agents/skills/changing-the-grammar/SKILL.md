---
name: changing-the-grammar
description: Change the Motoko parser in the motoko repo (src/mo_frontend/parser.mly and lexer.ml). Use when adding or changing syntax, resolving menhir conflicts, moving precedence levels, or when the published grammar in doc/md/examples/grammar.txt or the parser's error-message printer needs updating.
---

# Changing the grammar

For building and running tests, see the `build-and-test` skill.

## Conflicts

`src/mo_frontend/dune` runs menhir with `--strict`, so any new shift/reduce or
reduce/reduce conflict fails the build, and so does a precedence level or
`%prec` that menhir reports as never useful. The build output only counts the
conflicts. To see each one with an example input, run menhir on a scratch copy
with `--explain` and read `parser.conflicts`:

```bash
mkdir -p /tmp/grammar && cp src/mo_frontend/parser.mly /tmp/grammar/
(cd /tmp/grammar && menhir --explain parser.mly; cat parser.conflicts)
```

Menhir then stops with an error about unknown nonterminal types. That error
comes from the code back end, which needs dune's type inference, and doesn't
affect the conflict report. An empty `parser.conflicts` means no conflicts.

## Precedence

- A production takes the precedence of its rightmost terminal unless it has a
  `%prec`. If that terminal has no declared precedence, such as `ID`, or the
  production has no terminal at all, it needs an explicit `%prec` to take part
  in conflict resolution.
- The order of the `%nonassoc`/`%left`/`%right` levels is load-bearing. Read the
  comments above `EXP_NO_JUXTA` and `EXP_ATOM` in `parser.mly` before moving or
  adding a level.

## Mode parameters

Expression nonterminals take mode parameters: `ob(X, DEAD)` is `X`, and
`bl(X, DEAD)` is a stand-in whose token the lexer never emits, so that
alternative is dead in that mode. Read the comment above `%inline ob` in
`parser.mly` before adding one. In short, guard only an alternative that starts
with the conditional part, never a token in the middle of a production.

## Error-message printer

`src/mo_frontend/printers.ml` maps every terminal and every nonterminal
instantiation (`X (N N_…)`) to a name and an example for syntax-error messages.
The match has no wildcard, so adding a nonterminal or changing its parameters
means adding or renaming `N_…` cases there. Menhir generates the constructor
names; after a build, find them in `src/_build/default/mo_frontend/parser.mli`.

## Recovery tests

Parser changes usually change the `ppx_expect` tests in
`src/mo_frontend/test_recovery.ml`. The `build-and-test` skill says how to run
and accept them; the default `make -C src unit-tests` skips them.

## Published grammar

CI's `check-grammar` compares `doc/md/examples/grammar.txt` with what
`src/gen-grammar/gen-grammar.sh` generates from `parser.mly`. After a grammar
change, regenerate it:

```bash
make -C src grammar
rm -f src/parser.mly.???   # temp copy the script leaves behind
```

The script needs `obelisk` from the nix shell. It maps parameterized
nonterminal names back to plain ones with `sed`, in `gen-grammar.sh` and
`gen-grammar/grammar.sed`. If a new parameter shape shows up raw in the output,
add a mapping there.
