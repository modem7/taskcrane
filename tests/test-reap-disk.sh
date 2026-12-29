#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Checks how taskcrane-reap keeps the disk in check. Stubs stand in for docker
# and df, so this needs no Docker and no worker, only flock. Run: bash tests/test-reap-disk.sh
set -euo pipefail

src=$(cd "$(dirname "$0")/../worker" && pwd)/taskcrane-reap
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
live=fedcba9876543210
ended=0123456789abcdef
sed -e "s#^IMAGE_LIST=.*#IMAGE_LIST=$tmp/job-images#" \
    -e "s#^EGRESS_FILE=.*#EGRESS_FILE=$tmp/egress#" "$src" >"$tmp/reap"
echo open >"$tmp/egress"
printf '%s\n' job:latest base:1 >"$tmp/job-images"
mkdir "$tmp/bin" "$tmp/img"
# The stub logs its arguments. An image with a session label is a file in img,
# with the label's value in it, and a line in "labelled". No job image is there.
cat >"$tmp/bin/docker" <<'STUB'
#!/bin/bash
echo "$*" >>"$HOME/calls"
case "$1 ${2:-}" in
    "images "*)
        [ -z "${LIST_FAILS:-}" ] || exit 1
        cat "$HOME/labelled" ;;
    "image inspect") exec cat "$HOME/img/${*: -1}" 2>/dev/null ;;
    "builder prune") [[ -z ${CAP_FAILS:-} || "$*" != *--max-used-space* ]] || exit 125 ;;
    "pull --quiet")
        cat >/dev/null # takes the rest of the image list, if it is given it
        [ -z "${PULL_TIMES_OUT:-}" ] || exit 124
        # The first PULL_FAILS calls fail, as an unreachable registry does.
        if [ "$(grep -c '^pull ' "$HOME/calls")" -le "${PULL_FAILS:-0}" ]; then
            echo "registry unreachable" >&2
            exit 1
        fi ;;
esac
STUB
cat >"$tmp/bin/df" <<'STUB'
#!/bin/sh
printf 'header\nfs 0 0 %s 0%% /\n' "$(cat "$HOME/free_mb")"
STUB
# $* and $HOME are for the stub to expand.
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "sleep $*" >>"$HOME/calls"\n' >"$tmp/bin/sleep"
chmod +x "$tmp/bin/docker" "$tmp/bin/df" "$tmp/bin/sleep"

fails=0
fail() {
    echo "FAIL: $step: $*"
    fails=$((fails + 1))
}
reap() { # FREE_MB
    echo "$1" >"$tmp/free_mb"
    : >"$tmp/calls"
    rc=0
    out=$(HOME=$tmp bash "$tmp/reap" </dev/null 2>&1) || rc=$?
    [ "$rc" -eq 0 ] || fail "reaper failed (rc $rc): $out"
}
line() { grep -nxF -- "$1" "$tmp/calls" | head -n 1 | cut -d: -f1 || true; }
called() { [ -n "$(line "$1")" ] || fail "no '$1'"; }
not_called() { [ -z "$(line "$1")" ] || fail "ran '$1'"; }
before() { # FIRST SECOND: both ran, in this order
    local a b
    a=$(line "$1") b=$(line "$2")
    [[ -n $a && -n $b && $a -lt $b ]] || fail "'$1' did not run before '$2'"
}

old_prune='image prune -af --filter until=168h --filter label!=taskcrane-session'
low_prune='image prune -af --filter label!=taskcrane-session'
capped='builder prune -af --max-used-space 10GB'
all_cache='builder prune -af'
pull='pull --quiet job:latest'
: >"$tmp/labelled"
mkdir -p "$tmp/work/$live"

step="plenty of disk"
reap 50000
called "$old_prune"
before "$capped" "$pull"
not_called "$low_prune"
not_called "$all_cache"

step="low disk"
reap 500
before "$capped" "$low_prune"
before "$low_prune" "$all_cache"
before "$all_cache" "$pull"
[[ $out == *'500 MB free'* ]] || fail "did not say why: $out"

step="the limit itself is not low"
reap 10240
not_called "$low_prune"
step="just under the limit"
reap 10239
called "$low_prune"

step="other limits"
CACHE_MAX=2GB MIN_FREE_MB=100 reap 500
called 'builder prune -af --max-used-space 2GB'
not_called "$low_prune"

# Without buildx docker does not know the option.
step="the cap fails"
CAP_FAILS=1 reap 500
[[ $out == *'could not cap the build cache'* ]] || fail "did not say so: $out"
before "$all_cache" "$pull"

step="the image listing fails"
LIST_FAILS=1 reap 500
called "$low_prune"
before "$all_cache" "$pull"

pulls() { grep -cxF -- "$pull" "$tmp/calls" || true; }
step="a pull fails once"
PULL_FAILS=1 reap 50000
[ "$(pulls)" -eq 2 ] || fail "pulled $(pulls) times, not 2"
called 'pull --quiet base:1'
[[ $out == *'could not pull job:latest (try 1 of 3, exit 1): registry unreachable'* ]] ||
    fail "did not say why: $out"

step="a pull keeps failing"
PULL_FAILS=9 reap 50000
[ "$(pulls)" -eq 3 ] || fail "pulled $(pulls) times, not 3"
[[ $out == *'try 3 of 3'* ]] || fail "did not report the last try: $out"
[ "$(grep -cxF 'sleep 10' "$tmp/calls")" -ge 2 ] || fail "did not wait between tries"

step="a pull that times out"
PULL_TIMES_OUT=1 reap 50000
[ "$(pulls)" -eq 1 ] || fail "pulled $(pulls) times, not 1"
called 'pull --quiet base:1'

step="the filter is not loaded"
echo filtered >"$tmp/egress"
sed -i 's#^PROBE_ADDR=.*#PROBE_ADDR=/dev/null#' "$tmp/reap"
reap 50000
not_called "$pull"
[[ $out == *'network filter is not loaded'* ]] || fail "did not say so: $out"
echo open >"$tmp/egress"

# A pulled image can carry our label with any value.
step="labelled images"
image() { # NAME LABEL
    echo "$2" >"$tmp/img/sha256:$1"
    echo "sha256:$1" >>"$tmp/labelled"
}
image live "$live"
image ended "$ended"
image forged not-a-session
image empty ''
image path "../work/$live"
reap 50000
for name in ended forged empty path; do called "rmi -f sha256:$name"; done
not_called 'rmi -f sha256:live'
: >"$tmp/labelled"

step="no work folder yet"
rm -rf "$tmp/work"
reap 500
called "$low_prune"
called "$capped"

if [ "$fails" -ne 0 ]; then
    echo "$fails failed"
    exit 1
fi
echo "all disk checks passed"
