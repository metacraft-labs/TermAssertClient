#!/usr/bin/env bash
# Every test recipe of the Justfile is run by a CI workflow, or AGENTS.md lists
# it as manual-only with the reason.
#
# A test recipe is a public recipe named `test` or `test-<something>`. It counts
# as run by CI when a `run:` command of a workflow under .github/workflows,
# after an optional `nix develop --command` or `dev-exec` prefix, is
#   * `just <recipe>`, or
#   * the recipe's own one-line body (`just test` is `repro test`, which
#     ci-reprobuild.yml runs as such), or
# when the recipe has no body and every recipe it depends on is run by CI
# (`test-all` is the four matrix cells).
#
# A recipe that cannot run in CI is listed in AGENTS.md under the heading
# "Manual-only test recipes" as a bullet "- `just <recipe>`: <reason>".
#
# The recipes and their dependencies come from `just` itself (`--summary`,
# `--show`), so the Justfile's own parser decides what a recipe is.
#
#   bash tests/test_ci_runs_every_test_recipe.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

command -v just >/dev/null || { echo "FAIL: just is not on PATH" >&2; exit 1; }
shopt -s nullglob
workflows=(.github/workflows/*.yml .github/workflows/*.yaml)
[ "${#workflows[@]}" -gt 0 ] || { echo "FAIL: no workflow under .github/workflows" >&2; exit 1; }

# Every command a workflow step runs, one per line: the value of a one-line
# `run:` and each line of a `run: |` / `run: >` block. A `${{ matrix.<key> }}`
# in a command is expanded to each value of the workflow's inline matrix list
# `<key>: [a, b, ...]`, one command per value.
workflow_commands() {
  awk '
    function indent(s) { match(s, /^ */); return RLENGTH }
    function emit(line,   key, n, i, vals, out) {
      if (match(line, /\$\{\{ *matrix\.[A-Za-z0-9_-]+ *\}\}/)) {
        key = substr(line, RSTART, RLENGTH)
        sub(/^\$\{\{ *matrix\./, "", key); sub(/ *\}\}$/, "", key)
        if (!(key in matrix)) { print line; return }
        n = split(matrix[key], vals, /,/)
        for (i = 1; i <= n; i++) {
          gsub(/^[ "\047]+|[ "\047]+$/, "", vals[i])
          out = line
          sub(/\$\{\{ *matrix\.[A-Za-z0-9_-]+ *\}\}/, vals[i], out)
          emit(out)
        }
        return
      }
      print line
    }
    # First pass: the inline matrix lists.
    FNR == NR {
      if ($0 ~ /^[[:space:]]*[A-Za-z0-9_-]+:[[:space:]]*\[.*\][[:space:]]*$/) {
        key = $0; sub(/^[[:space:]]*/, "", key); sub(/:.*/, "", key)
        list = $0; sub(/^[^[]*\[/, "", list); sub(/\][[:space:]]*$/, "", list)
        matrix[key] = list
      }
      next
    }
    inblock {
      if ($0 ~ /^[[:space:]]*$/) next
      if (indent($0) > blockindent) { line = $0; sub(/^ +/, "", line); emit(line); next }
      inblock = 0
    }
    /^[[:space:]]*(- )?run:[[:space:]]*[|>][-+]?[[:space:]]*$/ { inblock = 1; blockindent = indent($0); next }
    /^[[:space:]]*(- )?run:[[:space:]]*[^[:space:]]/ { line = $0; sub(/^[[:space:]]*(- )?run:[[:space:]]*/, "", line); emit(line) }
  ' "$1" "$1"
}
ci_commands="$(for wf in "${workflows[@]}"; do workflow_commands "$wf"; done | sed -E \
  -e 's/[[:space:]]+$//' \
  -e 's/^nix develop( [^ ]+)* (--command|-c) //' \
  -e 's/^dev-exec //')"

ran_by_ci() { grep -qxF -- "$1" <<<"$ci_commands"; }

# Bullets of the "Manual-only test recipes" section of AGENTS.md.
manual_only="$(awk '
  /^#+ / { insection = ($0 ~ /^#+ Manual-only test recipes[[:space:]]*$/); next }
  insection && /^- `just [^`]+`: *[^ ]/ { line = $0; sub(/^- `just /, "", line); sub(/`.*/, "", line); print line }
' AGENTS.md)"

declare -A state # recipe -> reached | visiting | unreached
reached() {
  local recipe="$1" header deps body dep
  case "${state[$recipe]:-}" in
    reached) return 0 ;;
    visiting | unreached) return 1 ;;
  esac
  state[$recipe]=visiting
  if ran_by_ci "just $recipe" || grep -qxF -- "$recipe" <<<"$manual_only"; then
    state[$recipe]=reached
    return 0
  fi
  # `just --show`: comment lines, then `name params: deps`, then the body.
  header="$(just --show "$recipe" | grep -v '^#' | head -n 1)"
  deps="${header#*:}"
  body="$(just --show "$recipe" | grep -v '^#' | tail -n +2 | sed -E 's/^[[:space:]]+@?//' | grep -v '^$' || true)"
  if [ -n "$body" ] && [ "$(wc -l <<<"$body")" -eq 1 ] && ran_by_ci "$body"; then
    state[$recipe]=reached
    return 0
  fi
  if [ -z "$body" ] && [ -n "${deps// /}" ]; then
    for dep in $deps; do
      reached "$dep" || { state[$recipe]=unreached; return 1; }
    done
    state[$recipe]=reached
    return 0
  fi
  state[$recipe]=unreached
  return 1
}

recipes="$(just --summary | tr ' ' '\n' | grep -E '^test(-.+)?$' || true)"
[ -n "$recipes" ] || { echo "FAIL: the Justfile defines no test recipe" >&2; exit 1; }

missing=()
for recipe in $recipes; do
  if reached "$recipe"; then
    echo "ok: $recipe"
  else
    missing+=("$recipe")
  fi
done

if [ "${#missing[@]}" -gt 0 ]; then
  echo "FAIL: no workflow runs these test recipes and AGENTS.md does not list them as manual-only: ${missing[*]}" >&2
  exit 1
fi
echo "PASS: every test recipe is run by CI or listed as manual-only"
