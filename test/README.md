The Motoko test suite
==========================

Commands
--------

Run these either in the top level directory, or in one of the subdirectories.

* `make`

   Runs all tests, fails if any fail.

* `make accept`

   Refreshes all output

* `make clean`

   Cleans

You can also run individual tests, for example:

    run-test run/fac.mo

to run and

    run-test -a run/fac.mo

to accept. `run-test` takes the flags `-a` (accept), `-d` (drun), `-p` (perf),
`-t` (typecheck only), `-i` (IDL) and `-s` (silent); see the `Makefile` in each
subdirectory for the right flags for that directory.

For anything more than a single file, use `test-runner` instead: it runs tests
in parallel and infers the per-directory `run-test` flags from the path, so the
`Makefile` flags above are not needed. Pass a path that still contains the
directory's name (`test/fail`), because that is what the flag inference matches
on — `cd`ing into the directory and passing `.` silently loses the `-d`/`-t`
flags. From the repo root:

    test-runner -b test/fail           # a directory
    test-runner -b -a test/fail        # ...and accept/regenerate ok/
    test-runner -b -j 10 test/run-drun # cap the parallelism

Only `run/`, `run-drun/`, `fail/` and `trap/` are covered. Elsewhere it would
find the tests but run them with the wrong flags — `mo-idl/` needs `-i`, and
`perf/` and `bench/` need `-p` — so use `make` in those directories.

Adding a new test
-----------------

1. Create `foo.mo` (or similar, see below)
2. Run `make accept` (or, more targeted, `run-test -a foo.mo`)
3. Add `foo.mo` and `ok/foo.*.ok` to git.

`run-test` takes various flags, e.g. `-d` to compile actors instead of program,
`-p` for performance measurements. Each subdirectory has a `Makefile` specifying
these flags. For the four directories `test-runner` knows about, `make all` and
`make accept` run the tests in parallel instead of one at a time.

Kinds of tests
--------------

`run-test` supports different kinds of tests:

### Single Motoko file tests

These consist of a single Motoko file, e.g. `foo.mo`, which will be
typechecked, interpreted (in various variants) and run on `wasmtime` or (with
`-d`) `drun`.

With comments of the form `//SKIP run-low` individual phases can be skipped.
Similarly, mentioning the `uname` output (like `//SKIP Darwin`) skips the test
when running on that OS.

Comments of the form `//MOC-FLAG --package prim .` pass additional flags to
`moc`.

Comments of the form `//CALL` will be picked up and passed to `drun` as additional calls to be made.  The variant `//OR-CALL` will
remove that line. This allows different behavior with the interpreter and in
`drun`. See existing files for details.

### Multiple Motoko test files

These only make sense with `-d`. Create a `foo.drun` file that is a mostly
unmodified input with one exception: You can reference `foo/bar.mo` files where
`drun` expects a `.wasm` file. `run-test` will find these files, compile them
to `.wasm` and put that file name into the script before passing it to `drun`.

Besides `install`, `upgrade`, `ingress` and `query`, a script can `submit` an
ingress call without awaiting it, `tick` a number of rounds (one second each)
and `add_cycles` to a canister; see `test-runner/src/test_runner.rs`. An
`# APPLICATION-SUBNET` line runs it on an application subnet, which, unlike the
default system subnet, charges cycles.

### Shell files

Files named `foo.sh` will simply be executed.

### `.wat` files

Files named `foo.wat` expect a corresponding `.c` file and are used to test
`mo-ld`. See `ld/` for examples.

### `.did` files

Files named `foo.did` will be passed through the `didc` file checker,
pretty-printer, the pretty-printed file will be checked again. It also generates
JS bindings, which will be parsed by `node`.


Running as a `nix` derivation
-----------------------------

You can run the test suite from the `motoko` (top-level) directory as:

``` shell
$ nix-build -A tests
```

You can also run individual directories via, say,

``` shell
$ nix-build -A tests.run-drun
```

Running WASI tests in the browser
---------------------------------

The browsers provide a developer console that supports some support for
stepping through wasm (including pretty-printing WASM, breakpoints, stepping).
Together with the ability to print, this can be useful for debugging.

You can easily run any of the tests in `test/run` in the browser as follows:

* Make sure they are built:
  ```
  make -C run
  ```
  (or just `run-test run/empty.mo` to just build a single one.)

* Run the python web server:
  ```
  python3 -m http.server
  ```
  (It likely has to be this one, as the script parses the directory listing)

* Open the URL that this command tells you, likely http://0.0.0.0:8000/

Now you can select the test you are interested from the drop down. It will load the wasm and run it. You can open the debugger, insepct the wasm, set breakpoints.

Use the _Reload_ button if you have changed the `.wasm.`;
use the _Rerun_ button if you want to rerun from the beginning without reloading, e.g. after setting break points.

Randomised testing
------------------

See `README.md` in the `random/` subdirectory.

Performance regression testing
------------------------------

The purpose of the `perf/` directory is to have a small (\<20) set of test
programs representative of real use of Motoko.

For these tests the test suite records the following numbers:

* Size of the produced Wasm binary.
* Cycles consumed by a single run in drun

The numbers are written to the file specified by `$PERF_OUT` (and end up being
the output of the nix derivation `tests.perf`).

The format is a simple CSV format, as consumed by
[gipeda](https://github.com/nomeata/gipeda).

Every PR reports a summary of changes to these numbers to the PR.

Compile-time performance
------------------------

`compile-perf.py` measures what `moc` itself spends: instructions, allocated
memory, and peak heap, for a few generated programs that grow in the ways large
applications do. CI adds the table to the performance comment on PRs from this
repository. To compare two builds yourself (one to three minutes, needs
`valgrind` on Linux):

    git worktree add ../base $(git merge-base origin/master HEAD)
    make -C ../base/rts && make -C ../base/src moc
    make -C rts && make -C src moc
    test/compile-perf.py ../base/src/moc src/moc

To find what got more expensive, run one program with `--only`, and profile
`moc` with `perf record` or `valgrind --tool=callgrind`.

Candid test suite
-----------------

To run the candid test suite, just run the

    candid-tests

command.

To run it against a local copy of the test data, pass `-i ../candid/tests/`.

To mark certain tests as known-to-be-failing, pass `--expect-fail` in the
invocation to `candid-tests` in `default.nix`.

To view the generated Motoko code for the tests, pass `--diag`.

See `candid-tests --help` for instructions.
