# TermAssertClient

Companion client library for child processes coordinating with a
[TermAssert](../TermAssert) harness.

## What this library does

A child process spawned under TermAssert receives the harness IPC URI
in the `TERM_ASSERT_URI` environment variable. The child can then call
`connectHarness()` and request screenshots / a clean exit / a health
check via tiny line-delimited JSON messages.

This library deliberately avoids any pty / libvterm dependency so
production app code can ship a "request screenshot under test" hook
without dragging in the full harness stack.

## Status

This library lands as part of IsoNim-TUI's **M28** milestone alongside
the main [TermAssert](../TermAssert) repo. Public, MIT-licensed.

## Commands

```sh
just build           # repro build: compile every test (the repro.nim graph)
just test            # repro test: run the tests (the repro.nim graph)
just lint            # nim check + nixfmt --check + CI reaches every test recipe
just test-all        # the ORC, ARC, REFC and threads-off cells (direct nim c)
just test-dev-shell  # entering the dev shell elsewhere writes nothing there
just format          # nimpretty + nixfmt
```

## CI

`.github/workflows/ci-reprobuild.yml` runs `repro build` and `repro test`
(`just build`, `just test`), whose graph builds and runs the tests at the
orc/release/threads:on point. `.github/workflows/ci.yml` runs `just lint`, each
cell of `just test-all` (`test-orc`, `test-arc`, `test-refc`,
`test-threads-off`) as its own Linux job, and `just test-dev-shell`.

`just lint` fails when a test recipe of the `Justfile` is neither run by a
workflow nor listed below with the reason
(`tests/test_ci_runs_every_test_recipe.sh`).

### Manual-only test recipes

None: CI runs every test recipe. List one here as
``- `just <recipe>`: <why CI cannot run it>``.

## Project structure

```
src/
  term_assert_client.nim          # public top-level - one file
tests/
  test_client_smoke.nim           # smoke test (constructor + URI handling)
  test_ci_runs_every_test_recipe.sh  # every test recipe runs in CI (just lint)
.github/workflows/ci.yml          # lint, test-all cells, dev-shell test
flake.nix                         # nix devShell
Justfile                          # build/test/lint/format
term_assert_client.nimble         # single-source-of-truth version
```

## Quick example

```nim
import term_assert_client

var client = connectHarness()  # reads $TERM_ASSERT_URI by default
client.requestScreenshot("checkpoint_1")
client.requestExit(0)
quit(0)
```

## Wire protocol

```text
-> {"cmd": "screenshot", "label": "main_menu"}
<- {"ok": true}
-> {"cmd": "exit", "code": 0}
<- {"ok": true}
-> {"cmd": "ping"}
<- {"ok": true, "pong": true}
```

## Specs

Design documents, plans and open issues for this repository are kept in the
maintainers' project-management repository, which is not public. Contributors
without access should open a GitHub issue here.
