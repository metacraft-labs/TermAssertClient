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
just test-all        # the tests in every cell: orc, arc, refc, threads:off
just test-dev-shell  # the dev shell writes nothing into other repos (outside the shell)
just lint            # nim check + nixfmt --check + every test recipe runs in CI
just format          # nimpretty + nixfmt
```

## CI

Every test recipe runs in CI; none is manual-only.

| Recipe | Workflow, job |
|---|---|
| `test` (`repro test`), `build` | `ci-reprobuild.yml`, every OS |
| `test-orc`, `test-arc`, `test-refc`, `test-threads-off` (= `test-all`) | `ci.yml`, `test-matrix` (Linux) |
| `test-dev-shell` | `ci.yml`, `dev-shell` (Linux, outside the dev shell) |
| `lint` | `ci.yml`, `lint` |

`just lint` runs `tests/test_ci_reaches_every_test_recipe.sh`, which fails
when a `test` / `test-*` recipe is run by no workflow.

## Project structure

```
src/
  term_assert_client.nim          # public top-level - one file
tests/
  test_client_smoke.nim           # smoke test (constructor + URI handling)
  test_ci_reaches_every_test_recipe.sh  # every test recipe runs in CI
.github/workflows/ci.yml          # lint + test-all cells + dev-shell test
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
