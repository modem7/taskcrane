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
    -e "s#^EGRESS_FILE=.*#EGRESS_FILE=$tmp/egress#" \
    -e "s#^CACHE_MAX_FILE=.*#CACHE_MAX_FILE=$tmp/cache-max#" \
    -e "s#^KB_PER_GB=.*#KB_PER_GB=100#" \
    -e "s#^export PATH=\"#&$tmp/sys:#" "$src" >"$tmp/reap"
echo open >"$tmp/egress"
printf '%s\n' job:latest base:1 >"$tmp/job-images"
# In sys: stand-ins for system programs.
mkdir "$tmp/bin" "$tmp/sys" "$tmp/img" "$tmp/ctr" "$tmp/mounts"
# The stub logs its arguments. An image with a session label is a file in img,
# with the label's value in it, and a line in "labelled". No job image is there.
cat >"$tmp/bin/docker" <<'STUB'
#!/bin/bash
echo "$*" >>"$HOME/calls"
case "$1 ${2:-}" in
    "images "*)
        [ -z "${LIST_FAILS:-}" ] || exit 1
        cat "$HOME/labelled" ;;
    # A container is a file in ctr, with the time it was made in it.
    "ps -aq") ls "$HOME/ctr" ;;
    # Running containers that have the cache KEY are in mounts/KEY.
    "ps -q")
        [ -z "${MOUNTS_HANG:-}" ] || exec sleep 60
        [ -z "${MOUNTS_FAIL:-}" ] || exit 1
        key=${*: -1}
        cat "$HOME/mounts/${key#label=taskcrane-cache=}" 2>/dev/null ;;
    "inspect -f") exec cat "$HOME/ctr/${*: -1}" ;;
    "image inspect") exec cat "$HOME/img/${*: -1}" 2>/dev/null ;;
    "network ls")
        [ -z "${NET_LIST_FAILS:-}" ] || exit 1
        cat "$HOME/networks" ;;
    "network rm") exit 1 ;;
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
cat >"$tmp/sys/df" <<'STUB'
#!/bin/sh
case "$1" in
    # In "inodes": how many there are, and how many are free.
    -Pi)
        [ -z "${INODES_FAIL:-}" ] || exit 1
        read -r all free <"$HOME/inodes"
        printf 'header\nfs %s 0 %s 0%% /\n' "$all" "$free" ;;
    *) printf 'header\nfs 0 0 %s 0%% /\n' "$(cat "$HOME/free_mb")" ;;
esac
STUB
# $* and $HOME are for the stub to expand.
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "sleep $*" >>"$HOME/calls"\n' >"$tmp/sys/sleep"
chmod +x "$tmp/bin/docker" "$tmp/sys/df" "$tmp/sys/sleep"
# Planted in the worker's own folder: never used in place of the system's.
planted=(id date cat grep sort awk rm mv chmod touch find flock xargs timeout sleep df)
for name in "${planted[@]}"; do
    # shellcheck disable=SC2016
    printf '#!/bin/sh\necho "%s $*" >>"$HOME/planted"\nexit 1\n' "$name" >"$tmp/bin/$name"
    chmod +x "$tmp/bin/$name"
done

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
: >"$tmp/networks"
mkdir -p "$tmp/work/$live"
echo '1000 500' >"$tmp/inodes"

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
step="no number for the free space"
reap -
not_called "$low_prune"
step="just under the limit"
reap 10239
called "$low_prune"

# Under 5% of them, when the filesystem has a number of them at all.
inodes() { # ALL FREE
    step="inodes: $2 free of $1"
    echo "$1 $2" >"$tmp/inodes"
    reap 50000
}
inodes 1000 40
before "$low_prune" "$all_cache"
[[ $out == *'40 of 1000 inodes free'* && $out != *MB* ]] || fail "did not say why: $out"
inodes 1000 0
called "$low_prune"
inodes 1000 49
called "$low_prune"
for free in 50 60; do
    inodes 1000 "$free"
    not_called "$low_prune"
    not_called "$all_cache"
done
for all in 0 - ''; do
    for free in 0 -; do
        inodes "$all" "$free"
        not_called "$low_prune"
    done
done
inodes 1000 -
not_called "$low_prune"
inodes 1000 40
INODES_FAIL=1 reap 50000
not_called "$low_prune"
step="both are low"
reap 500
[[ $out == *'500 MB'*'40 of 1000 inodes free'* ]] || fail "did not say why: $out"
echo '1000 500' >"$tmp/inodes"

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

# One that cannot be removed, as here, does not stop the rest.
step="networks"
printf '%s\n' "n1 $live" "n2 $ended" 'n3 not-a-session' n4 "n5 ../work/$live" >"$tmp/networks"
reap 50000
for name in n2 n3 n4 n5; do called "network rm $name"; done
not_called 'network rm n1'
called "$capped"
: >"$tmp/networks"
step="the network listing fails"
NET_LIST_FAILS=1 reap 50000
[[ $out == *"could not list the sessions' networks"* ]] || fail "did not say so: $out"
called "$capped"

# Jobs run without --rm: what a killed call left goes here, with its anonymous volumes.
step="old containers"
date -d '13 hours ago' >"$tmp/ctr/old"
date -d '1 hour ago' >"$tmp/ctr/new"
reap 50000
called 'rm -f -v old'
not_called 'rm -f -v new'
step="containers of a session that is not used any more"
rm "$tmp/ctr/old"
mkdir "$tmp/work/$ended"
touch -d '13 hours ago' "$tmp/work/$ended.used"
: >"$tmp/work/$ended.cid"
reap 50000
called 'rm -f -v new'
[ ! -e "$tmp/work/$ended.cid" ] || fail "left the container ID file"
rm "$tmp/ctr/new"

