# The test gate

`gate/gate.rkt` runs the tests of this tree and compares the results with a
baseline that is kept in the tree, one file for each platform. It answers one
question: did a change make anything worse on this machine?

It runs on the tree as it is built. Build first (`make base`, and `make bc-base`
for the BC suite), then:

```
racket/bin/racket -y gate/gate.rkt quick            # the suites that the changed paths call for
racket/bin/racket -y gate/gate.rkt quick --dry-run  # preview selected suites and files without running
racket/bin/racket -y gate/gate.rkt full             # everything
```

`-y` compiles `gate.rkt` again when its compiled form is out of date, as it is
after a version change.

Exit status 0 means no regression, no new failing test and no failure that
changed; 1 means that there is one; 2 means that the gate did not get to the
comparison (wrong arguments, or `quick` could not get the changed paths from
git). The report is printed and written to `.gate-out/report.md`; the output
of every test process is under `.gate-out/logs/`.

`racket/bin/racket gate/selftest.rkt` checks the gate itself: it runs a copy of
`gate.rkt` in a small stand-in tree. Run it after a change to `gate/`. Its
check of `memcap.rkt` samples two processes from several threads and checks the
values; it does not detect a buffer shared between the threads (hundreds of
millions of samples with a shared buffer gave no wrong value).

## When to run which

- `quick` before every commit. It looks at the paths changed since `--since <rev>`
  (default: the merge base with `$GATE_BASE`, or `HEAD~1`) and at the work tree,
  and maps them to suites; the table is `select-for-path` in `gate.rkt`. When
  `HEAD` has no parent and `$GATE_BASE` is not set, every path of `HEAD` counts
  as changed. `<rev>` and `$GATE_BASE` must name a commit; a renamed file counts
  under its old and its new path. When git fails (`<rev>` or `$GATE_BASE` names
  no commit, there is no merge base, the tree is not a repository), `quick`
  prints git's message and exits 2 without running a suite. A change
  to the crypto library, for example, runs the C tests, the crypto tests, the
  crypto primitives' core tests and every TLS and QUIC test. A runtime or
  library path that has targeted regression tests (intmap, rktrandom, places,
  ...) runs them in addition to the whole core suite of its VM, not instead
  of it. Typical time: 1 to 10 minutes.
- `full` before a merge, and on each platform that the change can affect. About
  20 minutes on a 16-core machine, plus the kernel gate on macOS.

A change to an I/O path also needs a throughput run; see `gate/bench`.

Run `full` on a machine that does nothing else: the `kernels` suite compares
running times with a limit of 2%, and other load on the machine makes it fail.
The tests run as `raco test --drdr` runs them: output on stderr is a failure, and
a test has 90 seconds unless a `config` submodule inside its `test` submodule
says otherwise (the gate passes a limit of 900). Try a new test that way before
committing it:

```
racket/bin/raco test --drdr path/to/test.rkt
```

## Suites

