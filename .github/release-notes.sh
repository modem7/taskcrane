#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Prints the CHANGELOG.md section for a release tag. Fails if the tag does not
# match the version in pyproject.toml or there is no section for that version.
# Usage: .github/release-notes.sh <tag> [repo-folder]
set -euo pipefail

tag=${1:?usage: release-notes.sh <tag> [repo-folder]}
dir=${2:-$(dirname "$0")/..}
version=$(sed -n 's/^version = "\([^"]*\)"$/\1/p' "$dir/pyproject.toml")
if [ "$tag" != "v$version" ]; then
    echo "tag $tag does not match version '$version' in pyproject.toml" >&2
    exit 1
fi
notes=$(awk -v head="## [$version]" '
    index($0, head) == 1 { found = 1; next }
    found && (/^## / || /^\[[^]]*\]: /) { exit }
    found' "$dir/CHANGELOG.md")
if [[ ! $notes =~ [^[:space:]] ]]; then
    echo "CHANGELOG.md has no section for $version" >&2
    exit 1
fi
printf '%s\n' "$notes"