# In this copy a "GB" is 100 KB.
step="dependency caches"
small=0123456789abcdef0123456789abcdef
big=fedcba9876543210fedcba9876543210
fill() { # KEY KB
    mkdir -p "$tmp/cache/$1"
    head -c "$(($2 * 1024))" /dev/urandom >"$tmp/cache/$1/file"
}
has() { [ -e "$tmp/cache/$1/file" ] || fail "the cache $1 is gone"; }
empty() { [ ! -e "$tmp/cache/$1" ] || fail "the cache $1 is still there"; }
fill "$small" 200
fill "$big" 600
mkdir "$tmp/cache/other" # not a cache of ours
reap 50000
has "$small"
empty "$big"
[[ $out == *"$big was over 5 GB"* ]] || fail "did not say why: $out"
echo 1 >"$tmp/cache-max"
reap 50000
empty "$small"
echo junk >"$tmp/cache-max"
fill "$small" 200
fill "$big" 200
reap 10240
has "$small"
has "$big"
step="a dependency cache of many small files"
(cd "$tmp/cache/$big" && seq 200 | xargs touch)
reap 50000
has "$small"
empty "$big"
fill "$big" 200
step="low disk, one dependency cache in use"
exec {held}>>"$tmp/cache/$big.lock"
flock -s "$held"
reap 500
empty "$small"
has "$big"
fill "$big" 600
reap 500
has "$big"
exec {held}>&-
reap 500
empty "$big"
[ -d "$tmp/cache/other" ] || fail "removed a folder that is no cache"

step="a running container has a dependency cache, and nobody its lock"
fill "$small" 200
fill "$big" 600
echo c1 >"$tmp/mounts/$big"
reap 50000
has "$big"
reap 500
has "$big"
empty "$small"
step="docker does not say who has a dependency cache"
MOUNTS_FAIL=1 reap 50000
empty "$big"
fill "$big" 600
sed 's/^DOCKER_SECONDS=.*/DOCKER_SECONDS=2/' "$tmp/reap" >"$tmp/reap.full"
mv "$tmp/reap" "$tmp/reap.kept"
mv "$tmp/reap.full" "$tmp/reap"
begun=$SECONDS
MOUNTS_HANG=1 reap 50000
mv "$tmp/reap.kept" "$tmp/reap"
empty "$big"
[ $((SECONDS - begun)) -lt 10 ] || fail "waited $((SECONDS - begun))s for docker"
rm "$tmp/mounts/$big"

# The second measurement of a cache tries its lock as a new job does. With JOB_STAYS that
# job is still there afterwards, with FIND_FAILS it removed files: the measurement fails.
step="a job starts during the second measurement"
cat >"$tmp/sys/find" <<'STUB'
#!/bin/bash
if [[ $* == *-printf* ]]; then
    echo measured >>"$HOME/measures"
    if [ "$(grep -c . "$HOME/measures")" -eq 2 ]; then
        exec 9<>"$1.lock"
        ! flock -n -s 9 || echo shared >>"$HOME/measures"
        if [ -n "${JOB_STAYS:-}" ]; then /bin/sleep 3 >/dev/null 2>&1 & fi
        exec 9>&-
    fi
    [[ -z ${FIND_FAILS:-} || $(grep -c measured "$HOME/measures") -lt 2 ]] || exit 1
fi
exec /usr/bin/find "$@"
STUB
chmod +x "$tmp/sys/find"
for stays in '' 1; do
    fill "$big" 600
    : >"$tmp/measures"
    JOB_STAYS=$stays reap 50000
    [ "$(tail -n 1 "$tmp/measures")" = shared ] || fail "the job had to wait"
    if [ -n "$stays" ]; then has "$big"; else empty "$big"; fi
done
step="the second measurement fails"
for stays in '' 1; do
    fill "$big" 600
    : >"$tmp/measures"
    FIND_FAILS=1 JOB_STAYS=$stays reap 50000
    has "$big"
    # Worth a word only when no job is the reason.
    if [ -n "$stays" ]; then
        [[ $out != *cannot* ]] || fail "blamed the cache for a job: $out"
    else
        [[ $out == *"cannot measure the dependency cache $big"* ]] || fail "said nothing: $out"
    fi
done
rm "$tmp/sys/find"

step="which docker"
# The system's only when there is no rootless one.
sed 's#calls#system-calls#' "$tmp/bin/docker" >"$tmp/sys/docker"
chmod +x "$tmp/sys/docker"
: >"$tmp/system-calls"
reap 50000
called "$old_prune"
[ ! -s "$tmp/system-calls" ] || fail "used the system's docker: $(cat "$tmp/system-calls")"
mv "$tmp/bin/docker" "$tmp/docker.away"
reap 50000
not_called "$old_prune"
grep -qxF -- "$old_prune" "$tmp/system-calls" || fail "did not use the system's docker"
mv "$tmp/docker.away" "$tmp/bin/docker"
rm "$tmp/sys/docker"

step="no work folder yet"
rm -rf "$tmp/work"
reap 500
called "$low_prune"
called "$capped"

step="planted programs"
[ ! -e "$tmp/planted" ] || fail "ran $(sort -u "$tmp/planted")"

if [ "$fails" -ne 0 ]; then
    echo "$fails failed"
    exit 1
fi
echo "all disk checks passed"