| suite | what runs |
|---|---|
| `core-cs`, `core-bc` | each file of `all.rktl` and `core-tests.rktl` in its own process; a file passes when it reports no errors and the process exits with 0 (the exit code is at the end of the log) |
| `rt` | `raco test --drdr` for each file under `pkgs/racket-test/tests`, `pkgs/net-test`, `pkgs/compiler-test`, `pkgs/racket-test-extra`, `pkgs/racket-tstring/tests`, `pkgs/tstring/tests` |
| `crypto` | `raco test` for each file under `racket/src/crypto/tests` |
| `rktasm` | `raco test` for each file under `racket/src/rktasm/test` |
| `clib` | the C tests of `racket/src/crypto/asm/tests/run-suite.sh lib` |
| `derived` | `make derived` changes the content of no generated source under `racket/src/cs/schemified`, `racket/src/bc`, `racket/src/rktio`, compared with the work tree right before the run, so uncommitted changes there do not count; the changed files are listed at the end of the log; `abort` when git cannot list the files or a listed file cannot be read. Compared: the content of the files that git lists (tracked, or untracked and not ignored). Not compared: ignored files, the target of a symbolic link whose own content stays the same, permission bits, and files whose name is not UTF-8 (full only) |
| `kernels` | `regen.sh check` and `regen.sh gate` (full only, macOS on aarch64) |
| `kernels-x86` | `asm/x86/regen-x86.sh check` (any host; needs the generated `racket/src/rktasm/x86/data/xed-x86.rktd`, skipped without it) and `gate` (x86-64 Linux; one row per kernel, `skip` where the CPU lacks the kernel's ISA: the harness prints `no <ISA>` and exits 2) (full only) |

`racket/bin/racket -y gate/gate.rkt run <suite> ...` runs named suites.

Not covered: the C tests of `racket/src/rkttls` (its Makefile needs OpenSSL 3.4
or later at a fixed path), the SVE runtime tests (they need an SVE machine), and
Windows.

## Baselines

`gate/baseline/<os>-<arch>.rktd` has one row for each test file:
`(suite name status tests errors)`. The gate compares by suite and name.

- A test that fails in the baseline and still fails the same way is reported as
  `same-failure` and does not fail the gate. The baseline records what is broken
  on that platform; it is not a list of what may stay broken.
- On a platform with no baseline file, every row that does not pass is a
  `new-failure` and fails the gate.
- A baseline row that the run covers and has no row for is reported as `missing`
  and fails the gate: a test file that was removed or renamed, a suite that was
  skipped (`racketbc` not built) or that ended before its rows. `full` covers
  every suite, `run` the named ones, `quick` what it selected, and `compare` the
  suites that have a row in the results file.
- After a change that adds, removes or renames tests or fixes failing ones, run `full
  --update-baseline` on each platform and commit the files with the change. Read
  the diff of the baseline before committing it: a row that goes from `pass` to
  anything else is a regression that the update would hide.
- `gate/known-unstable.rktd` lists tests whose result depends on something
  outside the tree (an outside host, timing). Their failures are reported but do
  not fail the gate.

## Limits

Every test process runs in its own process group with a memory limit
(`MEM_LIMIT_GB`, default 8) and a time limit (`CORE_TIMEOUT` 1500 s, `RT_TIMEOUT`
900 s). macOS has no address-space limit that works with compressed memory, so
the limit is enforced by sampling the footprint of the group once a second
(`memcap.rkt`). In group mode, a timeout or a memory limit kills the whole
group.

## Processes left running

A test must not leave processes running. The gate follows every process that
descends from a test process (`procs.rkt`), also one that leaves the process
group, as the REPL that `script(1)` starts on a pty does:

- On macOS, every process records the never-reused id of the process that
  started it, and that record survives reparenting; on Linux, the gate also
  puts `GATE_PROC_TAG` in the environment of the test and looks for it in
  `/proc/<pid>/environ`. Snapshots are taken every 0.1 s without starting
  `ps`; a process whose parent started and ended between two snapshots is not
  seen.
- When the test is done, a followed process that still runs is described at
  the end of the test's log (ps line, working directory, stack sample with
  `sample` on macOS or `gdb` on Linux), stopped with SIGTERM and then SIGKILL,
  and the test's row gets the status `leaked`.
- On a timeout or a memory limit, the running processes are described before
  they are killed, so the log shows where the test was stuck.
- If following the processes fails (an error in the gate itself), the
  followed processes and the test's process group are killed with SIGKILL,
  the error is at the end of the test's log, and the row gets the status
  `abort`; the gate goes on with the other tests.
- Followed processes are listed in `.gate-out/procs/gate-<pid>.rktd`. A gate
  that starts stops the processes listed by gates that are no longer running
  (killed before they could clean up) and describes them in
  `.gate-out/stale-processes.log`.

`gate/run-capped.rkt` does the same for one command run by hand, and is also a
`timeout(1)` for macOS:

```
racket/bin/racket gate/run-capped.rkt --timeout 600 -- racket/bin/raco test path/to/test.rkt
racket/bin/racket gate/run-capped.rkt --reap-stale
```

It exits with the command's status, or 124 (time limit), 125 (memory limit),
123 (the command exited with 0 but left processes running), 70 (following the
processes failed; they are killed, and the next run stops any that survive);
see the head of the file for the options.

The gate sets `PLTADDONDIR` to `.addon` in the tree when that directory exists
and the variable is not set, so that the tests do not see packages of the user.
