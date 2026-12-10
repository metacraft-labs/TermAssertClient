#!/usr/bin/env bash
# Every test recipe of the Justfile is run by a CI workflow.
#
# A test recipe is `test` or any `test-*` recipe. A recipe counts as run when a
# non-comment line of `.github/workflows/*.yml` calls `just <recipe>`, or runs
# the recipe's one-line body verbatim (`repro test` for `test`), or when a
# recipe that counts as run depends on it or calls `just <recipe>` in its body.
# A recipe with no body of its own (`test-all`) counts as run when every
# recipe it depends on does. A test recipe that no workflow reaches is never
# executed by CI, so a regression in that configuration lands unnoticed.
#
#   bash tests/test_ci_reaches_every_test_recipe.sh
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
JUSTFILE="$REPO/Justfile"
WORKFLOWS=("$REPO"/.github/workflows/*.yml)

[ -f "$JUSTFILE" ] || { echo "FAIL: no Justfile at $JUSTFILE" >&2; exit 1; }
[ -e "${WORKFLOWS[0]}" ] || { echo "FAIL: no workflow under $REPO/.github/workflows" >&2; exit 1; }

# The commands the workflows run: every line that is not a YAML comment or a
# `name:` key (a step named `repro test` runs nothing).
workflow_lines="$(cat "${WORKFLOWS[@]}" | grep -Ev '^[[:space:]]*(#|$)|^[[:space:]]*(-[[:space:]]+)?name:')"

# One record per recipe, fields separated by \x1f: name, deps, calls and body.
# `deps` and `calls` list space-separated recipe names (`calls`: the targets
# of its `just <x>` lines); `body` is the recipe's one command line, kept
# verbatim to match against the workflows, and empty for any other body.
recipes="$(awk '
  function flush() {
    if (name != "") printf "%s\037%s\037%s\037%s\n", name, deps, calls, (nbody == 1 ? only : "")
    name = ""
  }
  /^[[:space:]]+[^[:space:]]/ {
    if (name == "") next
    line = $0; sub(/^[[:space:]]+/, "", line); sub(/^@/, "", line)
    if (line ~ /^#/) next
    nbody++; only = line
    rest = line
    while (match(rest, /(^|[^A-Za-z0-9_-])just[[:space:]]+[A-Za-z_][A-Za-z0-9_-]*/)) {
      target = substr(rest, RSTART, RLENGTH); sub(/.*just[[:space:]]+/, "", target)
      calls = calls " " target
      rest = substr(rest, RSTART + RLENGTH)
    }
    next
  }
  { flush() }
  /^(set|alias|export|import|mod)[[:space:]]/ { next }
  /^[A-Za-z_][A-Za-z0-9_-]*[[:space:]]*:=/ { next }
  /^@?[A-Za-z_][A-Za-z0-9_-]*([[:space:]]+[^:]*)?:([^=]|$)/ {
    header = $0; sub(/^@/, "", header)
    name = header; sub(/[[:space:]:].*/, "", name)
    deps = header; sub(/^[^:]*:/, "", deps); sub(/#.*/, "", deps)
    gsub(/[[:space:]]+/, " ", deps); sub(/^ /, "", deps); sub(/ $/, "", deps)
    calls = ""; nbody = 0; only = ""
  }
  END { flush() }
' "$JUSTFILE")"

declare -A deps calls body reached
names=()
while IFS=$'\037' read -r name d c b; do
  names+=("$name")
  deps[$name]="$d"
  calls[$name]="$c"
  body[$name]="$b"
done <<< "$recipes"

[ "${#names[@]}" -gt 0 ] || { echo "FAIL: no recipe found in $JUSTFILE" >&2; exit 1; }

# Directly run by a workflow.
for name in "${names[@]}"; do
  if grep -Eq "(^|[^A-Za-z0-9_-])just[[:space:]]+${name}([^A-Za-z0-9_-]|$)" <<< "$workflow_lines"; then
    reached[$name]=1
  elif [ -n "${body[$name]}" ]; then
    while IFS= read -r line; do
      line="${line%"${line##*[![:space:]]}"}"
      case "$line" in
        *" ${body[$name]}" | *":${body[$name]}" | "${body[$name]}") reached[$name]=1; break ;;
      esac
    done <<< "$workflow_lines"
  fi
done

# Close over dependencies, `just <x>` calls, and body-less aggregates.
changed=1
while [ "$changed" = 1 ]; do
  changed=0
  for name in "${names[@]}"; do
    if [ -n "${reached[$name]:-}" ]; then
      for next in ${deps[$name]} ${calls[$name]}; do
        if [ -z "${reached[$next]:-}" ]; then reached[$next]=1; changed=1; fi
      done
    elif [ -z "${body[$name]}" ] && [ -z "${calls[$name]}" ] && [ -n "${deps[$name]}" ]; then
      all=1
      for dep in ${deps[$name]}; do [ -n "${reached[$dep]:-}" ] || all=0; done
      if [ "$all" = 1 ]; then reached[$name]=1; changed=1; fi
    fi
  done
done

missing=()
count=0
for name in "${names[@]}"; do
  case "$name" in
    test | test-*)
      count=$((count + 1))
      [ -n "${reached[$name]:-}" ] || missing+=("$name")
      ;;
  esac
done

[ "$count" -gt 0 ] || { echo "FAIL: the Justfile defines no test recipe" >&2; exit 1; }
if [ "${#missing[@]}" -gt 0 ]; then
  echo "FAIL: no workflow under .github/workflows runs these test recipes: ${missing[*]}" >&2
  exit 1
fi
echo "PASS: every one of the Justfile's $count test recipes is run by a workflow"
