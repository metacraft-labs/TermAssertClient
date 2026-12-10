## Justfile - TermAssertClient.

set shell := ["bash", "-eu", "-o", "pipefail", "-c"]

alias t := test
alias fmt := format

src-paths := "--path:src --path:tests"
nim-flags := "--styleCheck:usages --styleCheck:error"

tests := "tests/test_client_smoke.nim tests/test_nimcache_is_worktree_local.nim"

# `build` and `test` go through the reprobuild graph (`repro.nim`), which has
# one compile edge and one run edge per file of `tests` above, at the
# orc/release/threads:on point with the same flags. `build` compiles every
# test file; `test` compiles and runs them. CI runs the same commands. The
# matrix recipes below (`test-orc`, `test-arc`, ...) call the compiler
# directly; CI runs each of them (`matrix` in .github/workflows/ci.yml).
build:
    repro build

test:
    repro test

test-orc:
    just _matrix orc release on

test-arc:
    just _matrix arc release on

test-refc:
    just _matrix refc release on

test-threads-off:
    just _matrix orc release off

test-all: test-orc test-arc test-refc test-threads-off

_matrix mm mode threads:
    @mkdir -p test-logs
    @for t in {{tests}}; do \
      echo "[{{mm}}/{{mode}}/threads:{{threads}}] $t"; \
      nim c {{nim-flags}} {{src-paths}} \
        --mm:{{mm}} -d:{{mode}} --threads:{{threads}} \
        -r $t 2>&1 | tee -a test-logs/{{mm}}-{{mode}}-threads-{{threads}}.log; \
    done

lint: lint-nim lint-nix lint-ci

lint-nim:
    @mkdir -p test-logs
    nim check {{nim-flags}} {{src-paths}} --mm:orc src/term_assert_client.nim 2>&1 | tee test-logs/lint-nim.log
    @for t in {{tests}}; do \
      echo "Checking $t"; \
      nim check {{nim-flags}} {{src-paths}} --mm:orc --threads:on $t 2>&1 | tee -a test-logs/lint-nim.log; \
    done

lint-nix:
    nixfmt --check flake.nix

# Every test recipe of this Justfile is run by a workflow under .github/workflows,
# or AGENTS.md lists it as manual-only with the reason.
lint-ci:
    bash tests/test_ci_runs_every_test_recipe.sh

format: format-nim format-nix

format-nim:
    @if command -v nimpretty >/dev/null 2>&1; then \
      nimpretty src/term_assert_client.nim tests/*.nim; \
    else \
      echo "nimpretty not available; skipping Nim formatting"; \
    fi

format-nix:
    nixfmt flake.nix

bump-version version:
    sed -i 's/^version[[:space:]]*=.*/version       = "{{version}}"/' term_assert_client.nimble

bench:
    @echo "TermAssertClient has no benchmark suite — it's a tiny IPC stub."

bench-quick:
    just bench

clean:
    rm -rf test-logs .nimcache nim-cache
    find tests -maxdepth 1 -type f -executable -name "test_*" -not -name "*.nim" -delete

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes; CI runs it
# in its own job (`dev-shell` in .github/workflows/ci.yml).
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh
