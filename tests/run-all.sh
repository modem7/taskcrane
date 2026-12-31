#!/usr/bin/env bash
# Run the checks of CI's lint and test jobs on this machine (Linux, with shellcheck and Python 3.12 or later).
# Every check runs even after a failure; the exit status is non-zero if any failed.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT

failed=()
check() {
    local name=$1
    shift
    printf '\n== %s\n' "$name"
    "$@" || failed+=("$name")
}

# The file list and the pytest version come from ci.yml, so they cannot drift from it.
run_shellcheck() {
    local files
    files=$(sed -n 's/^ *run: shellcheck //p' .github/workflows/ci.yml)
    [ -n "$files" ] || { echo "no shellcheck line in ci.yml" >&2; return 1; }
    # shellcheck disable=SC2086 # split into words and expand the globs
    shellcheck $files
}

make_venv() {
    local pytest
    pytest=$(grep -o 'pytest==[0-9.]*' .github/workflows/ci.yml)
    [ -n "$pytest" ] || { echo "no pytest version in ci.yml" >&2; return 1; }
    python3 -m venv "$tmp/venv" && "$tmp/venv/bin/python" -m pip install -q "$pytest"
}

packaged_client() {
    local repo=$PWD
    "$tmp/venv/bin/python" -m pip install -q . &&
        (cd "$tmp" && venv/bin/linux-run install-skill --dest "$tmp/skill") &&
        cmp "$tmp/skill/SKILL.md" "$repo/client/SKILL.md"
}

check shellcheck run_shellcheck
check "python environment" make_venv
check pytest "$tmp/venv/bin/python" -m pytest tests/py
check "packaged client" packaged_client
for t in tests/test-*.sh; do
    check "$t" bash "$t"
done

printf '\n'
if [ "${#failed[@]}" -gt 0 ]; then
    printf 'FAILED: %s\n' "${failed[@]}"
    echo "Checks failed after ${SECONDS}s."
    exit 1
fi
echo "All checks passed in ${SECONDS}s."
