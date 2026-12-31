#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Checks when taskcrane-shell pulls a job image before put and exec. A stub
# stands in for docker, so this needs no Docker and no worker. Run: bash tests/test-job-image.sh
set -euo pipefail

src=$(cd "$(dirname "$0")/../worker" && pwd)/taskcrane-shell
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
id=0123456789abcdef
other=00112233445566ff
mkdir -p "$tmp/bin" "$tmp/work/$id" "$tmp/work/$other"
# A copy that reads the filter mode from here and probes the filter through
# $tmp/probe-shell, which says that the rules are loaded unless "down" has text.
shell=$tmp/shell
sed -e "s#^EGRESS_FILE=.*#EGRESS_FILE=$tmp/egress#" \
    -e "s#^PROBE_SHELL=.*#PROBE_SHELL=$tmp/probe-shell#" "$src" >"$shell"
cat >"$tmp/probe-shell" <<STUB
#!/bin/sh
[ ! -s "$tmp/down" ] || exit 0
echo 'Operation not permitted' >&2
exit 1
STUB
# The script takes docker from $HOME/bin first, so this wins over a real one. A
# pull that works replaces the image, so the label is gone afterwards.
cat >"$tmp/bin/docker" <<'STUB'
#!/bin/bash
case "$1" in
    image)
        # The session gave no names to images.
        [[ $* != *' tc.invalid/'* ]] || exit 1
        [[ $* != *'{{.Id}}'* ]] || { echo sha256:1; exit 0; }
        [ -s "$HOME/pulled" ] || printf '%s\n' "${STUB_LABEL:-}" ;;
    pull)
        echo "pull ${*: -1}" >>"$HOME/calls"
        cat >/dev/null # would swallow the job's stdin if it were passed on
        [ -z "${STUB_HANG:-}" ] || exec sleep 60
        [ -z "${STUB_DOWN:-}" ] || echo yes >"$HOME/down"
        echo "${*: -1}"
        [ "${STUB_PULL_RC:-0}" -eq 0 ] || exit "$STUB_PULL_RC"
        echo yes >"$HOME/pulled" ;;
    rmi)
        echo "rmi ${*: -1}" >>"$HOME/calls"
        [ -z "${STUB_RMI_FAILS:-}" ] || exit 1
        [ -z "${STUB_RMI_KEEPS:-}" ] || exit 0
        echo yes >"$HOME/pulled" ;;
    run)
        echo run >>"$HOME/calls"
        cat ;;
esac
STUB
chmod +x "$tmp/bin/docker" "$tmp/probe-shell"

fails=0
fail() {
    echo "FAIL: $*"
    fails=$((fails + 1))
}
# run_verb VERB IMAGE [SECONDS]: sets rc, out, err and calls
run_verb() {
    : >"$tmp/calls"
    : >"$tmp/pulled"
    : >"$tmp/down"
    rc=0
    out=$(printf 'payload' |
        HOME=$tmp SSH_ORIGINAL_COMMAND="$1 $id $2 ${3:-}" bash "$shell" 2>"$tmp/err") || rc=$?
    err=$(cat "$tmp/err")
    calls=$(tr '\n' ' ' <"$tmp/calls")
}
check() { # pull|cached|CALLS VERB IMAGE
    local want=$1
    case "$1" in
        pull) want="pull $3 run " ;;
        cached) want="run " ;;
    esac
    run_verb "$2" "$3"
    [ "$rc" -eq 0 ] || fail "$2 $3 exited $rc: $err"
    [ "$calls" = "$want" ] || fail "$2 $3: wanted '$want', got '$calls'"
    [ "$out" = payload ] || fail "$2 $3: stdin or stdout changed: '$out'"
}
refused() { # CALLS TEXT VERB IMAGE
    run_verb "$3" "$4"
    [[ $rc -eq 2 && $calls == "$1" && $err == *"$2"* ]] || fail "$3 $4: wanted '$2' (rc $rc, calls '$calls'): $err"
}

for verb in put exec; do
    check pull "$verb" img
    check pull "$verb" img:latest
    check pull "$verb" ghcr.io/example/job
    check pull "$verb" host.example:5000/job
    check cached "$verb" host.example:5000/job:v1
    check cached "$verb" ubuntu:24.04
    check cached "$verb" img@sha256:abc
    check cached "$verb" img:latest@sha256:abc
    STUB_LABEL=$id check cached "$verb" app
    STUB_LABEL='<no value>' check pull "$verb" app

    # An image of another session: left alone and refused while that is live. Once
    # it is gone the name is pulled. The old copy is never used: it is untagged when
    # that pull fails, or when the tag is one that is not pulled here.
    STUB_LABEL=$other refused '' 'belongs to another session' "$verb" app
    STUB_LABEL=fedcba9876543210 check pull "$verb" app
    STUB_LABEL=fedcba9876543210 STUB_PULL_RC=1 check 'pull app rmi app run ' "$verb" app
    STUB_LABEL=fedcba9876543210 check 'rmi app:v1 run ' "$verb" app:v1
    STUB_LABEL=fedcba9876543210 STUB_RMI_FAILS=1 \
        refused 'rmi app:v1 ' 'left by an ended session' "$verb" app:v1
    STUB_LABEL=fedcba9876543210 STUB_PULL_RC=1 STUB_RMI_FAILS=1 \
        refused 'pull app rmi app ' 'left by an ended session' "$verb" app
    # rmi works, but the name still leads to an ended session's image.
    STUB_LABEL=fedcba9876543210 STUB_RMI_KEEPS=1 \
        refused 'rmi app:v1 ' 'left by an ended session' "$verb" app:v1

    STUB_PULL_RC=1 check pull "$verb" img
    [[ $err == *"could not pull img"*'unless an ended session built it'* ]] || fail "$verb: no warning when the pull fails"
done

# A pull that hangs is cut off and the job still runs.
start=$SECONDS
STUB_HANG=1 run_verb exec img 4
[ "$calls" = "pull img run " ] || fail "hanging pull: got '$calls'"
[ "$out" = payload ] || fail "hanging pull: job did not run"
[ $((SECONDS - start)) -lt 30 ] || fail "hanging pull was not cut off"

# The rules went while the image was pulled.
STUB_DOWN=1 refused 'pull img ' 'egress rules are not loaded' exec img

if [ "$fails" -ne 0 ]; then
    echo "$fails failed"
    exit 1
fi
echo "all job image checks passed"
