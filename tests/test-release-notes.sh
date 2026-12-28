#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Checks the tag and changelog check of the release workflow, and that the repo's
# own version has a changelog section. Run: bash tests/test-release-notes.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
script=$root/.github/release-notes.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
fail() {
    echo "FAIL: $1" >&2
    exit 1
}

printf '[project]\nname = "x"\nversion = "1.2.0"\n' >"$tmp/pyproject.toml"
printf '# Changelog\n\n## [1.2.0] - 2027-01-01\n\nnew thing\n\n## [1.1.0] - 2026-01-01\n\nold thing\n' >"$tmp/CHANGELOG.md"
out=$(bash "$script" v1.2.0 "$tmp") || fail "a matching tag was refused"
[[ $out == *'new thing'* && $out != *'old thing'* ]] || fail "wrong section: $out"

for tag in v1.1.0 1.2.0 v1.2.0-rc1; do
    ! bash "$script" "$tag" "$tmp" >/dev/null 2>&1 || fail "tag $tag was accepted"
done

printf '# Changelog\n\n## [1.1.0] - 2026-01-01\n\nold thing\n' >"$tmp/CHANGELOG.md"
! bash "$script" v1.2.0 "$tmp" >/dev/null 2>&1 || fail "a missing section was accepted"
printf '## [1.2.0] - 2027-01-01\n\n[1.2.0]: https://example.invalid\n' >"$tmp/CHANGELOG.md"
! bash "$script" v1.2.0 "$tmp" >/dev/null 2>&1 || fail "an empty section was accepted"

version=$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$root/pyproject.toml")
bash "$script" "v$version" >/dev/null || fail "the repo's version $version has no changelog section"
stale=$(grep -o -- '--branch v[0-9][0-9.]*' "$root/README.md" | grep -vxF -- "--branch v$version" || true)
[ -z "$stale" ] || fail "README clones another version than $version: $stale"
echo "release notes: ok"
