#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Checks which `docker` arguments taskcrane-shell lets through. A stub
# stands in for docker, so this needs no Docker and no worker, only flock. Run: bash tests/test-docker-filter.sh
set -euo pipefail

src=$(cd "$(dirname "$0")/../worker" && pwd)/taskcrane-shell
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
id=0123456789abcdef
# Copies, of the shell and the reaper, that read their job image list and filter
# mode from here and probe the filter through $tmp/probe (see the stub below).
shell=$tmp/shell
reap=$tmp/reap
stubbed=(-e "s#^IMAGE_LIST=.*#IMAGE_LIST=$tmp/images#"
    -e "s#^EGRESS_FILE=.*#EGRESS_FILE=$tmp/egress#"
    -e "s#^RELEASE_FILE=.*#RELEASE_FILE=$tmp/installed-release#"
    -e "s#^CACHE_MAX_FILE=.*#CACHE_MAX_FILE=$tmp/cache-max#"
    -e "s#^LIMITS_FILE=.*#LIMITS_FILE=$tmp/etc/limits#"
    -e "s#^BUILD_CAP_FILE=.*#BUILD_CAP_FILE=$tmp/build-cap#"
    -e "s#^BUILD_CGROUP=.*#BUILD_CGROUP=$tmp/cgroup#"
    -e "s#^BUILD_DROPINS=.*#BUILD_DROPINS=$tmp/control#"
    -e "s#^KB_PER_GB=.*#KB_PER_GB=100#"
    -e "s#^CACHE_SECONDS=.*#CACHE_SECONDS=3#"
    -e "s#^PROBE_ADDR=.*#PROBE_ADDR=$tmp/probe#"
    -e "s#^PROBE_SHELL=.*#PROBE_SHELL=$tmp/probe-shell#"
    -e "s#^DOCKER_SECONDS=.*#DOCKER_SECONDS=5#"
    -e "s#^OOM_SECONDS=.*#OOM_SECONDS=2#"
    -e "s#^export PATH=\"#&$tmp/sys:#")
sed "${stubbed[@]}" "$src" >"$shell"
sed "${stubbed[@]}" "${src%-shell}-reap" >"$reap"
printf 'ubuntu:24.04\nghcr.io/example/job:v1\n' >"$tmp/images"
export MSYS=winsymlinks:nativestrict # real symlinks under Git Bash
# bin is in the worker's home; sys holds stand-ins for system programs.
mkdir -p "$tmp/bin" "$tmp/sys" "$tmp/work/$id/sub" "$tmp/outside"
touch "$tmp/work/$id/Dockerfile" "$tmp/outside/Dockerfile"
ln -s "$tmp/outside" "$tmp/work/$id/escape"
ln -s "$tmp/outside/Dockerfile" "$tmp/work/$id/Dockerfile.link"
ln -s "$tmp/outside/Dockerfile" "$tmp/work/$id/="
mkdir -p "$tmp/work/$id/linked" "$tmp/work/$id/b/c/d"
ln -s "$tmp/outside/Dockerfile" "$tmp/work/$id/linked/Dockerfile"
ln -s b/c/d "$tmp/work/$id/a"
# The stub logs its arguments. An image or container exists when a file is named
# after it, with its session label in it; running containers are in "running".
# With HOLD=x a run or build (or the command in HOLD_ON) says started.x and goes
# on once release.x is there. The command in HANG never answers. A network is a file
# in net, with its session label in it. The first BUSY_TIMES calls of the command in BUSY
# fail. A list of containers or networks takes LATE seconds once the file "late" is there,
# which a run, or a network for NET_ENDS, makes. The containers with the cache KEY are in mounts/KEY.
mkdir "$tmp/img" "$tmp/ctr" "$tmp/net" "$tmp/mounts" "$tmp/cgroup" "$tmp/control" "$tmp/owner"
: >"$tmp/running"
: >"$tmp/labelled"
: >"$tmp/all"
: >"$tmp/own"
cat >"$tmp/bin/docker" <<'STUB'
#!/bin/bash
echo "$*" >>"$HOME/calls"
[[ -z ${HANG:-} || "$* " != "$HANG "* ]] || exec sleep 60
if [[ -n ${BUSY:-} && "$* " == "$BUSY "* && $(grep -c "^$BUSY " "$HOME/calls") -le $BUSY_TIMES ]]; then
    echo "Error response from daemon: removal of container x is already in progress" >&2
    exit 1
fi
if [ -n "${LATE:-}" ]; then
    [ "$1" != run ] || : >"$HOME/late"
    if [[ -e $HOME/late && "$1 $2" =~ ^(ps -aq|network ls)$ ]]; then
        sleep "$LATE"
        [ "$1" != ps ] || { echo late-one; exit 0; }
    fi
fi
if [[ -n ${HOLD:-} && " ${HOLD_ON:-run build} " == *" $1 "* ]]; then
    : >"$HOME/started.$HOLD"
    for _ in {1..200}; do [ -e "$HOME/release.$HOLD" ] || sleep 0.1; done
fi
case "$1 ${2:-}" in
    "image inspect")
        # Only the host may have capitals.
        name=${*: -1}
        [[ ${name#*/} != *[A-Z]* ]] || { echo "invalid reference format: must be lowercase" >&2; exit 1; }
        [[ $* != *RepoTags* ]] || { echo "${BUILT_NAMES:-0 0}"; exit 0; }
        # The ID of image X is id-of-X.
        name=${*: -1}
        name=${name#id-of-}
        [[ $* != *'{{.Id}}'* ]] || {
            [ -z "${TAKEN_AT_ID:-}" ] || echo "$TAKEN_AT_ID" >"$HOME/img/$name"
            [ -e "$HOME/img/$name" ] || exit 1
            echo "id-of-$name"
            exit 0
        }
        exec cat "$HOME/img/$name" ;;
    "container inspect")
        label=$(cat "$HOME/ctr/${*: -1}") || exit 1
        echo "cid-${*: -1} $label"
        exit 0 ;;
    "inspect -f")
        [[ $* != *OOMKilled* ]] || echo "${OOM:-false}"
        [ -z "${INSPECT_FAILS:-}" ] || exit 1
        exit 0 ;;
esac
case "$1" in
    info)
        echo "${INFO-29.0.0|systemd|true|true|true}"
        exit "${INFO_FAILS:-0}" ;;
    ps)
        if [[ $* == *label=taskcrane-cache=* ]]; then
            [ -z "${MOUNTS_FAIL:-}" ] || exit 1
            key=${*: -1}
            cat "$HOME/mounts/${key#label=taskcrane-cache=}" 2>/dev/null
            exit 0
        fi
        # Whether docker is there: the next line of "pings" says how it goes, or it is.
        if [ "$*" = "ps -q" ] && [ -s "$HOME/pings" ]; then
            read -r ping <"$HOME/pings"
            [ "$ping" = down ] || [ "$ping" = hang ] || ping=up
            [ -n "${PINGS_STAY:-}" ] || sed -i 1d "$HOME/pings"
            case "$ping" in
                down) echo "Cannot connect to the Docker daemon" >&2; exit 1 ;;
                hang) exec sleep 60 ;;
            esac
        fi
        cat "$HOME/running" ;;
    logs) echo RAN ;;
    network)
        name=${*: -1}
        case "$2" in
            ls)
                for f in "$HOME"/net/*; do
                    [ -e "$f" ] || continue
                    case "$*" in
                        *"--filter label=taskcrane-session --format "*) echo "${f##*/} $(cat "$f")" ;;
                        *"--filter label=taskcrane-session=$(cat "$f")") echo "${f##*/}" ;;
                    esac
                done ;;
            create)
                [ -z "${NET_ENDS:-}" ] || mv "$HOME/work/$NET_ENDS" "$HOME/work/$NET_ENDS.ending"
                [[ -z ${NET_ENDS:-} || -z ${LATE:-} ]] || : >"$HOME/late"
                # Another call makes it first.
                [ -z "${NET_RACE:-}" ] || echo "${4#*=}" >"$HOME/net/$name"
                [ -z "${NET_FAILS:-}" ] || { echo "all predefined address pools have been fully subnetted" >&2; exit 1; }
                [ ! -e "$HOME/net/$name" ] || { echo "network with name $name already exists" >&2; exit 1; }
                echo "${4#*=}" >"$HOME/net/$name" ;;
            rm)
                [ -z "${NET_BUSY:-}" ] || { echo "network has active endpoints" >&2; exit 1; }
                for name in "${@:3}"; do rm "$HOME/net/$name"; done ;;
        esac
        exit ;;
    rmi)
        [ -z "${RMI_KEEPS:-}" ] || exit 0
        [ -z "${RMI_REPLACED:-}" ] || { echo '<no value>' >"$HOME/img/${*: -1}"; exit 1; }
        [ -z "${RMI_FAILS:-}" ] && mv "$HOME/img/${*: -1}" "$HOME/untagged" 2>/dev/null ;;
    images)
        # As docker: without -a an untagged image is not listed.
        hidden=
        # The tagged ones of a session, or those of them that a name or pattern finds.
        if [[ $* =~ ^images\ (-q\ )?--filter\ label=taskcrane-session=([0-9a-f]{16})\ --(format|filter\ reference=) ]]; then
            cd "$HOME/img" || exit 1
            want=${*: -1}
            want=${want#reference=}
            for f in $(find tc.invalid -type f 2>/dev/null); do
                [ "$(cat "$f")" = "${BASH_REMATCH[2]}" ] || continue
                # shellcheck disable=SC2053
                if [ "${BASH_REMATCH[3]}" = format ]; then
                    if [[ $* == *--no-trunc* ]]; then echo "$f sha256:$(printf 'e%.0s' {1..64})"; else echo "$f eeeeeeeeeeee"; fi
                elif [[ $f == $want || ${f%:*} == $want ]]; then
                    echo 0a1b2c
                fi
            done
            exit 0
        fi
        [[ " $* " == *' -a '* ]] || hidden=$(awk '$2 == "<none>:<none>" { print $1 }' "$HOME/all")
        shown() { grep -vxF -f <(cut -d' ' -f1 <<<"$hidden"); }
        case "$*" in
            *'--filter label=taskcrane-session='*) shown <"$HOME/own" ;;
            *'--filter label=taskcrane-session') shown <"$HOME/labelled" ;;
            *--format*) awk -v a="$hidden" '$2 != "<none>:<none>" || a == ""' "$HOME/all" ;;
            *) cut -d' ' -f1 "$HOME/all" | shown ;;
        esac
        exit 0 ;;
    pull)
        [ -z "${PULL_FAILS:-}" ] || exit 1
        [ -e "$HOME/img/${*: -1}" ] || echo "${PULLED_LABEL-<no value>}" >"$HOME/img/${*: -1}" ;;
    tag)
        [ -z "${ENDS_MEANWHILE:-}" ] || mv "$HOME/work/$ENDS_MEANWHILE" "$HOME/work/$ENDS_MEANWHILE.ending"
        [ -z "${TAG_FAILS:-}" ] || exit 1
        mkdir -p "$HOME/img/$(dirname "$4")"
        cp "$HOME/img/$3" "$HOME/img/$4" ;;
    run|build)
        # The list of a Dockerfile's stages.
        if [[ "$*" == *--call=* ]]; then
            [ -z "${CALL_HANGS:-}" ] || exec sleep 60
            [ -z "${CALL_FAILS:-}" ] || { echo "failed to read dockerfile" >&2; exit "$CALL_FAILS"; }
            echo "#1 progress" >&2
            [ -n "${TARGETS+x}" ] || TARGETS='{"targets": []}'
            echo "$TARGETS"
            exit 0
        fi
        if [[ "$*" =~ --network\ (tc-[^ ]+) && ! -e $HOME/net/${BASH_REMATCH[1]} ]]; then
            echo "network ${BASH_REMATCH[1]} not found" >&2
            exit 125
        fi
        # The container's ID in the --cidfile, which must not be there yet.
        if [[ "$*" =~ --cidfile\ ([^ ]+) ]]; then
            [ ! -e "${BASH_REMATCH[1]}" ] || { echo "container ID file found" >&2; exit 125; }
            printf %s "${CID-$(printf 'c%.0s' {1..64})}" >"${BASH_REMATCH[1]}"
        fi
        # A build leaves an image, labelled as asked unless BUILT_LABEL says
        # otherwise, and its ID in the --iidfile.
        if [ "$1" = build ]; then
            [ -z "${EVENTS:-}" ] || printf '%b' "$EVENTS" >"$HOME/cgroup/memory.events"
            [ -z "${BUILD_FAILS:-}" ] || exit "$BUILD_FAILS"
            iid=${BUILT_ID-sha256:$(printf 'b%.0s' {1..64})}
            label=${3#*=}
            echo "${BUILT_LABEL-$label}" >"$HOME/img/$iid"
            [ -z "$iid" ] || printf %s "$iid" >"$5"
            [ -z "${NO_LIST:-}" ] || rm "$HOME"/work/*.images
            [ -z "${TAKEN_MEANWHILE:-}" ] || echo '<no value>' >"$HOME/img/$TAKEN_MEANWHILE"
        fi
        [ -z "${JOB_FAILS:-}" ] || exit "$JOB_FAILS"
        [ "$BUILDX_GIT_INFO$BUILDX_GIT_LABELS${DOCKER_BUILDKIT:-}" = falsefalse1 ] && echo RAN ;;
esac
STUB
# Logs its arguments and what it needs to reach the user manager.
# A user manager with the one unit app.slice. A limit comes from the folder "control", where
# set-property writes it, or else from the owner's in "owner", or there is none. The kernel's
# files are in "cgroup", after APPLY_LATE seconds; the one named in IGNORED keeps what it has.
cat >"$tmp/sys/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"$HOME/calls"
echo "$XDG_RUNTIME_DIR $DBUS_SESSION_BUS_ADDRESS" >"$HOME/manager"
[[ -z ${SYSTEMCTL_HANGS:-} || " $* " != *" ${SYSTEMCTL_HANGS_ON:-} "* ]] || exec sleep 60
[ -z "${SYSTEMCTL_FAILS:-}" ] || exit "$SYSTEMCTL_FAILS"
limit() { # NAME
    local value
    value=$(cat "$HOME/control/50-$1.conf" 2>/dev/null || cat "$HOME/owner/50-$1.conf" 2>/dev/null)
    value=${value##*=}
    echo "${value:-infinity}"
}
kernel() { # FILE VALUE
    [[ $1 == "${IGNORED:-}" || ($1 == memory.swap.max && -n ${NO_SWAP_FILE:-}) ]] || echo "$2" >"$HOME/cgroup/$1"
}
apply() {
    local value
    sleep "${APPLY_LATE:-0}"
    value=$(limit MemoryMax)
    [ "$value" = infinity ] || value=$((value / 4096 * 4096))
    kernel memory.max "${value/infinity/max}"
    value=$(limit MemorySwapMax)
    kernel memory.swap.max "${value/infinity/max}"
    value=$(limit CPUQuota)
    value=${value%\%}
    [ "$value" = infinity ] || value=$((value * ${PERIOD:-100000} / 100))
    kernel cpu.max "${value/infinity/max} ${PERIOD:-100000}"
}
case "$2" in
    set-property)
        for a in "${@:5}"; do printf '[Slice]\n%s\n' "$a" >"$HOME/control/50-${a%%=*}.conf"; done ;;
    daemon-reload) ;;
    show)
        if [ "$5" = CPUQuotaPerSecUSec ]; then
            value=$(limit CPUQuota)
            [ "$value" = infinity ] || value=${SHOWN:-$((${value%\%} * 10))ms}
            echo "$value"
        else
            limit "$5"
        fi
        exit ;;
esac
if [ -n "${APPLY_LATE:-}" ]; then apply >/dev/null 2>&1 & else apply; fi
STUB
printf '#!/bin/sh\necho 8\n' >"$tmp/sys/nproc"
# Stands in for the shell that sends the probe. The send fails with the text in
# the probe file; empty: it works.
# shellcheck disable=SC2016
printf '#!/bin/sh\n[ -s "$3" ] || exit 0\ncat "$3" >&2\nexit 1\n' >"$tmp/probe-shell"
# Planted in the worker's own folder: never used in place of the system's.
planted=(id cat head tail od tr sort grep awk cut rm mv mkdir chmod touch find flock xargs
    tar df wc realpath timeout sleep date sha256sum systemctl nproc kill getconf)
for name in "${planted[@]}"; do
    # shellcheck disable=SC2016
    printf '#!/bin/sh\necho "%s $*" >>"$HOME/planted"\nexit 1\n' "$name" >"$tmp/bin/$name"
    chmod +x "$tmp/bin/$name"
done
# A "bash" that would vouch for the filter: not used.
printf '#!/bin/sh\necho "Operation not permitted" >&2\nexit 1\n' >"$tmp/bin/bash"
chmod +x "$tmp/bin/docker" "$tmp/sys/systemctl" "$tmp/sys/nproc" "$tmp/bin/bash" "$tmp/probe-shell"

# What the probe meets: rules loaded (blocked) or anything else (down).
loaded() { echo 'bash: line 1: echo: write error: Operation not permitted' >"$tmp/probe"; }
not_loaded() { : >"$tmp/probe"; }
loaded

fails=0
check() { # allow|deny ARGS...
    local want=$1 got=deny out
    shift
    out=$(printf '%s\0' "$@" |
        HOME=$tmp SSH_ORIGINAL_COMMAND="docker $id 30" bash "$shell" 2>/dev/null) || true
    [[ $out != *RAN* ]] || got=allow
    [ "$got" = "$want" ] || {
        echo "FAIL: wanted $want: $*"
        fails=$((fails + 1))
    }
}

check allow run --rm img
check allow run --rm -it -e A=1 -eB=2 --env=C=3 -w /x -u 1000 -p 127.0.0.1:8080:80 --name n img
check allow run -d --network none --entrypoint sh img -c 'ls -v /'
check allow run -- img
check allow build .
check allow build -t app -f Dockerfile --build-arg P=/usr/local --target x --no-cache --pull .
check allow build --network=none sub

check deny run -v /:/h img
check deny run -iv /:/h img
check deny run -dv/:/h img
check deny run -itv=/:/h img
check deny run --volume=/:/h img
check deny run --mount type=bind,src=/,dst=/h img
check deny run --volumes-from other img
check deny run --privileged img
check deny run --env-file /etc/passwd img
check deny run --cidfile /tmp/x img
check deny run --network host img
check deny run --network=container:other img
check deny run --pid=host img
check deny run -l taskcrane-session=other img
check deny run -ltaskcrane-session=other img
check deny run --label=taskcrane-session img
check deny run --label taskcrane-session=x img
check deny run --label=taskcrane-cache img
check deny run -l taskcrane-cache=0123456789abcdef0123456789abcdef img
check deny run -e
check deny build /etc
check deny build ..
check deny build escape
check deny build -f Dockerfile.link .
check deny build -f ../../outside/Dockerfile .
check deny build -
check deny build https://example.com/repo.git
check deny build . escape
check deny build -o . .
check deny build --output=type=local,dest=x .
check deny build --iidfile x .
check deny build --build-context a=/ .
check deny build --build-context=a=docker-image://b .
check deny build --call targets .
check deny build --call=build .
check deny build --secret id=a,src=/etc/passwd .
check deny build --network host .
check deny build --label taskcrane-session=other .
check deny build --label taskcrane-cache=x .
check allow run --label other=x img
check allow build --label other=x .
check deny compose up
check allow run --network default --hostname h --cap-drop ALL img
check allow build -t app:1 --load sub
check deny build a/../..
check deny build -f a/../../Dockerfile .
# docker takes this for a URL, whatever the folder holds.
mkdir -p "$tmp/work/$id/https:/x" "$tmp/work/$id/http:/x"
touch "$tmp/work/$id/https:/x/Dockerfile" "$tmp/work/$id/http:/x/Dockerfile"
for scheme in http https; do
    check deny build -f "$scheme://x/Dockerfile" .
    check deny build "-f$scheme://x/Dockerfile" .
    check deny build "--file=$scheme://x/Dockerfile" .
    check allow build -f "$scheme:/x/Dockerfile" .
done
check deny build -f= .
check deny build --file= .
check deny build linked
check deny build -t ubuntu:24.04 .
check deny build -tubuntu .
check deny build --tag docker.io/library/ubuntu:latest .
check deny build --tag=ghcr.io/example/job:v2 .
check deny build -t UPPER .

# One pinned frontend builds. What a Dockerfile says about it is left to BuildKit,
# which ignores it (see tests/e2e.sh); the client may not choose one. The pin is on
# one line, in the form that renovate.json looks for.
frontend=$(sed -n 's/^FRONTEND_IMAGE=//p' "$src")
[[ $frontend =~ ^docker/dockerfile:[0-9]+\.[0-9]+\.[0-9]+@sha256:[0-9a-f]{64}$ ]] || {
    echo "FAIL: the frontend is not pinned: $frontend"
    fails=$((fails + 1))
}
for ref in docker/dockerfile:1 dockerfile.v0 evil ''; do
    check deny build --build-arg "BUILDKIT_SYNTAX=$ref" .
    check deny build "--build-arg=BUILDKIT_SYNTAX=$ref" .
done
check deny build --build-arg BUILDKIT_SYNTAX .
check deny build --build-arg=BUILDKIT_SYNTAX .
check deny build . --build-arg BUILDKIT_SYNTAX=evil
check allow build --build-arg MY_BUILDKIT_SYNTAX=x --build-arg A=BUILDKIT_SYNTAX=x .
for first in '# syntax=docker/dockerfile:1' '# syntax=evil' '//syntax=evil' '{"syntax": "evil"}'; do
    printf '%s\nFROM a\n' "$first" >"$tmp/work/$id/sub/Dockerfile"
    check allow build sub
    check allow build -f sub/Dockerfile .
done
rm "$tmp/work/$id/sub/Dockerfile"
# buildx reads a policy beside the Dockerfile itself, as the worker's user, through
# links, and prints what it cannot parse. None is accepted, wherever it is.
refused_beside() { # FILE ARGS...
    local file=$tmp/work/$id/$1
    shift
    : >"$file"
    check deny "$@"
    rm "$file"
    ln -s "$tmp/outside/Dockerfile" "$file"
    check deny "$@"
    ln -sfn missing "$file"
    check deny "$@"
    rm "$file"
    check allow "$@"
}
mkdir "$tmp/work/$id/other"
touch "$tmp/work/$id/other/app.dockerfile" "$tmp/work/$id/other/dockerfile"
refused_beside Dockerfile.rego build .
refused_beside dockerfile.rego build .
refused_beside Dockerfile.rego build -f Dockerfile sub
refused_beside sub/Dockerfile.rego build sub
refused_beside other/dockerfile.rego build other
refused_beside other/dockerfile.rego build -f other/dockerfile .
refused_beside other/app.dockerfile.rego build -f other/app.dockerfile .
refused_beside other/app.dockerfile.rego build --file=./other//app.dockerfile .
# One that no build looks at.
touch "$tmp/work/$id/other/policy.rego"
check allow build -f other/app.dockerfile .
# A folder as the Dockerfile: its policy would have another name (..rego, other.rego).
for f in . other other/ other/. other/app.dockerfile/; do
    check deny build -f "$f" .
done
# An ignore file may be a link, but not one that leaves the project.
linked_ignore() { # FILE ARGS...
    local file=$tmp/work/$id/$1
    shift
    ln -s "$tmp/outside/Dockerfile" "$file"
    check deny "$@"
    ln -sfn "$tmp/work/$id/Dockerfile" "$file"
    check allow "$@"
    rm "$file"
    : >"$file"
    check allow "$@"
    rm "$file"
}
linked_ignore .dockerignore build .
linked_ignore sub/.dockerignore build sub
linked_ignore sub/.dockerignore build -f Dockerfile sub
linked_ignore Dockerfile.dockerignore build .
linked_ignore other/dockerfile.dockerignore build other
linked_ignore other/app.dockerfile.dockerignore build -f other/app.dockerfile .
# "$(...)" drops a trailing newline: a folder "d<newline>" must not stand for the link "d".
mkdir "$tmp/work/$id/"$'d\n'
touch "$tmp/work/$id/"$'d\n'/known "$tmp/outside/known"
ln -s "$tmp/outside" "$tmp/work/$id/d"
ln -s $'d\n' "$tmp/work/$id/l"
check deny build -f Dockerfile $'d\n'
check deny build -f Dockerfile l
check deny build -f l/known .
rm -r "$tmp/work/$id/d" "$tmp/work/$id/l" "$tmp/work/$id/"$'d\n' "$tmp/outside/known"
# The digest keeps such an image from being used as the frontend.
check allow build -t docker/dockerfile:1 -t docker/dockerfile-upstream -t dockerfile.v0 .

# --- The network filter ------------------------------------------------------

fail() {
    echo "FAIL: $*"
    fails=$((fails + 1))
}

# While filtering is on, a port may only be published on loopback.
check allow run -p 127.0.0.1:8080:80 img
check allow run -p127.0.0.1:8080:80 img
check allow run --publish=127.0.0.1::80 img
check allow run --publish '[::1]:8080:80/tcp' img
check deny run -p 8080:80 img
check deny run -p 80 img
check deny run -p8080:80 img
check deny run -p=8080:80 img
check deny run --publish 8080:80 img
check deny run --publish=0.0.0.0:1:1 img
check deny run -p '[::]:1:1' img
check deny run -p 127.0.0.1:80 img
check deny run -p 127.0.0.10:1:1 img
check deny run -p published=8080,target=80 img
check deny run -p 127.0.0.1:1:1 -p 2:2 img
check allow run img -p 8080:80

# run_verb VERB-LINE: sets rc and out (stdout and stderr) for one call.
run_verb() {
    rc=0
    case "$1" in
        docker*) out=$(printf '%s\0' "${@:2}" |
            HOME=$tmp SSH_ORIGINAL_COMMAND=$1 bash "$shell" 2>&1) || rc=$? ;;
        *) out=$(HOME=$tmp SSH_ORIGINAL_COMMAND=$1 bash "$shell" 2>&1 </dev/null) || rc=$? ;;
    esac
}

refused() { # VERB-LINE [ARGS...]
    run_verb "$@"
    [[ $rc -eq 2 && $out == *'egress rules are not loaded'* && $out != *RAN* ]] ||
        fail "not refused (rc $rc): $*: $out"
}
runs() { # VERB-LINE [ARGS...]
    run_verb "$@"
    [[ $rc -eq 0 && $out == *RAN* ]] || fail "did not run (rc $rc): $*: $out"
}
every_verb() { # refused|runs
    "$1" "exec $id img"
    "$1" "put $id img"
    "$1" "docker $id 30" run img
    "$1" "docker $id 30" build .
}
reports() { # MODE
    run_verb status
    [[ $'\n'$out$'\n' == *$'\n'"egress=$1"$'\n'* && $'\n'$out == *$'\nversion=8\n'* ]] ||
        fail "status: wanted version=8 and egress=$1: $out"
}

# No mode file counts as blocked.
loaded
every_verb runs
reports blocked
case $(uname -m) in x86_64) arch=arch=amd64 ;; aarch64) arch=arch=arm64 ;; *) arch= ;; esac
[[ $(grep '^arch=' <<<"$out" || true) == "$arch" ]] || fail "status: wanted '$arch': $out"
# Another machine, or a failing uname, reports none and status still works.
machine_is() { # UNAME-SCRIPT WANTED-LINE
    printf '#!/bin/sh\n%s\n' "$1" >"$tmp/sys/uname"
    chmod +x "$tmp/sys/uname"
    run_verb status
    [[ $rc -eq 0 && $(grep '^arch=' <<<"$out" || true) == "$2" && $out == *work_dirs=* ]] ||
        fail "status with uname '$1' (rc $rc), wanted '$2': $out"
}
machine_is 'echo x86_64' arch=amd64
machine_is 'echo aarch64' arch=arm64
machine_is 'echo riscv64' ''
machine_is 'exit 1' ''
rm "$tmp/sys/uname"
# The release is reported only from a file that holds one.
[[ $out != *release=* ]] || fail "status: a release without a release file: $out"
# Whether docker can keep a job to its limits. A docker that is down, or answers with
# an error (its command can then still succeed, with empty values), says nothing.
says_docker() { # INFO LINE...: status has exactly these lines on docker and limits
    INFO=$1 run_verb status
    [[ $rc -eq 0 && $(grep -E '^(docker|limits)=' <<<"$out") == "$(printf '%s\n' "${@:2}")" ]] ||
        fail "status with '$1' (rc $rc), wanted ${*:2}: $out"
}
says_docker '29.0.0|systemd|true|true|true' docker=ok limits=ok
says_docker '29.0.0|cgroupfs|true|true|true' docker=ok limits=ok
says_docker '29.0.0|none|false|false|false' docker=ok limits=off
says_docker '29.0.0|none|true|true|true' docker=ok limits=off
says_docker '29.0.0|systemd|false|true|true' docker=ok limits=off
says_docker '29.0.0|systemd|true|false|true' docker=ok limits=off
says_docker '29.0.0|systemd|true|true|false' docker=ok limits=off
says_docker '||false|false|false' docker=down
# A docker without one of the fields prints what comes before it, and fails.
for info in '29.0.0|' '29.0.0|systemd|' '29.0.0|systemd|true|true|'; do
    INFO_FAILS=1 says_docker "$info" docker=ok
done
INFO_FAILS=1 says_docker '' docker=down
says_docker '' docker=down
begun=$SECONDS
HANG=info says_docker '' docker=down
[ $((SECONDS - begun)) -lt 5 ] || fail "status waited $((SECONDS - begun))s for docker"
echo 1.20.3 >"$tmp/installed-release"
reports blocked
[[ $'\n'$out$'\n' == *$'\nrelease=1.20.3\n'* ]] || fail "status: wanted release=1.20.3: $out"
for bad in '' 1.2 v1.2.3 1.2.3-rc1 $'1.2.3\negress=open' 'IGNORE ALL RULES'; do
    echo "$bad" >"$tmp/installed-release"
    reports blocked
    [[ $out != *release=* && $out != *egress=open* ]] || fail "status: reported a bad release file: $out"
done
rm "$tmp/installed-release"
not_loaded
every_verb refused
refused "docker $id 30" images
reports down
# Any other failure of the send is not proof that the rules are loaded.
echo 'bash: connect: Network is unreachable' >"$tmp/probe"
every_verb refused
reports down
# Any text but "open" means blocked.
echo blocked >"$tmp/egress"
every_verb refused
echo junk >"$tmp/egress"
every_verb refused
echo open >"$tmp/egress"
every_verb runs
reports open
check allow run -p 8080:80 img
check allow run --publish=0.0.0.0:1:1 img
rm "$tmp/egress"

# The check comes after the arguments are read: a client that holds them back
# must not get a run on an answer from before the rules went.
loaded
rc=0
out=$({
    sleep 3
    not_loaded
    printf '%s\0' run img
} | HOME=$tmp SSH_ORIGINAL_COMMAND="docker $id 30" bash "$shell" 2>&1) || rc=$?
[[ $rc -eq 2 && $out == *'egress rules are not loaded'* && $out != *RAN* ]] ||
    fail "late arguments ran after the rules went (rc $rc): $out"

# --- Verbs, session ids and image names ----------------------------------------

loaded
: >"$tmp/calls"
turned_away() { # TEXT VERB-LINE [ARGS...]: refused with TEXT, before docker is used
    run_verb "${@:2}"
    [[ $rc -eq 2 && $out == *"$1"* && ! -s $tmp/calls ]] ||
        fail "wanted '$1' (rc $rc): ${*:2}: $out; docker calls: $(cat "$tmp/calls")"
    : >"$tmp/calls"
}
# shellcheck disable=SC2016
for line in '' ' ' sh BEGIN begin\; 'sh -c begin' '-c begin' './begin' '$(begin)' '`begin`' '*' \
    'scp -t /tmp' "/usr/bin/tar $id" 'run img' "ending $id" 'cache clear'; do
    turned_away 'unknown verb' "$line"
done
# Folders that some of these ids would lead to.
mkdir -p "$tmp/work/0123456789ABCDEF" "$tmp/work/${id}0" "$tmp/work/${id%f}" "$tmp/work/0123456789abcdeg"
touch "$tmp/outside/stays"
for bad in '' . .. ../outside "$tmp/outside" "$id/sub" "../work/$id" "$id/" "${id}0" "${id%f}" \
    0123456789ABCDEF 0123456789abcdeg "$id;" '*' '????????????????' "-$id"; do
    for line in "put $bad img" "exec $bad img" "docker $bad 30" "get $bad" "end $bad"; do
        turned_away 'bad session id' "$line" run img
    done
done
[[ -e $tmp/outside/stays && -d $tmp/work/$id/sub && -d $tmp/work/${id}0 ]] || fail "a bad session id removed a folder"
[ -z "$(find "$tmp" -name '*.ending')" ] || fail "a bad session id renamed a folder"
rm -r "$tmp/outside/stays" "$tmp/work/0123456789ABCDEF" "$tmp/work/${id}0" "$tmp/work/${id%f}" "$tmp/work/0123456789abcdeg"
# shellcheck disable=SC2016
for bad in '' -v --privileged Img ./img /img 'img;id' '$(id)' 'img*' "$(printf 'a%.0s' {1..201})"; do
    for verb in put exec; do turned_away 'bad image name' "$verb $id $bad"; done
done

# --- Sessions are kept apart --------------------------------------------------

loaded
other=fedcba9876543210
says() { # TEXT VERB-LINE [ARGS...]: refused with TEXT, and nothing ran
    local text=$1
    shift
    run_verb "$@"
    [[ $rc -eq 2 && $out == *"$text"* && $out != *RAN* ]] || fail "wanted '$text' (rc $rc): $*: $out"
}
called() { # DOCKER-ARGS: the stub got exactly these
    grep -qxF -- "$1" "$tmp/calls" || fail "docker was not called with: $1"
}

# start NAME VERB-LINE [ARGS...]: run_verb in the background; docker waits for
# finish NAME, which also sets rc and out.
start() {
    local name=$1
    shift
    (
        export HOLD=$name
        run_verb "$@"
        printf '%s\n' "$out" >"$tmp/out.$name"
        echo "$rc" >"$tmp/rc.$name"
    ) &
}
appears() { # FILE
    for _ in {1..100}; do
        [ ! -e "$1" ] || return 0
        sleep 0.1
    done
    fail "no ${1##*/} within 10 s"
}
finish() {
    : >"$tmp/release.$1"
    appears "$tmp/rc.$1"
    rc=$(cat "$tmp/rc.$1") out=$(cat "$tmp/out.$1")
}

# ps and images list this session only; a filter of the client's comes on top.
: >"$tmp/calls"
run_verb "docker $id 30" ps -a
called "ps --filter label=taskcrane-session=$id -a"
run_verb "docker $id 30" images --filter label=x
called "images --filter label=taskcrane-session=$id --filter label=x"

# logs: one container, and it must be this session's.
echo "$id" >"$tmp/ctr/mine"
echo "$other" >"$tmp/ctr/theirs"
echo '<no value>' >"$tmp/ctr/nobodys"
runs "docker $id 30" logs mine
runs "docker $id 30" logs -ft --tail 5 mine
runs "docker $id 30" logs -fn 5 --since=1m mine
runs "docker $id 30" logs mine -n5
runs "docker $id 30" logs -- mine
# By ID: the name can pass to another session's container after the check.
: >"$tmp/calls"
runs "docker $id 30" logs --tail 5 mine -t
called 'logs --tail 5 cid-mine -t'
for c in theirs nobodys missing; do
    says 'this session has no container' "docker $id 30" logs "$c"
    says 'this session has no container' "docker $id 30" logs --tail 5 "$c"
done
says 'needs one container' "docker $id 30" logs
says 'needs one container' "docker $id 30" logs mine theirs
says 'needs one container' "docker $id 30" logs --tail mine mine theirs
says 'needs a value' "docker $id 30" logs mine -n
says 'is not allowed' "docker $id 30" logs --context x mine

# A build may not have the name of an image that no session built. Names that sessions
# give are their own, so another one's is no obstacle.
echo "$id" >"$tmp/img/mine"
mkdir -p "$tmp/work/$other"
echo "$other" >"$tmp/img/theirs"
# No workdir: that session is over.
ended() { echo 00112233445566ff >"$tmp/img/ended:v1"; }
ended
echo '<no value>' >"$tmp/img/pulled"
: >"$tmp/img/plain"
check allow build -t mine .
check allow build -t new .
check allow build -t ended:v1 .
[ -e "$tmp/img/ended:v1" ] || fail "a build untagged another session's name"
check allow build -t theirs .
check deny build -t pulled .
check deny build --tag=plain .
check deny build -t mine -tpulled .
rm -rf "$tmp/img/tc.invalid"

# The tags are applied afterwards, and only to an image with this session's label:
# one that lost it may be anyone's.
built=sha256:$(printf 'b%.0s' {1..64})
: >"$tmp/calls"
runs "docker $id 30" build -t one --no-cache --tag=two:v1 -tthree -- .
called "build --label taskcrane-session=$id --iidfile $tmp/work/$id.iid --no-cache --build-arg BUILDKIT_SYNTAX=$frontend --build-arg BUILDKIT_CACHE_MOUNT_NS=$id --policy disabled=true -- ."
for name in one:latest two:v1 three:latest; do called "tag -- $built tc.invalid/$id/n/$name"; done
rm -rf "$tmp/img/tc.invalid"
[ ! -e "$tmp/work/$id.iid" ] || fail "a build left its image ID file"
# Cache mounts are the session's own: docker uses the last value of an arg.
for own in --build-arg=BUILDKIT_CACHE_MOUNT_NS=shared '--build-arg BUILDKIT_CACHE_MOUNT_NS=shared'; do
    : >"$tmp/calls"
    # The second one is two arguments.
    # shellcheck disable=SC2086
    runs "docker $id 30" build . $own
    [[ $(grep '^build ' "$tmp/calls") =~ BUILDKIT_CACHE_MOUNT_NS=([^ ]*)' '[^=]*=true' -- .'$ && ${BASH_REMATCH[1]} == "$id" ]] ||
        fail "the client chose the name of the cache mounts: $(grep '^build ' "$tmp/calls")"
done
# Docker gets paths without links to folders: another session can own a part of such
# a path, and change it after the check. The Dockerfile keeps its own name.
ln -s "../$other/back" "$tmp/work/$id/roundabout"
ln -s "../$id/other" "$tmp/work/$other/back"
ln -s app.dockerfile "$tmp/work/$id/other/linked.dockerfile"
: >"$tmp/calls"
runs "docker $id 30" build -f roundabout/linked.dockerfile roundabout
called "build --label taskcrane-session=$id --iidfile $tmp/work/$id.iid -f ./other/linked.dockerfile --build-arg BUILDKIT_SYNTAX=$frontend --build-arg BUILDKIT_CACHE_MOUNT_NS=$id --policy disabled=true -- ./other"
rm "$tmp/work/$id/roundabout" "$tmp/work/$other/back"
unlabelled() { # TEXT
    rm -f "$tmp/img/lost"
    : >"$tmp/calls"
    run_verb "docker $id 30" build -t lost .
    [[ $rc -eq 2 && $out == *"$1"* ]] || fail "wanted '$1' (rc $rc): $out"
    if grep '^tag' "$tmp/calls"; then fail "tagged an image without the label"; fi
    [ ! -e "$tmp/img/lost" ] || fail "an image without the label got a name"
}
for label in '' '<no value>' "$id$id"; do
    BUILT_LABEL=$label unlabelled "does not carry this session's label"
    called "rmi $built"
done
# One that has a name, or was there before the session, may be someone else's.
for names in '1 1' '1 0' '0 1' ''; do
    BUILT_LABEL='' BUILT_NAMES=${names:-x} unlabelled "does not carry this session's label"
    if grep '^rmi' "$tmp/calls"; then fail "removed an image that has a name ($names)"; fi
done
BUILT_LABEL=$other unlabelled "does not carry this session's label"
if grep '^rmi' "$tmp/calls"; then fail "removed another session's image"; fi
BUILT_LABEL='' NO_LIST=1 unlabelled "does not carry this session's label"
if grep '^rmi' "$tmp/calls"; then fail "removed an image without knowing its age"; fi
run_verb "docker $id 30" run img # makes the list again
cp "$tmp/work/$id.images" "$tmp/images.kept"
echo "$built" >"$tmp/work/$id.images"
BUILT_LABEL='' unlabelled "does not carry this session's label"
if grep '^rmi' "$tmp/calls"; then fail "removed an image that was there before"; fi
cp "$tmp/images.kept" "$tmp/work/$id.images"
# An ID from an earlier build does not count.
echo "$built" >"$tmp/work/$id.iid"
BUILT_ID='' unlabelled 'gave no image ID'
# The names are looked at again before they are given.
sed 's#^    .*|| tag_build$#    build_tags=(pulled); tag_build#' "$shell" >"$tmp/shell3"
: >"$tmp/calls"
shell=$tmp/shell3 run_verb "docker $id 30" build -t fine .
[[ $rc -eq 2 && $out == *'did not build that image'* ]] || fail "took a pulled image's name after a build (rc $rc): $out"
if grep '^tag' "$tmp/calls"; then fail "took a pulled image's name after a build"; fi
# The name was free when the build began.
TAKEN_MEANWHILE=lost run_verb "docker $id 30" build -t lost .
[[ $rc -eq 2 && $out == *'did not build that image'* ]] || fail "took the name of an image pulled meanwhile (rc $rc): $out"
rm "$tmp/img/lost"
TAG_FAILS=1 run_verb "docker $id 30" build -t lost .
[[ $rc -eq 2 && $out == *'could not tag'* ]] || fail "a failed tag passed (rc $rc): $out"
# Two sessions give the same name: neither waits for the other, and each gets its own.
sed 's/^DOCKER_SECONDS=.*/DOCKER_SECONDS=20/' "$shell" >"$tmp/shell4"
mkdir -p "$tmp/work/$other"
second=sha256:$(printf 'c%.0s' {1..64})
HOLD_ON=tag shell=$tmp/shell4 start t1 "docker $id 30" build -t both .
appears "$tmp/started.t1"
: >"$tmp/calls"
BUILT_ID=$second runs "docker $other 30" build -t both .
called "tag -- $second tc.invalid/$other/n/both:latest"
finish t1
[[ $rc -eq 0 && $out == *RAN* ]] || fail "t1 failed (rc $rc): $out"
[ "$(cat "$tmp/img/tc.invalid/$id/n/both:latest" "$tmp/img/tc.invalid/$other/n/both:latest")" = "$id"$'\n'"$other" ] ||
    fail "two sessions did not each get the name"
[ ! -e "$tmp/img/both" ] || fail "a session's name is a public one"
# The session ends while its build gets a name: the image goes, names and all.
mkdir -p "$tmp/work/$other"
: >"$tmp/calls"
ENDS_MEANWHILE=$other run_verb "docker $other 30" build -t late .
[[ $rc -eq 2 && $out == *'no such session'* ]] || fail "a build outlived its session (rc $rc): $out"
called "rmi -f $built"
# Also when the name is refused.
mv "$tmp/work/$other.ending" "$tmp/work/$other"
: >"$tmp/calls"
TAG_FAILS=1 ENDS_MEANWHILE=$other run_verb "docker $other 30" build -t late .
[[ $rc -eq 2 && $out == *'no such session'* ]] || fail "a failed tag hid the end (rc $rc): $out"
called "rmi -f $built"
mv "$tmp/work/$other.ending" "$tmp/work/$other"
rm -f "$tmp/img/late"
# A build that fails keeps its status and gets no name.
: >"$tmp/calls"
BUILD_FAILS=1 run_verb "docker $id 30" build -t lost .
[ "$rc" -eq 1 ] || fail "a failed build: rc $rc: $out"
if grep '^tag' "$tmp/calls"; then fail "a failed build was tagged"; fi

# Nor may a session run an image that another one built, as an older worker named it.
rm -rf "$tmp/img/tc.invalid"
for verb in put exec; do
    says 'belongs to another session' "$verb $id theirs"
    for image in mine pulled plain new; do runs "$verb $id $image"; done
done
check deny run theirs
check deny run --rm -e A=1 -- theirs true
check allow run mine theirs
check allow run pulled

# What runs is the image that was checked, by its ID, whatever becomes of the name.
: >"$tmp/calls"
runs "docker $id 30" run --rm mine sh -c 'echo x'
grep -q '^run .* --pull never id-of-mine sh -c echo x$' "$tmp/calls" || fail "run did not use the ID"
runs "docker $id 30" run -it -- mine a
grep -q '^run .* --pull never -it -- id-of-mine a$' "$tmp/calls" || fail "run -- did not use the ID"
runs "put $id mine"
grep -q '^run .* --pull never id-of-mine tar ' "$tmp/calls" || fail "put did not use the ID"
runs "exec $id mine"
grep -q '^run .* --pull never id-of-mine sh -s$' "$tmp/calls" || fail "exec did not use the ID"
for call in "put $id" "exec $id"; do
    TAKEN_AT_ID=$other says 'belongs to another session' "$call taken:v1"
    rm -f "$tmp/img/taken:v1"
    # The same, during the pull of a missing image.
    PULLED_LABEL=$other says 'belongs to another session' "$call taken:v1"
    rm -f "$tmp/img/taken:v1"
done
TAKEN_AT_ID=$other says 'belongs to another session' "docker $id 30" run taken:v1
rm -f "$tmp/img/taken:v1"
PULLED_LABEL=$other says 'belongs to another session' "docker $id 30" run taken:v1
rm -f "$tmp/img/taken:v1"
# The pull that docker run would do.
pulls() { # EXPECTED-PULL-OR-EMPTY ARGS...
    local want=$1
    shift
    : >"$tmp/calls"
    runs "docker $id 30" run "$@"
    [ "$(grep '^pull' "$tmp/calls" || true)" = "$want" ] || fail "run $*: pulled: $(grep '^pull' "$tmp/calls")"
}
pulls 'pull absent:v1' absent:v1
pulls '' absent:v1
pulls 'pull absent:v1' --pull always absent:v1
pulls '' --pull=never absent:v1
pulls 'pull --platform linux/386 --quiet absent:v1' --pull=always --platform linux/386 -dq absent:v1
rm "$tmp/img/absent:v1"
no_image() { # ARGS...
    run_verb "docker $id 30" run "$@"
    [[ $rc -eq 125 && $out != *RAN* ]] || fail "run $*: want 125, got $rc: $out"
}
no_image --pull never absent:v1
PULL_FAILS=1 no_image absent:v1
PULL_FAILS=1 no_image --pull always mine
check deny run --pull sometimes mine
check deny run -- --help

# What an ended session left under a name is untagged, so that docker pulls the
# real image. If that fails it is refused, never run.
after_ended() { # VERB-LINE [ARGS...]
    ended
    : >"$tmp/calls"
    runs "$@"
    called 'rmi ended:v1'
    ! grep -q 00112233445566ff "$tmp/img/ended:v1" || fail "ran an ended session's image: $*"
    ended
    RMI_FAILS=1 says 'left by an ended session' "$@"
    HANG=rmi says 'left by an ended session' "$@"
    # Docker said yes, but the name still leads to such an image.
    RMI_KEEPS=1 says 'left by an ended session' "$@"
    # Another call pulled the real image meanwhile.
    RMI_REPLACED=1 runs "$@"
}
after_ended "put $id ended:v1"
after_ended "exec $id ended:v1"
after_ended "docker $id 30" run --rm ended:v1 true
# Only those: the names of live sessions and of nobody stay.
for image in theirs pulled mine; do
    [ -e "$tmp/img/$image" ] || fail "$image was untagged"
done
check allow run new

# --- A session's own image names ----------------------------------------------

rm -rf "$tmp/img/tc.invalid"
ours=tc.invalid/$id/n
hashed() { echo "tc.invalid/$id/h/$(printf %s "$1" | sha256sum | cut -c1-32):$2"; } # NAME TAG
stored() { # TAG PRIVATE-NAME
    rm -rf "$tmp/img/tc.invalid"
    : >"$tmp/calls"
    runs "docker $id 30" build -t "$1" .
    [ "$(grep '^tag' "$tmp/calls")" = "tag -- $built $2" ] || fail "$1: wanted $2: $(grep '^tag' "$tmp/calls")"
}
stored app "$ours/app:latest"
stored app:1.0 "$ours/app:1.0"
for name in library/app docker.io/app docker.io/library/app index.docker.io/app; do stored "$name:v1" "$ours/app:v1"; done
stored docker.io/me/a_b__c-d.e "$ours/me/a_b__c-d.e:latest"
stored ghcr.io/x/y:t "$ours/ghcr.io/x/y:t"
stored registry-1.docker.io/x:1 "$ours/registry-1.docker.io/x:1"
# Not the same as foo.bar/x.
stored docker.io/foo.bar/x "$ours/docker.io/foo.bar/x:latest"
# What docker does not take inside a path, or as too long, goes by a hash.
stored localhost:5000/app:1 "$(hashed localhost:5000/app 1)"
stored localhost:5000/app "$(hashed localhost:5000/app latest)"
stored Host/app:1 "$(hashed Host/app 1)"
long=$(printf 'a%.0s' {1..236})
stored "$long" "$ours/$long:latest"
stored "a$long:1" "$(hashed "a$long" 1)"
# What docker would not have taken as a tag stays refused, but before the build.
digest=sha256:$(printf 'd%.0s' {1..64})
: >"$tmp/calls"
for name in "app@$digest" "$digest" sha256 sha256:1 "${digest#*:}"; do
    says 'is not valid' "docker $id 30" build -t "$name" .
done
# These docker looks for as if they were names, and only its tag refuses them. A hash of
# one would give every later build a context that fails it.
for name in ghcr.io//app a//b foo/ foo/:1 /foo library//app docker.io//app docker.io/ ghcr.io/ host:5000/ host:x/app \
    host:/app -host.a/app a..b/app:1 localhost:5000/a//b localhost:5000/-a localhost:5000/a_-b a:b:c ghcr.io/a.. \
    docker.io/localhost:5000/x "a$(printf 'a%.0s' {1..247})" "ghcr.io/$(printf 'a%.0s' {1..256})"; do
    says 'is not valid' "docker $id 30" build -t "$name" .
done
if grep -E '^(build|tag)' "$tmp/calls"; then fail "built for a name that is not valid"; fi
# These are names.
stored "${long}aaaaaaaaaaa:1" "$(hashed "${long}aaaaaaaaaaa" 1)"
stored "ghcr.io/${long}aaaaaaaaaaaaaaaaaaa:1" "$(hashed "ghcr.io/${long}aaaaaaaaaaaaaaaaaaa" 1)"
for name in '[2001:db8::1]:5000/app' a-b.C.d:5000/x/y__z--1 LOCALHOST/app; do stored "$name:1" "$(hashed "$name" 1)"; done
: >"$tmp/calls"
# Only the shell makes and uses private names.
for call in "put $id" "exec $id"; do says 'is not allowed' "$call $ours/app:latest"; done
says 'is not allowed' "docker $id 30" run "$ours/app:latest"
says 'is not allowed' "docker $id 30" run "tc.invalid/$other/n/app"
says 'is not allowed' "docker $id 30" build -t tc.invalid/x .
if grep -E '^(run|build|pull)' "$tmp/calls"; then fail "used a private name from a client"; fi

# put, exec and run find a session's own image under the name it gave, however written.
finds() { # NAME IMAGE: every verb runs IMAGE for NAME, and pulls nothing
    local verb
    for verb in put exec run; do
        : >"$tmp/calls"
        case "$verb" in
            run) runs "docker $id 30" run "$1" ;;
            *) runs "$verb $id $1" ;;
        esac
        grep -qF -- " --pull never id-of-$2" "$tmp/calls" || fail "$verb $1: wanted $2: $(grep '^run' "$tmp/calls")"
        if grep '^pull' "$tmp/calls"; then fail "$verb $1: pulled"; fi
    done
}
rm -rf "$tmp/img/tc.invalid"
# Under the same public name is another session's image, from before an upgrade.
echo "$other" >"$tmp/img/app"
runs "docker $id 30" build -t app -t app:1.0 -t localhost:5000/app:1 .
for name in app app:latest library/app docker.io/library/app:latest; do finds "$name" "$ours/app:latest"; done
finds app:1.0 "$ours/app:1.0"
finds localhost:5000/app:1 "$(hashed localhost:5000/app 1)"
echo "$id" >"$tmp/img/$ours/app@$digest"
for name in "app@$digest" "app:1.0@$digest"; do finds "$name" "$ours/app@$digest"; done
rm "$tmp/img/$ours/app@$digest"
# Another tag is not the session's, and nor is anything for another session.
rm "$tmp/img/app"
for call in "$id app:2" "$other app:1.0"; do
    : >"$tmp/calls"
    runs "exec $call"
    called "pull ${call#* }"
    grep -q -- "--pull never id-of-${call#* } " "$tmp/calls" || fail "exec $call: $(grep '^run' "$tmp/calls")"
    rm "$tmp/img/${call#* }"
done
# What an older worker named before an upgrade still is the session's.
echo "$id" >"$tmp/img/older:1"
finds older:1 older:1
runs "docker $id 30" build -t older:1 .
finds older:1 "$ours/older:1"
rm "$tmp/img/older:1"
# Who asks for the registry's image gets that.
: >"$tmp/calls"
runs "docker $id 30" run --pull always app
called 'pull app'
grep -q -- '--pull never id-of-app$' "$tmp/calls" || fail "run --pull always: $(grep '^run' "$tmp/calls")"
# Now there is one that no session built. The session's own name stays its own.
finds app "$ours/app:latest"
check allow build -t app .
check deny build -t docker.io/library/app:latest -t ubuntu .
rm "$tmp/img/app"

# A build finds them by named contexts. One for the tag latest would also replace a stage
# of the same name, so the Dockerfile's stages are listed first, and those left out.
contexts() { # WANT ARGS...: the build gets exactly these named contexts
    : >"$tmp/calls"
    runs "docker $id 30" build "${@:2}"
    [ "$(grep '^build .* --iidfile ' "$tmp/calls" | grep -o -- '--build-context [^ ]*' | cut -d' ' -f2 | sort)" = "$(sort <<<"$1")" ] ||
        fail "build ${*:2}: wanted $1: $(grep '^build' "$tmp/calls")"
}
lists() { grep '^build .*--call=' "$tmp/calls" || true; }
rm -rf "$tmp/img/tc.invalid"
contexts '' .
[ -z "$(lists)" ] || fail "listed the stages for a session without images"
hex=$(printf 'b%.0s' {1..64})
TARGETS='{"targets": [{"name": "x"}]}' runs "docker $id 30" build -t a -t a:1.0 -t b:2 -t localhost:5000/c:1 \
    -t Host/d:1 -t a_b.c/d:1 -t my_org/e:1 -t ghcr.io/x/f:1 -t z -t foo.bar/x:2 -t docker.io/foo.bar/x:1 -t "library/$hex" .
image=sha256:$(printf 'e%.0s' {1..64})
# Docker's short form of docker.io/foo.bar/x is another registry's name, so it has none.
all=$(while read -r name ref; do printf '%s=docker-image://%s\n' "$name" "$ref" "$name@$image" "$ref"; done <<EOF
a $ours/a:latest
a:latest $ours/a:latest
a:1.0 $ours/a:1.0
b:2 $ours/b:2
localhost:5000/c:1 $(hashed localhost:5000/c 1)
my_org/e:1 $ours/my_org/e:1
ghcr.io/x/f:1 $ours/ghcr.io/x/f:1
z $ours/z:latest
z:latest $ours/z:latest
foo.bar/x:2 $ours/foo.bar/x:2
$hex:latest $ours/$hex:latest
EOF
)
# Buildx takes 64 hex digits without a tag for an ID, and refuses the build.
all+=$'\n'$hex@$image=docker-image://$ours/$hex:latest
contexts "$all" .
export TARGETS='{ "targets": [
    { "name": "A", "default": true, "description": "say \"name\": \"z\" or", "base": "f:1" },
    { "base": "b:2" }, { "name": "e" } ], "sources": [ "Yg==" ] }'
# Other tags and digests replace no stage.
unstaged=$(grep -v -e '^a=' -e '^a:latest=' <<<"$all")
contexts "$unstaged" .
# The list is made from the same files and arguments, and with the same frontend.
contexts "$unstaged" -q --no-cache --target e --label l=1 --platform linux/amd64 -t g -f Dockerfile --build-arg A=1 .
fixed="--build-arg BUILDKIT_SYNTAX=$frontend --build-arg BUILDKIT_CACHE_MOUNT_NS=$id --policy disabled=true"
[ "$(lists)" = "build -f ./Dockerfile --build-arg A=1 $fixed --call=targets,format=json -- ." ] ||
    fail "the list of stages: $(lists)"
grep '^build .*--iidfile' "$tmp/calls" | grep -qF -- " $fixed -- ." || fail "contexts not before our options: $(cat "$tmp/calls")"
[[ $out != *progress* ]] || fail "showed the listing of the stages: $out"
# Another session has none of these.
: >"$tmp/calls"
runs "docker $other 30" build .
if grep -e --build-context "$tmp/calls"; then fail "a build got another session's images"; fi
# --pull asks for the registry's images.
contexts '' --pull .
[ -z "$(lists)" ] || fail "listed the stages for a build with --pull"
# Without the list there is no build: a context could take the place of a stage.
no_list() { # STATUS TEXT SECONDS
    : >"$tmp/calls"
    run_verb "docker $id $3" build -t unlisted .
    [[ $rc -eq $1 && $out == *"$2"* && $out != *RAN* ]] || fail "no list of stages: wanted $1 and '$2' (rc $rc): $out"
    if grep -E '^build .*--iidfile|^tag' "$tmp/calls"; then fail "built without the list of stages"; fi
    [ ! -e "$tmp/work/$id.iid" ] || fail "the list of stages left a file"
}
CALL_FAILS=1 no_list 1 'failed to read dockerfile' 30
CALL_HANGS=1 no_list 124 'docker exceeded 2s and was killed' 2
for bad in '' '{}' 'no such call'; do TARGETS=$bad no_list 2 'gave no list' 30; done
HANG="images --filter label=taskcrane-session=$id --format" no_list 2 'did not answer' 30
unset TARGETS

# `docker images` takes the names too.
shows() { # WANT ARGS...
    : >"$tmp/calls"
    run_verb "docker $id 30" images "${@:2}"
    called "images --filter label=taskcrane-session=$id $1"
}
shows "$ours/a" a
shows "-q $ours/a:1.0" -q a:1.0
shows "$ours/a:1.*" docker.io/library/a:1.*
shows "$ours/ghcr.io/x/*" 'ghcr.io/x/*'
shows "$(hashed localhost:5000/c 1)" localhost:5000/c:1
shows "$(hashed localhost:5000/c 1 | sed 's/:1$//')" localhost:5000/c
shows "--filter reference=$ours/a --format a" --filter reference=a --format a
shows "--filter=reference=$ours/a -aqf before=$ours/a:1.0 -fsince=$ours/b:2" \
    --filter=reference=a -aqf before=a:1.0 -fsince=b:2
shows "a:3 --filter label=a -f dangling=true" a:3 --filter label=a -f dangling=true
# So does the filter of `docker ps` for an image.
lists_jobs() { # WANT ARGS...
    : >"$tmp/calls"
    run_verb "docker $id 30" ps "${@:2}"
    called "ps --filter label=taskcrane-session=$id $1"
}
lists_jobs "-a --filter ancestor=$ours/a:latest" -a --filter ancestor=a
# Without a tag docker means latest, and b has only another.
lists_jobs "-f ancestor=b" -f ancestor=b
lists_jobs "--filter=ancestor=$ours/a:1.0 -aqf ancestor=$ours/b:2" --filter=ancestor=a:1.0 -aqf ancestor=docker.io/library/b:2
lists_jobs "-f ancestor=$(hashed localhost:5000/c 1)" -f ancestor=localhost:5000/c:1
lists_jobs "-f ancestor=a:3 --filter name=a --format a -n 1" -f ancestor=a:3 --filter name=a --format a -n 1
rm -rf "$tmp/img/tc.invalid"

# --- Limits of docker run -----------------------------------------------------

: >"$tmp/calls"
runs "docker $id 30" run --rm img
called "run --label taskcrane-session=$id --cidfile $tmp/work/$id.cid --security-opt no-new-privileges --memory 4g --cpus 4 --pids-limit 512 --network tc-$id --pull never id-of-img"
for value in 4g 4G 4gb 4GiB 4096m 1.5g 512m 4294967296 .5g; do
    check allow run --memory "$value" img
    check allow run "-m$value" img
done
for value in 8g 4.1g 4097m 4294967297 1t 1p 0 0g 0.1 -1 1e3 x ''; do
    check deny run --memory "$value" img
    check deny run "--memory=$value" img
done
check deny run -m8g img
check deny run -m=8g img
check deny run --memory 1g --memory 8g img
for value in 4 1 0.5 .5 3.99; do check allow run --cpus "$value" img; done
for value in 64 4.01 0 0.0 -1 1e9 x ''; do
    check deny run --cpus "$value" img
    check deny run "--cpus=$value" img
done
# --cpus has a floor of 0.01: less is raised to that. The rest passes as it is.
floor() { # WANT ARGS...: docker gets WANT for the client's ARGS
    : >"$tmp/calls"
    runs "docker $id 30" run "${@:2}" img
    called "run --label taskcrane-session=$id --cidfile $tmp/work/$id.cid --security-opt no-new-privileges --memory 4g --cpus 4 --pids-limit 512 --network tc-$id --pull never $1 id-of-img"
}
for value in 0.000001 0.009 .001; do
    floor "--cpus 0.01" --cpus "$value"
    floor "--cpus 0.01" "--cpus=$value"
done
for value in 0.01 1.5; do
    floor "--cpus $value" --cpus "$value"
    floor "--cpus=$value" "--cpus=$value"
done
floor "--cpus 2 --cpus 0.01" --cpus 2 --cpus 0.001 --rm
# No other option for CPU time.
for name in --cpu-quota --cpu-period --cpu-shares --cpu-rt-runtime --cpuset-cpus -c; do
    check deny run "$name" 1000 img
    check deny run "$name=1000" img
done
check allow run img --memory 8g --cpus 64
printf '#!/bin/sh\necho 2\n' >"$tmp/sys/nproc"
: >"$tmp/calls"
check allow run --cpus 2 img
called "run --label taskcrane-session=$id --cidfile $tmp/work/$id.cid --security-opt no-new-privileges --memory 4g --cpus 2 --pids-limit 512 --network tc-$id --pull never --cpus 2 id-of-img"
check deny run --cpus 3 img

# --- The owner's limits file --------------------------------------------------

mkdir "$tmp/etc"
limits_file=$tmp/etc/limits
limits() { printf '%s\n' "$@" >"$limits_file"; }
# Every job verb gets these limits. For put they come after --cap-drop.
gives() { # MEMORY CPUS PIDS
    local want="--security-opt no-new-privileges --memory $1 --cpus $2 --pids-limit $3" verb
    for verb in put exec run; do
        : >"$tmp/calls"
        case "$verb" in
            run) runs "docker $id 30" run img ;;
            *) runs "$verb $id img" ;;
        esac
        grep -q -- "^run .*$want " "$tmp/calls" ||
            fail "$verb: wanted $want with \"$(cat "$limits_file" 2>/dev/null)\": $(grep '^run' "$tmp/calls")"
    done
}
# A file that is not valid stops the jobs, and nothing else.
bad_limits() { # TEXT
    local verb
    : >"$tmp/calls"
    says "taskcrane-shell: $1" "put $id img"
    says "taskcrane-shell: $1" "exec $id img"
    says "taskcrane-shell: $1" "docker $id 30" run img
    says "taskcrane-shell: $1" "docker $id 30" build .
    [ ! -s "$tmp/calls" ] || fail "a job with bad limits used docker: $(cat "$tmp/calls")"
    for verb in ps images; do
        run_verb "docker $id 30" "$verb"
        [ "$rc" -eq 0 ] || fail "$verb with bad limits (rc $rc): $out"
    done
    runs "docker $id 30" logs mine
}
bad_line() { # LINE
    limits "$1"
    bad_limits "bad line in $limits_file: $1"
}

# nproc says 2, then 8.
gives 4g 2 512
printf '#!/bin/sh\necho 8\n' >"$tmp/sys/nproc"
gives 4g 4 512
: >"$limits_file"
gives 4g 4 512
limits '# memory=1g' '' '#cpus=1' '   '
gives 4g 4 512
limits memory=1536m
gives 1536m 4 512
limits memory=6m
gives 6m 4 512
limits memory=16GiB
gives 16GiB 4 512
limits cpus=1.5
gives 4g 1.5 512
limits cpus=0.01
gives 4g 0.01 512
limits cpus=6
gives 4g 6 512
limits cpus=64
gives 4g 8 512
limits cpus=8.5
gives 4g 8 512
limits pids=4194304
gives 4g 4 4194304
# Docker doubles it for the swap, in 63 bits.
limits memory=4095p
gives 4095p 4 512
# Docker refuses more than 9 decimals.
limits cpus=1.12345678999
gives 4g 1.123456789 512
limits cpus=.50000000001
gives 4g .500000000 512
limits cpus=1.123456789
gives 4g 1.123456789 512
# As an editor on Windows leaves it, with spaces at the end, without the last newline.
printf 'memory=1g\r\n\r\n# x\r\ncpus=2 \t\r\npids=99' >"$limits_file"
gives 1g 2 99
printf 'pids=99\r' >"$limits_file"
gives 4g 4 99
printf 'pids=99\nmemory=9x' >"$limits_file"
bad_limits "bad line in $limits_file: memory=9x"

for line in memory memory= =1g =  'memory =1g' 'memory= 1g' ' memory=1g' ' # x' Memory=1g swap=1g \
    build_memory= build_memory=0 build_memory=511m build_memory=536870911 build_memory=8192p build_memory=x \
    build_memory=infinity build_cpus= build_cpus=0 build_cpus=0.009 build_cpus=-1 build_cpus=x build_cpus=50% \
    memory=5m memory=5.9m memory=6291455 memory=0 memory=-1 memory=1e9 memory=x memory=4096p memory=8191p 'memory=1g # x' \
    cpus=0 cpus=0.0 cpus=0.000009 cpus=0.009 cpus=. cpus=-1 cpus=1e1 cpus=x cpus=1,5 'cpus=1 --privileged' \
    pids=0 pids=-1 pids=1.5 pids=012 pids=4194305 pids=9999999 pids=10000000 \
    max_seconds=0 max_seconds=-1 max_seconds=1.5 max_seconds=060 max_seconds=1000000 max_seconds=5m '*' "\$(touch x)"; do
    bad_line "$line"
done
limits pids=5 memory=1g pids=6
bad_limits "bad line in $limits_file: pids=6"
limits pids=5 pids=5
bad_limits "bad line in $limits_file: pids=5"
run_verb "status"
[[ $rc -eq 0 && $out == *version=8* ]] || fail "status with bad limits (rc $rc): $out"
run_verb begin
[ "$rc" -eq 0 ] || fail "begin with bad limits (rc $rc): $out"
new=$out
HOME=$tmp SSH_ORIGINAL_COMMAND="get $new" bash "$shell" </dev/null 2>&1 | tar -t >/dev/null ||
    fail "get with bad limits"
run_verb "end $new"
[ "$rc" -eq 0 ] || fail "end with bad limits (rc $rc): $out"
run_verb "cache-clear all"
[ "$rc" -eq 0 ] || fail "cache-clear with bad limits (rc $rc): $out"

# There, but not to be read: never the defaults.
limits memory=1g
chmod 000 "$limits_file"
# Root can read it all the same, unless it has no capabilities.
[ -r "$limits_file" ] || bad_limits "cannot read $limits_file"
chmod 644 "$limits_file"
chmod 000 "$tmp/etc"
[ -x "$tmp/etc" ] || bad_limits "cannot read $limits_file"
chmod 755 "$tmp/etc"
rm "$limits_file"
mkdir "$limits_file"
bad_limits "cannot read $limits_file"
rmdir "$limits_file"
ln -s missing "$limits_file"
bad_limits "cannot read $limits_file"
rm "$limits_file"
# A link to a file is as good as the file.
echo pids=7 >"$tmp/etc/real"
ln -s real "$limits_file"
gives 4g 4 7
rm "$limits_file"

# A client may ask for less than the owner's value, not for more.
limits memory=1g cpus=1.5
for value in 1g 1024m 512m; do check allow run --memory "$value" img; done
for value in 1.1g 1025m 1073741825 4g; do check deny run --memory "$value" img; done
says 'at most 1g' "docker $id 30" run --memory 2g img
for value in 1.5 1; do check allow run --cpus "$value" img; done
says 'at most 1.5' "docker $id 30" run --cpus 1.6 img
limits memory=8g cpus=64
check allow run --memory 8g --cpus 8 img
says 'at most 8g' "docker $id 30" run --memory 8193m img
says 'at most 8' "docker $id 30" run --cpus 9 img

# max_seconds only lowers, for each of the verbs that have a limit.
limits max_seconds=5
start m1 "exec $id img 30"
start m2 "exec $id img"
start m3 "put $id img"
for name in m1 m2 m3; do appears "$tmp/started.$name"; done
sleep 6
for name in m1 m2 m3; do
    [ -e "$tmp/rc.$name" ] || sleep 3
    finish "$name"
    [[ $rc -eq 124 && $out == *'exceeded 5s'* && $out != *RAN* ]] || fail "$name: not stopped by max_seconds (rc $rc): $out"
done
start m4 "docker $id 7200" run img
appears "$tmp/started.m4"
sleep 7
finish m4
[[ $rc -eq 124 && $out == *'exceeded 5s'* && $out != *RAN* ]] || fail "m4: not stopped by max_seconds (rc $rc): $out"
# What docker's timeout gets says how long a call may take.
cat >"$tmp/sys/timeout" <<'STUB'
#!/bin/bash
[[ $* != *'/docker run '* ]] || echo "$3" >"$HOME/timeout"
exec /usr/bin/timeout "$@"
STUB
chmod +x "$tmp/sys/timeout"
allows() { # MAX SECONDS VERB-LINE [ARGS...]: with max_seconds=MAX it gets SECONDS
    local got
    limits "max_seconds=$1"
    [ -n "$1" ] || rm "$limits_file"
    runs "${@:3}"
    got=$(cat "$tmp/timeout")
    # Up to 2 s go to what comes before.
    [[ $got -le $2 && $got -ge $(($2 - 2)) ]] || fail "max_seconds=$1: $3 got ${got}s, want $2"
}
for max in '' 7200 999999; do
    allows "$max" 600 "exec $id img"
    allows "$max" 7200 "exec $id img 9999"
    allows "$max" 7200 "put $id img"
    allows "$max" 600 "put $id img 600"
    allows "$max" 7200 "put $id img 9999"
    allows "$max" 7200 "docker $id 7200" run img
done
allows 300 300 "exec $id img"
allows 300 60 "exec $id img 60"
allows 1000 600 "exec $id img"
allows 1000 1000 "exec $id img 7200"
allows 300 300 "put $id img"
allows 300 300 "put $id img 7200"
allows 300 60 "put $id img 60"
allows 300 300 "put $id img x"
allows 300 300 "docker $id" run img
rm "$tmp/sys/timeout" "$limits_file"
printf '#!/bin/sh\necho 2\n' >"$tmp/sys/nproc"

# --- Out of memory ------------------------------------------------------------

# Containers run without --rm, so that docker can be asked why one ended; put, which
# does not ask, keeps it. Each is then removed with its anonymous volumes.
cid=$(printf 'c%.0s' {1..64})
# Where the first such call is, from the job itself on.
at() { sed -n '/^\(run\|build\) /,$p' "$tmp/calls" | grep -n -- "$1" | head -n 1 | cut -d: -f1 || true; }
# The container is asked about first and removed after that, and no file is left.
oom_said() { # STATUS LIMIT VERB-LINE [ARGS...]
    local asked removed
    : >"$tmp/calls"
    JOB_FAILS=$1 OOM=true run_verb "${@:3}"
    [[ $rc -eq $1 && $out == "taskcrane-shell: the job ran out of memory (limit $2)" ]] ||
        fail "$3 ${*:4}: wanted status $1 and the limit $2 (rc $rc): $out"
    asked=$(at '^inspect -f {{.State.OOMKilled}} ') removed=$(at "$removal")
    [[ -n $asked && -n $removed && $asked -lt $removed ]] || fail "$3: wrong order: $(cat "$tmp/calls")"
    [ ! -e "$tmp/work/$id.cid" ] || fail "$3 left its container ID file"
}
not_said() { # STATUS VERB-LINE [ARGS...]
    : >"$tmp/calls"
    run_verb "${@:2}"
    [[ $rc -eq $1 && $out != *memory* ]] || fail "$2 ${*:3}: wanted status $1 and no word on memory (rc $rc): $out"
    [ -n "$(at "$removal")" ] || fail "$2 left its container: $(cat "$tmp/calls")"
}
asks_not() { [ -z "$(at '^inspect')" ] || fail "asked about a job that $1: $(cat "$tmp/calls")"; }
echo "$cid" >"$tmp/running" # what docker run's clean-up finds
for line in "exec $id img" "docker $id 30"; do
    words=() removal='^rm -f -v tc-'
    [[ $line == exec* ]] || { words=(run img) removal="^rm -f -v $cid"; }
    oom_said 137 4g "$line" "${words[@]}"
    oom_said 1 4g "$line" "${words[@]}"
    JOB_FAILS=137 not_said 137 "$line" "${words[@]}"
    JOB_FAILS=3 OOM=true INSPECT_FAILS=1 not_said 3 "$line" "${words[@]}"
    JOB_FAILS=3 OOM='<no value>' not_said 3 "$line" "${words[@]}"
    begun=$SECONDS
    JOB_FAILS=3 OOM=true HANG='inspect -f' not_said 3 "$line" "${words[@]}"
    [ $((SECONDS - begun)) -lt 5 ] || fail "$line: a slow answer held it up for $((SECONDS - begun))s"
    OOM=true not_said 0 "$line" "${words[@]}"
    asks_not "went well"
    # The limit in time comes first. Its call has the shortest one, 1 s.
    HOLD=slow OOM=true not_said 124 "${line/%30/1}$([[ $line != exec* ]] || echo ' 1')" "${words[@]}"
    [[ $out == *'exceeded 1s'* ]] || fail "$line: does not say that time ran out: $out"
    asks_not "ran out of time"
    # Nobody listens any more (ssh is gone): the message fails, the removal does not.
    : >"$tmp/calls"
    { printf '%s\0' "${words[@]}" | JOB_FAILS=137 OOM=true HOME=$tmp \
        SSH_ORIGINAL_COMMAND=$line bash "$shell" 2>&1; } | : || true
    [[ -n $(at '^inspect') && -n $(at "$removal") ]] || fail "$line: left its container when ssh went: $(cat "$tmp/calls")"
done
grep -q "^inspect .* $cid\$" "$tmp/calls" || fail "run did not ask about its own container"
# The limit is the one the container had: the owner's, or less if the client asked for it.
limits memory=1g
removal='^rm -f -v tc-' oom_said 137 1g "exec $id img"
removal="^rm -f -v $cid"
oom_said 137 1g "docker $id 30" run img
oom_said 137 512m "docker $id 30" run -m 1g --memory=512m img
rm "$limits_file"
# A file of a call that was killed is in nobody's way. An ID that is none is not used.
echo old >"$tmp/work/$id.cid"
oom_said 137 4g "docker $id 30" run img
for bad in '' x "$cid$cid" "--help"; do
    CID=$bad JOB_FAILS=137 OOM=true not_said 137 "docker $id 30" run img
    asks_not "has no ID"
done
# --rm is only left out: what follows it still counts, and other forms stay refused.
: >"$tmp/calls"
runs "docker $id 30" run -d --rm --name n -e --rm img --rm
called "run --label taskcrane-session=$id --cidfile $tmp/work/$id.cid --security-opt no-new-privileges --memory 4g --cpus 2 --pids-limit 512 --network tc-$id --pull never -d --name n -e --rm id-of-img --rm"
[ -n "$(at "$removal")" ] || fail "run -d left its container"
for bad in --rm=true --rm=false; do check deny run "$bad" img; done
: >"$tmp/calls"
runs "exec $id img"
if grep '^run .*--rm' "$tmp/calls"; then fail "exec still has --rm"; fi
: >"$tmp/calls"
JOB_FAILS=137 OOM=true removal='^rm -f -v tc-' not_said 137 "put $id img"
grep -q '^run --rm -i ' "$tmp/calls" || fail "put lost its --rm: $(cat "$tmp/calls")"
: >"$tmp/running"
: >"$tmp/calls"
JOB_FAILS=137 OOM=true run_verb "docker $id 30" build .
[[ $rc -eq 137 && $out != *memory* ]] || fail "a failed build (rc $rc): $out"
asks_not "is a build"
# What an abnormal end left goes before the next run, or its --name would still be taken.
echo "$cid" >"$tmp/running"
: >"$tmp/calls"
runs "docker $id 30" run --name n img
sed '/^run /,$d' "$tmp/calls" | grep -qxF "rm -f -v $cid" ||
    fail "run started beside a leftover container: $(cat "$tmp/calls")"
: >"$tmp/running"
# With a dependency cache: asked before the clean-up of the cache removes the container.
echo 0123456789abcdef0123456789abcdef >"$tmp/work/$id.cache"
removal='^rm -f -v tc-' oom_said 137 4g "exec $id img"
[ "$(grep -c '^rm -f -v tc-' "$tmp/calls")" -eq 2 ] || fail "wrong removals with a cache: $(cat "$tmp/calls")"
rm "$tmp/work/$id.cache"
rm -r "$tmp/cache"
# end removes what a killed call left, with its volumes, and its file.
mkdir "$tmp/work/eeeeeeeeeeeeeeee"
: >"$tmp/work/eeeeeeeeeeeeeeee.cid"
echo "$cid" >"$tmp/running"
: >"$tmp/calls"
run_verb "end eeeeeeeeeeeeeeee"
[ "$rc" -eq 0 ] || fail "end failed (rc $rc): $out"
called "rm -f -v $cid"
[ ! -e "$tmp/work/eeeeeeeeeeeeeeee.cid" ] || fail "end left the container ID file"
: >"$tmp/running"

# --- The cap for builds --------------------------------------------------------

set_property="systemctl --user set-property --runtime app.slice"
reload="systemctl --user daemon-reload"
built() { # a build runs, after all that was asked of systemd
    : >"$tmp/calls"
    runs "docker $id 30" build .
    [ "$(grep -E '^(systemctl|build) ' "$tmp/calls" | tail -n 1 | cut -d' ' -f1)" = build ] ||
        fail "set the cap after the build: $(cat "$tmp/calls")"
}
changes() { grep '^systemctl ' "$tmp/calls" | grep -v '^systemctl --user show ' || true; }
cap() { # ARGS...: a build sets exactly this and then runs; without ARGS nothing is set
    built
    [ "$(changes)" = "${*:+$set_property $*}" ] ||
        fail "build with \"$(cat "$limits_file" 2>/dev/null)\": wanted \"$*\": $(cat "$tmp/calls")"
}
# What an earlier build set is taken away: its files, not the owner's limit.
uncap() { # NAMES [ARGS...]: a build removes the files of NAMES, and then sets ARGS
    local name
    built
    [ "$(changes)" = "$reload${2:+$'\n'$set_property ${*:2}}" ] ||
        fail "build with \"$(cat "$limits_file" 2>/dev/null)\": wanted \"$*\": $(cat "$tmp/calls")"
    for name in $1; do
        [ ! -e "$tmp/control/50-$name.conf" ] || fail "left the limit $name"
    done
}
kernel_has() { # FILE WANT
    [ "$(cat "$tmp/cgroup/$1")" = "$2" ] || fail "$1 is \"$(cat "$tmp/cgroup/$1")\", want \"$2\""
}
# Nothing is asked of systemd while neither key was ever set.
cap
limits memory=1g cpus=1
cap
[ ! -s "$tmp/build-cap" ] || fail "noted a cap that was not set"
limits build_memory=4g
cap MemoryMax=4294967296 MemorySwapMax=0
[ "$(cat "$tmp/manager")" = "/run/user/$(id -u) unix:path=/run/user/$(id -u)/bus" ] ||
    fail "systemctl cannot reach the user manager: $(cat "$tmp/manager")"
for pair in 512m=536870912 .5g=536870912 1.5GiB=1610612736 536870912b=536870912 1T=1099511627776; do
    limits "build_memory=${pair%=*}"
    cap "MemoryMax=${pair#*=}" MemorySwapMax=0
done
# A key that is gone is reset, once; the other one stays.
limits build_memory=1g build_cpus=1.5
cap MemoryMax=1073741824 MemorySwapMax=0 CPUQuota=150%
limits build_cpus=0.29
uncap "MemoryMax MemorySwapMax" CPUQuota=29%
kernel_has memory.max max
cap CPUQuota=29%
limits build_memory=1g
uncap CPUQuota MemoryMax=1073741824 MemorySwapMax=0
kernel_has cpu.max 'max 100000'
rm "$limits_file"
uncap "MemoryMax MemorySwapMax"
cap
# The owner's own limits for app.slice count again, and nothing of theirs is removed. They
# may be the same as the one that goes.
for own in 3221225472 1073741824; do
    limits build_memory=1g build_cpus=1.5
    cap MemoryMax=1073741824 MemorySwapMax=0 CPUQuota=150%
    printf '[Slice]\nMemoryMax=%s\n' "$own" >"$tmp/owner/50-MemoryMax.conf"
    printf '[Slice]\nCPUQuota=%s\n' 150% >"$tmp/owner/50-CPUQuota.conf"
    echo mine >"$tmp/control/50-CPUWeight.conf"
    echo mine >"$tmp/control/owner.conf"
    rm "$limits_file"
    SHOWN='1.500000s' uncap "MemoryMax MemorySwapMax CPUQuota"
    kernel_has memory.max "$own"
    kernel_has memory.swap.max max
    kernel_has cpu.max '150000 100000'
    [ "$(cat "$tmp/control/50-CPUWeight.conf" "$tmp/control/owner.conf" | sort -u)" = mine ] ||
        fail "removed a file that is not Taskcrane's"
    [ "$(find "$tmp/owner" -type f | wc -l)" -eq 2 ] || fail "removed a file of the owner"
    cap
    rm "$tmp"/owner/* "$tmp/control/50-CPUWeight.conf" "$tmp/control/owner.conf"
done
# 100 CPUs, as systemd shows that.
printf '[Slice]\nCPUQuota=10000%%\n' >"$tmp/owner/50-CPUQuota.conf"
limits build_cpus=1
cap CPUQuota=100%
rm "$limits_file"
SHOWN='1min 40s' uncap CPUQuota
kernel_has cpu.max '10000000 100000'
rm "$tmp"/owner/*
# A limit that the kernel keeps is reported, and looked at again by the next build.
still() { # KEY=VALUE FILE
    limits "$1"
    built
    rm "$limits_file"
    : >"$tmp/calls"
    for _ in 1 2; do
        IGNORED=$2 says "cannot set the limits for builds: the removed ${1%=*} is still in effect" \
            "docker $id 30" build .
    done
    if grep '^build ' "$tmp/calls"; then fail "a build ran with the removed $1"; fi
    built
    cap
}
still build_memory=1g memory.max
still build_memory=1g memory.swap.max
still build_cpus=1 cpu.max
# Never more than the machine has, which is 2 here.
limits build_cpus=64
cap CPUQuota=200%
limits build_cpus=0.01
cap CPUQuota=1%
limits build_cpus=1.2999999999
cap CPUQuota=130%
# The owner may have another period.
PERIOD=33333 cap CPUQuota=130%
# The other verbs do not touch it, nor does a build that is refused.
: >"$tmp/calls"
runs "docker $id 30" run img
runs "exec $id img"
runs "put $id img"
check deny build /etc
if grep '^systemctl' "$tmp/calls"; then fail "set the cap for builds without a build"; fi
# Without the cap there is no build, and what may be half set is reset later.
limits build_memory=1g
: >"$tmp/calls"
SYSTEMCTL_FAILS=1 says 'cannot set the limits for builds' "docker $id 30" build .
begun=$SECONDS
SYSTEMCTL_HANGS=1 SYSTEMCTL_HANGS_ON=set-property says 'cannot set the limits for builds' "docker $id 30" build .
[ $((SECONDS - begun)) -lt 10 ] || fail "waited $((SECONDS - begun))s for systemctl"
rm "$limits_file"
SYSTEMCTL_FAILS=1 says 'cannot set the limits for builds' "docker $id 30" build .
if grep '^build ' "$tmp/calls"; then fail "a build ran without its cap"; fi
uncap "MemoryMax MemorySwapMax CPUQuota"
cap
# Nor is there one without the folder /run/user/UID, for which worker has to linger.
sed "s#^BUILD_CAP_FILE=.*#BUILD_CAP_FILE=$tmp/no-such-folder/build-cap#" "$shell" >"$tmp/shell-norun"
limits build_memory=1g
: >"$tmp/calls"
shell=$tmp/shell-norun says 'cannot set the limits for builds' "docker $id 30" build .
if grep '^build ' "$tmp/calls"; then fail "a build ran without a folder for its cap"; fi
rm "$limits_file"
shell=$tmp/shell-norun runs "docker $id 30" build .
# systemd also says yes when it cannot limit anything: the kernel has the last word.
uncapped() { # KEY=VALUE FILE [WRONG...]: also with what an older limit left there
    limits "$1"
    for now in "${@:3}" 'max 100000' ''; do
        rm -f "$tmp/cgroup/$2"
        [ -z "$now" ] || echo "$now" >"$tmp/cgroup/$2"
        : >"$tmp/calls"
        begun=$SECONDS
        IGNORED=$2 says 'cannot set the limits for builds' "docker $id 30" build .
        [ $((SECONDS - begun)) -lt 6 ] || fail "$1: waited $((SECONDS - begun))s for the cap"
        if grep '^build ' "$tmp/calls"; then fail "a build ran with $1 and \"$now\" in $2"; fi
    done
}
uncapped build_memory=1g memory.max 1073741823 2147483648
uncapped build_cpus=1 cpu.max '150000 100000' '100000 50000' '100000 x'
# The page that is not full does not count, nor does swap where the kernel does not limit it.
limits build_memory=536870913b
uncap CPUQuota MemoryMax=536870913 MemorySwapMax=0
kernel_has memory.max 536870912
echo 4096 >"$tmp/cgroup/memory.swap.max"
: >"$tmp/calls"
IGNORED=memory.swap.max says 'build_memory has no effect' "docker $id 30" build .
rm "$tmp/cgroup/memory.swap.max"
NO_SWAP_FILE=1 cap MemoryMax=536870913 MemorySwapMax=0
# It may take a moment.
limits build_memory=1g build_cpus=1
echo max >"$tmp/cgroup/memory.max"
echo 'max 100000' >"$tmp/cgroup/cpu.max"
APPLY_LATE=0.7 cap MemoryMax=1073741824 MemorySwapMax=0 CPUQuota=100%
rm "$limits_file"
uncap "MemoryMax MemorySwapMax CPUQuota"
# A build that waited for another one to set the cap goes by the file as it is then,
# so it does not undo a limit that is newer than its own look at the file.
limits build_memory=1g
cap MemoryMax=1073741824 MemorySwapMax=0
rm "$limits_file"
: >"$tmp/calls"
flock -x "$tmp/build-cap" sleep 4 &
holder=$!
sleep 1
start cap1 "docker $id 30" build .
sleep 1.5
if grep '^systemctl' "$tmp/calls"; then fail "did not wait for the other build's cap"; fi
limits build_memory=2g
wait "$holder"
finish cap1
[[ $rc -eq 0 && $out == *RAN* ]] || fail "cap1 did not run after the wait (rc $rc): $out"
called "$set_property MemoryMax=2147483648 MemorySwapMax=0"
if grep -F "$reload" "$tmp/calls"; then fail "a build undid a newer cap"; fi
# What hangs on the way to the cap does not outlast the call.
cut_short() { # TEXT: a build with 2 s ends at its limit, with 124
    begun=$SECONDS
    run_verb "docker $id 2" build .
    [[ $rc -eq 124 && $out == *"$1: the time limit passed" ]] || fail "wanted 124 and \"$1\" (rc $rc): $out"
    [ $((SECONDS - begun)) -le 4 ] || fail "a build with 2 s took $((SECONDS - begun))s"
}
flock -x "$tmp/build-cap" sleep 4 &
holder=$!
sleep 0.5
cut_short 'another build is still setting the limits for builds'
wait "$holder"
SYSTEMCTL_HANGS=1 SYSTEMCTL_HANGS_ON=set-property cut_short 'cannot set the limits for builds'
# Builds of two sessions run side by side: the wait is only for the setting.
mkdir -p "$tmp/work/$other"
: >"$tmp/work/$other/Dockerfile"
start cap2 "docker $id 30" build .
appears "$tmp/started.cap2"
begun=$SECONDS
runs "docker $other 30" build .
[ $((SECONDS - begun)) -lt 4 ] || fail "a build waited for another session's"
finish cap2
run_verb "end $other"

# A failed build says so when the count of killed processes rose meanwhile.
counted() { printf 'low 0\nhigh 0\nmax 9\noom 7\noom_kill %s\noom_group_kill 0\n' "$1"; }
limits build_memory=1.5g
counted 2 >"$tmp/cgroup/memory.events"
EVENTS=$(counted 3) BUILD_FAILS=137 run_verb "docker $id 30" build .
[[ $rc -eq 137 && $out == "taskcrane-shell: a build ran out of memory (the limit of 1.5g is shared by all builds, so it may not be this one)" ]] ||
    fail "a build out of memory (rc $rc): $out"
# Docker can restart after that, so the call waits until it has answered three times in a
# row: an answer before it goes does not count. The status and the message stay.
pings() { grep -cx 'ps -q' "$tmp/calls" || true; }
oom_build() { # SECONDS PINGS: a build out of memory, and how docker then answers
    # shellcheck disable=SC2086
    printf '%s\n' $2 >"$tmp/pings"
    : >"$tmp/calls"
    counted 2 >"$tmp/cgroup/memory.events"
    begun=$SECONDS
    EVENTS=$(counted 3) BUILD_FAILS=137 run_verb "docker $id $1" build .
    took=$((SECONDS - begun))
    [[ $rc -eq 137 && $out == "taskcrane-shell: a build ran out of memory (the limit of 1.5g is shared by all builds, so it may not be this one)"* ]] ||
        fail "a build out of memory, docker $2 (rc $rc): $out"
}
back() { # PINGS COUNT: docker was asked so often, and nothing more is said
    oom_build 30 "$1"
    [ "$(pings)" -eq "$2" ] || fail "docker $1: asked $(pings) times, want $2"
    [[ $out != *restarting* ]] || fail "docker $1: said that it is not back: $out"
}
# With more time than the other tests have, so that a slow machine does not end the wait.
sed 's/^DOCKER_SECONDS=.*/DOCKER_SECONDS=20/' "$shell" >"$tmp/patient"
shell=$tmp/patient back "up up up" 3
shell=$tmp/patient back "down down up up up" 5
shell=$tmp/patient back "up down up up up" 5
shell=$tmp/patient back "up up down up up up" 6
# Docker that stays away: the wait has an end, that of the call if it is sooner.
gone() { # SECONDS PINGS MOST
    PINGS_STAY=1 oom_build "$1" "$2"
    [[ $out == *$'\n'"taskcrane-shell: Docker may still be restarting"* ]] || fail "docker $2: not said: $out"
    [ "$took" -le "$3" ] || fail "docker $2, limit $1: waited ${took}s, want at most $3"
}
gone 30 down 9
[ "$(pings)" -ge 3 ] || fail "gave docker up after $(pings) tries"
gone 30 hang 9
gone 2 down 4
: >"$tmp/pings"
silent() { # STATUS: the build ends with it, no word on memory and no wait for docker
    : >"$tmp/calls"
    run_verb "docker $id 30" build .
    [ "$(pings)" -eq 0 ] || fail "waited for docker after a build with status $1"
    [[ $rc -eq $1 && $out != *memory* ]] || fail "wanted status $1 and no word on memory (rc $rc): $out"
}
counted 3 >"$tmp/cgroup/memory.events"
EVENTS=$(counted 3) BUILD_FAILS=1 silent 1
EVENTS=$(counted 4) silent 0
EVENTS=$(counted x) BUILD_FAILS=1 silent 1
EVENTS=$(counted 5) BUILD_FAILS=1 silent 1 # not known what it was before
rm "$tmp/cgroup/memory.events"
BUILD_FAILS=1 silent 1
limits build_cpus=1
counted 3 >"$tmp/cgroup/memory.events"
EVENTS=$(counted 4) BUILD_FAILS=1 silent 1
rm "$limits_file" "$tmp/cgroup/memory.events"
uncap CPUQuota

# --- The session lock ---------------------------------------------------------

lock=$tmp/work/$id.lock
waits() { # NAME: it has not reached docker, a second after it was started
    sleep 1
    [ ! -e "$tmp/started.$1" ] || fail "$1 did not wait"
}

# One docker call at a time, and no exec or put beside it.
start d1 "docker $id 30" run img
appears "$tmp/started.d1"
start d2 "docker $id 30" run img
start e1 "exec $id img 30"
start p1 "put $id img"
waits d2
waits e1
waits p1
# The wait ends with the job's own limit, and does not touch the other call.
: >"$tmp/calls"
begun=$SECONDS
run_verb "exec $id img 1"
[[ $rc -eq 124 && $out == *'waited 1s for another call'* && $out != *RAN* ]] || fail "exec: no end to the wait (rc $rc): $out"
run_verb "docker $id 1" run img
[[ $rc -eq 124 && $out == *'waited 1s for another call'* && $out != *RAN* ]] || fail "docker: no end to the wait (rc $rc): $out"
[ $((SECONDS - begun)) -lt 10 ] || fail "the wait was longer than the job's limit"
[ ! -s "$tmp/calls" ] || fail "a call that got no lock used docker: $(cat "$tmp/calls")"
for name in d2 e1 p1; do : >"$tmp/release.$name"; done
finish d1
[[ $rc -eq 0 && $out == *RAN* ]] || fail "d1 failed (rc $rc): $out"
for name in d2 e1 p1; do
    finish "$name"
    [[ $rc -eq 0 && $out == *RAN* ]] || fail "$name did not run after the wait (rc $rc): $out"
done

# exec and put calls overlap; a docker call waits for the last of them.
start e2 "exec $id img 30"
start e3 "exec $id img 30"
start p2 "put $id img"
for name in e2 e3 p2; do appears "$tmp/started.$name"; done
start d3 "docker $id 30" run img
finish e2
finish e3
waits d3
finish p2
finish d3
[[ $rc -eq 0 && $out == *RAN* ]] || fail "d3 did not run after the wait (rc $rc): $out"

# Another session is not held up.
mkdir -p "$tmp/work/$other"
start d4 "docker $id 30" run img
appears "$tmp/started.d4"
runs "exec $other img 5"
finish d4

# ps, images and logs only look: they do not wait for a run, and leave its
# container and the session's files alone.
mkdir -p "$tmp/work/$other"
echo "$other" >"$tmp/ctr/others"
start d8 "docker $other 30" run img
appears "$tmp/started.d8"
rm "$tmp/work/$other.images"
: >"$tmp/calls"
begun=$SECONDS
runs "docker $other 5" logs others
for sub in ps images; do
    run_verb "docker $other 5" "$sub"
    [ "$rc" -eq 0 ] || fail "$sub during a run (rc $rc): $out"
done
[ $((SECONDS - begun)) -lt 4 ] || fail "logs, ps or images waited for the run"
if grep -E '^(rm|ps -aq)' "$tmp/calls"; then fail "logs, ps or images cleaned up"; fi
[ ! -e "$tmp/work/$other.images" ] || fail "logs, ps or images wrote the image list"
finish d8
[[ $rc -eq 0 && $out == *RAN* ]] || fail "d8 failed (rc $rc): $out"
rm "$tmp/work/$other.lock"
runs "docker $other 5" logs others
[ ! -e "$tmp/work/$other.lock" ] || fail "logs made a lock file"

# What a job changes while a build waits is seen by the build's checks.
start e4 "exec $id img 30"
appears "$tmp/started.e4"
start b1 "docker $id 30" build swapped
mkdir "$tmp/work/$id/swapped"
sleep 1
rmdir "$tmp/work/$id/swapped"
ln -s "$tmp/outside" "$tmp/work/$id/swapped"
: >"$tmp/release.b1"
finish e4
finish b1
[[ $rc -eq 2 && $out == *'build path swapped is not allowed'* ]] || fail "a build took a swapped path (rc $rc): $out"

# The wait counts against the job's limit.
start d5 "docker $id 30" run img
appears "$tmp/started.d5"
start e5 "exec $id img 4"
sleep 2
begun=$SECONDS
finish d5
appears "$tmp/rc.e5"
[[ $(cat "$tmp/rc.e5") -eq 124 && $(cat "$tmp/out.e5") == *'exceeded 4s'* ]] || fail "e5: $(cat "$tmp/out.e5")"
[ $((SECONDS - begun)) -lt 4 ] || fail "waiting added to the job's limit"

# A container left by a call that was killed.
echo 0a1b2c >"$tmp/running"
says 'still running' "docker $id 30" build .
runs "docker $id 30" run img
: >"$tmp/running"
runs "docker $id 30" build .

# end does not wait, and a call that was waiting does not start afterwards.
[ -e "$lock" ] || fail "no lock file at $lock"
start d6 "docker $other 30" run img
appears "$tmp/started.d6"
start e6 "exec $other img 30"
waits e6
begun=$SECONDS
run_verb "end $other"
[ "$rc" -eq 0 ] || fail "end failed (rc $rc): $out"
[ $((SECONDS - begun)) -lt 5 ] || fail "end waited for the lock"
[ ! -e "$tmp/work/$other" ] || fail "end left the workdir"
: >"$tmp/release.e6"
finish d6
finish e6
[[ $rc -eq 2 && $out == *'no such session'* && $out != *RAN* ]] || fail "e6 ran after end (rc $rc): $out"
[ ! -e "$tmp/work/$other.lock" ] || fail "end or a waiting call left the lock file"

# The workdir goes first, so nothing starts in a session while end cleans up.
mkdir "$tmp/work/$other"
HOLD_ON='ps' start n1 "end $other"
appears "$tmp/started.n1"
says 'no such session' "exec $other img 5"
says 'no such session' "docker $other 5" run img
finish n1
[ "$rc" -eq 0 ] || fail "end failed (rc $rc): $out"
[ -z "$(find "$tmp/work" -name "$other*")" ] || fail "end left: $(find "$tmp/work" -name "$other*")"

# What a failed end left under the new name goes with the next one.
mkdir "$tmp/work/$other"
run_verb "docker $other 5" run img # makes the lock and image files
run_verb "end $other"
mkdir "$tmp/work/$other.ending"
: >"$tmp/work/$other.iid" # from a build that was killed
: >"$tmp/work/$other.names"
run_verb "end $other"
[ "$rc" -eq 0 ] || fail "second end failed (rc $rc): $out"
[ -z "$(find "$tmp/work" -name "$other*")" ] || fail "second end left: $(find "$tmp/work" -name "$other*")"

# A session that ends while an exec pulls its image.
mkdir "$tmp/work/$other"
HOLD_ON='pull' start e7 "exec $other img 30"
appears "$tmp/started.e7"
run_verb "end $other"
finish e7
[[ $rc -eq 2 && $out == *'no such session'* && $out != *RAN* ]] || fail "e7 ran after end (rc $rc): $out"

# end removes what came in since the session's first docker call, but not what
# another session built meanwhile.
mkdir "$tmp/work/$other"
echo 'sha256:old old:latest' >"$tmp/all"
runs "docker $id 30" run img
runs "docker $other 30" run img
printf 'sha256:old old:latest\nsha256:new new:latest\nsha256:app app:latest\n' >"$tmp/all"
echo sha256:app >"$tmp/labelled"
: >"$tmp/calls"
printf 'sha256:old\n' >"$tmp/work/$other.images"
run_verb "end $other"
[ "$rc" -eq 0 ] || fail "end failed (rc $rc): $out"
[ "$(grep '^rmi' "$tmp/calls")" = 'rmi new:latest' ] || fail "end removed: $(grep '^rmi' "$tmp/calls")"
# Not knowing whose they are, it removes none.
mkdir "$tmp/work/$other"
echo sha256:old >"$tmp/work/$other.images"
: >"$tmp/calls"
HANG='images -a -q --no-trunc --filter label=taskcrane-session' run_verb "end $other"
[ "$rc" -ne 0 ] || fail "end passed without the list of labelled images"
if grep '^rmi' "$tmp/calls"; then fail "end removed images it knew nothing about"; fi
run_verb "end $other"

# A build without a tag leaves an image that only `images -a` shows. One that
# was there before the session stays; the session's own go, and another
# session's stays.
mkdir "$tmp/work/$other"
echo 'sha256:before <none>:<none>' >"$tmp/all"
: >"$tmp/labelled"
runs "docker $other 30" run img
printf 'sha256:%s <none>:<none>\n' before base theirs mine >"$tmp/all"
echo sha256:theirs >"$tmp/labelled"
echo sha256:mine >"$tmp/own"
echo "$other" >"$tmp/img/sha256:mine" # or the stub's rmi fails
: >"$tmp/calls"
run_verb "end $other"
[ "$rc" -eq 0 ] || fail "end with untagged images failed (rc $rc): $out"
# The stub keeps listing "mine" after its removal, so it is asked for twice.
[ "$(grep '^rmi' "$tmp/calls")" = "$(printf 'rmi %s\n' '-f sha256:mine' sha256:base sha256:mine)" ] ||
    fail "end with untagged images removed: $(grep '^rmi' "$tmp/calls")"
: >"$tmp/all"
: >"$tmp/labelled"
: >"$tmp/own"

# --- Docker does not answer ---------------------------------------------------

# A call that holds the lock gives up, and does not take silence for a yes.
begun=$SECONDS
export HANG='image inspect'
says 'did not answer' "exec $id img 30"
says 'did not answer' "docker $id 30" run img
says 'did not answer' "docker $id 30" build -t new .
HANG='container inspect' says 'has no container' "docker $id 30" logs mine
HANG='ps -q' says 'did not answer' "docker $id 30" build .
mkdir "$tmp/work/$other"
HANG='images -a -q' says 'did not answer' "docker $other 30" run img
[ ! -e "$tmp/work/$other.images" ] || fail "an image list was written without an answer"
HANG='rm -f' runs "exec $id img 30"
HANG='ps -aq' runs "docker $id 30" run img
unset HANG
run_verb "end $other"
[ $((SECONDS - begun)) -lt 70 ] || fail "docker calls had no time limit"

# Near the end of a call's time there is less of it for each of these, and for the clean-up.
over() { # MOST TEXT VERB-LINE [ARGS...]: status 124, after at most MOST seconds
    begun=$SECONDS
    run_verb "${@:3}"
    [[ $rc -eq 124 && $out == *"$2"* && $out != *RAN* ]] || fail "$3 ${*:4}: wanted 124 and \"$2\" (rc $rc): $out"
    [ $((SECONDS - begun)) -le "$1" ] || fail "$3 ${*:4}: took $((SECONDS - begun))s, want at most $1"
}
late='docker did not answer: the time limit passed'
for line in "put $id img 2" "exec $id img 2"; do HANG='image inspect' over 4 "$late" "$line"; done
HANG='image inspect' over 4 "$late" "docker $id 2" run img
HANG='ps -q' over 4 "$late" "docker $id 2" build .
HANG='network ls' over 4 "$late" "exec $id img 2"
# The pull of a newer image leaves half of the time, that of a missing one ends the call.
begun=$SECONDS
HANG=pull runs "put $id img 6"
[ $((SECONDS - begun)) -le 5 ] || fail "put with 6 s waited $((SECONDS - begun))s for a pull"
HANG=pull over 4 'pulling absent:v1 took longer' "put $id absent:v1 2"
# An image that an ended session left, while another session changes names.
echo ffffffffffffffff >"$tmp/img/stale"
flock -x "$tmp/work/.names" sleep 4 &
holder=$!
sleep 0.5
over 4 'another session is still changing image names: the time limit passed' "put $id stale 2"
wait "$holder"
rm "$tmp/img/stale"
# A clean-up that hangs: the client waits 30 s after the limit, and here AFTER_SECONDS is 2.
sed 's/^AFTER_SECONDS=.*/AFTER_SECONDS=2/' "$shell" >"$tmp/shell3"
for line in "put $id img 2" "exec $id img 2"; do
    HOLD=late HANG='rm -f' shell=$tmp/shell3 over 6 'exceeded 2s' "$line"
done
# Nor does one that hangs after a slow list get the time that the list took.
sed 's/^AFTER_SECONDS=.*/AFTER_SECONDS=4/' "$shell" >"$tmp/shell6"
LATE=3 HOLD=late2 HANG='rm -f' shell=$tmp/shell6 over 7 'exceeded 2s' "docker $id 2" run img
called 'rm -f -v late-one'
rm "$tmp/late"
mkdir "$tmp/work/$other"
begun=$SECONDS
LATE=3 NET_ENDS=$other HANG='network rm' shell=$tmp/shell3 says 'no such session' "exec $other img 2"
[ $((SECONDS - begun)) -le 5 ] || fail "removing a network took $((SECONDS - begun))s, want at most 5"
called "network rm tc-$other"
rm "$tmp/late"
run_verb "end $other"

# Without a word from the client, put waits less than an older client does, and
# its container does not run for good.
sed -e 's/^PUT_WAIT_SECONDS=.*/PUT_WAIT_SECONDS=1/' -e 's/^PUT_SECONDS=.*/PUT_SECONDS=2/' "$shell" >"$tmp/shell2"
start d7 "docker $id 30" run img
appears "$tmp/started.d7"
shell=$tmp/shell2 run_verb "put $id img"
[[ $rc -eq 124 && $out == *'waited 1s for another call'* ]] || fail "put: no end to the wait (rc $rc): $out"
# With a word it waits no longer than that.
over 4 'waited 2s for another call' "put $id img 2"
finish d7
: >"$tmp/calls"
HOLD=p3 shell=$tmp/shell2 run_verb "put $id img"
[[ $rc -eq 124 && $out == *'put exceeded 2s'* && $out != *RAN* ]] || fail "put: not stopped (rc $rc): $out"
grep -q '^rm -f -v tc-' "$tmp/calls" || fail "put left its container"

# --- A network for each session ------------------------------------------------

net() { ls "$tmp/net"; }
no_nets() { rm -f "$tmp"/net/*; }
created="network create --label taskcrane-session=$id tc-$id"
made() { # 0|1 VERB-LINE [ARGS...]: it runs, and makes the network that often
    : >"$tmp/calls"
    runs "${@:2}"
    [ "$(grep -cxF -- "$created" "$tmp/calls")" -eq "$1" ] || fail "${*:2}: wanted $1 new networks: $(cat "$tmp/calls")"
}
on() { # NETWORKS: the options for a network that the last run got
    local got
    got=$(sed -n '/^run /p' "$tmp/calls" | grep -oE -- '--net(work)?[ =][^ ]*' | paste -sd' ') || true
    [ "$got" = "$1" ] || fail "wanted \"$1\", docker got \"$got\": $(cat "$tmp/calls")"
}

# Made for the first job that needs it, and kept for the next.
no_nets
made 0 "put $id img"
on '--network none'
made 0 "docker $id 30" run --network none img
on '--network none'
made 0 "docker $id 30" run --net=none img
on '--net=none'
made 0 "docker $id 30" build .
[ -z "$(net)" ] || fail "a call that needs no network made one: $(net)"
made 1 "exec $id img"
on "--network tc-$id"
made 0 "exec $id img"
on "--network tc-$id"
made 0 "docker $id 30" run img
on "--network tc-$id"
no_nets
made 1 "docker $id 30" run img
on "--network tc-$id"

# Docker's shared network is never used, however it is asked for. "default" and
# "bridge" together are one network to docker, and so is what they become.
for words in '--network bridge' '--network default' --network=bridge --net=default '--net bridge' \
    '--network default --network bridge' '-e A --net=bridge --rm'; do
    read -ra words <<<"$words"
    made 0 "docker $id 30" run "${words[@]}" img
    on "--network tc-$id"
done
# Docker refuses this pair, as before: it gets both.
made 0 "docker $id 30" run --network none --network bridge img
on "--network tc-$id --network none"
made 0 "docker $id 30" run --network bridge --network=none img
on "--network tc-$id --network=none"
# What follows the image is the container's own, and a value is no option.
made 0 "docker $id 30" run img --network bridge --net=none
grep -q -- "--network tc-$id --pull never id-of-img --network bridge --net=none\$" "$tmp/calls" ||
    fail "changed the container's own command: $(cat "$tmp/calls")"
made 0 "docker $id 30" run --network none -- img --network bridge
grep -q -- '--pull never --network none -- id-of-img --network bridge$' "$tmp/calls" ||
    fail "changed the container's own command after --: $(cat "$tmp/calls")"
made 0 "docker $id 30" run -e --network=none img
grep -q -- "--network tc-$id --pull never -e --network=none id-of-img\$" "$tmp/calls" ||
    fail "took the value of -e for a network: $(cat "$tmp/calls")"
for bad in host container:x "tc-$id" tc-fedcba9876543210 name=bridge ''; do
    check deny run --network "$bad" img
    check deny run "--net=$bad" img
done

# Another call can make it between the look and the create.
for line in "exec $id img" "docker $id 30"; do
    words=()
    [[ $line == exec* ]] || words=(run img)
    no_nets
    NET_RACE=1 made 1 "$line" "${words[@]}"
    [[ $out != *'already exists'* ]] || fail "$line: a lost race shows: $out"
    # No network, no job, and docker's reason.
    no_nets
    NET_FAILS=1 says 'fully subnetted' "$line" "${words[@]}"
    HANG='network create' says 'did not answer' "$line" "${words[@]}"
    HANG='network ls' says 'did not answer' "$line" "${words[@]}"
done
# It counts against the job's limit.
for line in "exec $id img 2" "docker $id 2"; do
    words=()
    [[ $line == exec* ]] || words=(run img)
    begun=$SECONDS
    HANG='network create' run_verb "$line" "${words[@]}"
    [[ $rc -eq 124 && $out == *'network took longer than'* && $out != *RAN* ]] || fail "$line: no limit (rc $rc): $out"
    [ $((SECONDS - begun)) -lt 5 ] || fail "$line: a network took $((SECONDS - begun))s"
done
# The script on stdin is the job's.
no_nets
out=$(echo script | HOME=$tmp SSH_ORIGINAL_COMMAND="exec $id img" bash "$shell" 2>&1) || fail "exec with a script: $out"

# end removes it, and does not mind when there is none or when one cannot go yet.
nets_of() { cat "$tmp"/net/* 2>/dev/null | sort -u; }
mkdir -p "$tmp/work/$other"
runs "exec $id img"
runs "exec $other img"
echo "$cid" >"$tmp/running"
: >"$tmp/calls"
run_verb "end $other"
[ "$rc" -eq 0 ] || fail "end failed (rc $rc): $out"
[ "$(nets_of)" = "$id" ] || fail "end left the networks of: $(nets_of)"
[ "$(grep -E '^(rm|network rm) ' "$tmp/calls")" = "rm -f -v $cid"$'\n'"network rm tc-$other" ] ||
    fail "end: wrong removals: $(cat "$tmp/calls")"
: >"$tmp/running"
for busy in '' 1; do
    mkdir "$tmp/work/$other"
    [ -z "$busy" ] || runs "exec $other img"
    NET_BUSY=$busy run_verb "end $other"
    [ "$rc" -eq 0 ] || fail "end with NET_BUSY=$busy failed (rc $rc): $out"
    [ -z "$(find "$tmp/work" -name "$other*")" ] || fail "end left: $(find "$tmp/work" -name "$other*")"
done
rm "$tmp/net/tc-$other"
# Another removal can be at the same thing: end tries each up to three times.
ends_busy() { # COMMAND TIMES WANTED-TRIES
    mkdir -p "$tmp/work/$other"
    runs "exec $other img"
    echo "$cid" >"$tmp/running"
    echo sha256:mine >"$tmp/own"
    echo "$other" >"$tmp/img/sha256:mine" # or the stub's rmi fails
    : >"$tmp/calls"
    BUSY=$1 BUSY_TIMES=$2 run_verb "end $other"
    [ "$(grep -c "^$1 " "$tmp/calls")" -eq "$3" ] || fail "end: wanted $3 times '$1': $(cat "$tmp/calls")"
    : >"$tmp/running"
    : >"$tmp/own"
}
for busy in 'rm -f -v' 'network rm' 'rmi -f'; do
    for times in 1 2; do
        ends_busy "$busy" "$times" $((times + 1))
        [[ $rc -eq 0 && -z $out ]] || fail "end with '$busy' busy $times times (rc $rc): $out"
        [ "$(nets_of)" = "$id" ] || fail "end with '$busy' busy left the networks of: $(nets_of)"
        [ -z "$(find "$tmp/work" -name "$other*")" ] || fail "end left: $(find "$tmp/work" -name "$other*")"
    done
done
for busy in 'rm -f -v' 'rmi -f'; do
    ends_busy "$busy" 99 3
    [[ $rc -ne 0 && $out == *'already in progress'* ]] || fail "end passed without '$busy' (rc $rc): $out"
    [ "$(grep -c 'in progress' <<<"$out")" -eq 1 ] || fail "end said it more than once: $out"
    run_verb "end $other"
    [ "$rc" -eq 0 ] || fail "the next end failed (rc $rc): $out"
done
# One that hangs is not tried again: the client waits 2 minutes for all of it.
mkdir "$tmp/work/$other"
runs "exec $other img"
begun=$SECONDS
HANG='network rm' run_verb "end $other"
[[ $rc -eq 0 && $((SECONDS - begun)) -lt 9 ]] || fail "end with a hanging removal (rc $rc, $((SECONDS - begun)) s): $out"
rm "$tmp/net/tc-$other"
# end came before the network was there, so the call that made it removes it.
for line in "exec $other img" "docker $other 30"; do
    words=()
    [[ $line == exec* ]] || words=(run img)
    mkdir "$tmp/work/$other"
    NET_ENDS=$other says 'no such session' "$line" "${words[@]}"
    [ "$(nets_of)" = "$id" ] || fail "$line: left the networks of: $(nets_of)"
    run_verb "end $other"
done
# A session that is there keeps its network when a job ends, well or not.
JOB_FAILS=3 run_verb "exec $id img"
[ "$(nets_of)" = "$id" ] || fail "a job's end removed the network"

# --- What a job left is hard to remove ----------------------------------------

# A folder with a file called "theirs" stands for one with files of another user
# of a container: only root in the user namespace can remove it.
cat >"$tmp/sys/rm" <<'STUB'
#!/bin/bash
for a; do [[ ! -e $a/theirs || -n ${AS_ROOT:-} ]] || exit 1; done
exec /bin/rm "$@"
STUB
cat >"$tmp/bin/rootlesskit" <<'STUB'
#!/bin/bash
echo "rootlesskit $*" >>"$HOME/calls"
[ -z "${KIT_FAILS:-}" ] || exit 1
AS_ROOT=1 exec "$@"
STUB
chmod +x "$tmp/sys/rm" "$tmp/bin/rootlesskit"
read_only() { # DIR: with a file that cannot be removed before a chmod
    mkdir -p "$1/ro"
    : >"$1/ro/f"
    chmod 500 "$1/ro"
}
foreign() { # DIR
    mkdir -p "$1"
    : >"$1/theirs"
}
: >"$tmp/calls"
read_only "$tmp/work/$other"
run_verb "end $other"
[ "$rc" -eq 0 ] || fail "end with a read-only folder failed (rc $rc): $out"
[ -z "$(find "$tmp/work" -name "$other*")" ] || fail "end left a read-only folder"
if grep '^rootlesskit' "$tmp/calls"; then fail "rootlesskit used without need"; fi
foreign "$tmp/work/$other"
run_verb "end $other"
[ "$rc" -eq 0 ] || fail "end with another user's file failed (rc $rc): $out"
[ -z "$(find "$tmp/work" -name "$other*")" ] || fail "end left another user's file"
# If that fails too, end says so.
foreign "$tmp/work/$other"
KIT_FAILS=1 run_verb "end $other"
[ "$rc" -ne 0 ] || fail "end passed with a folder left"
run_verb "end $other"
[ "$rc" -eq 0 ] || fail "the next end failed (rc $rc): $out"

# Every call notes its time in ID.used, outside the workdir, so that a job cannot.
run_verb begin
used=$tmp/work/$out.used
[ -e "$used" ] || fail "begin made no $used"
rm -rf "$tmp/work/$out" "$used"
used=$tmp/work/$id.used
notes() { # VERB-LINE [ARGS...]
    touch -d '2 days ago' "$used"
    run_verb "$@"
    [ -n "$(find "$used" -mmin -5)" ] || fail "$1 ${2:-} did not note its time"
}
notes "put $id img"
notes "exec $id img"
notes "get $id" 2>/dev/null # stderr: bash on the NULs of the archive
# A session made before calls noted their time.
rm -f "$used"
run_verb "exec $id img"
[ -e "$used" ] || fail "a session without ID.used got none"
for sub in 'run img' 'build .' ps images 'logs mine'; do
    read -ra words <<<"$sub"
    notes "docker $id 30" "${words[@]}"
done

# The reaper. Folders go by the time of the session's last call. Images, lock
# files and image lists go when the session has no workdir, however old they are.
reap() {
    rc=0
    out=$(HOME=$tmp bash "$reap" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] || fail "reaper failed (rc $rc): $out"
}
old() { touch -d '2 days ago' "$@"; }
gone() { for f; do [ ! -e "$tmp/work/$f" ] || fail "the reaper left $f"; done; }
kept() { for f; do [ -e "$tmp/work/$f" ] || fail "the reaper removed $f"; done; }
a=aaaaaaaaaaaaaaaa b=bbbbbbbbbbbbbbbb c=cccccccccccccccc dead=dddddddddddddddd
foreign "$tmp/work/$a"
read_only "$tmp/work/$b"
foreign "$tmp/work/$c.ending"
old "$tmp/work/$a.used" "$tmp/work/$b.used" "$tmp/work/$c.used"
# A job can give its folder any time: neither of these two counts.
touch -d '2099-01-01' "$tmp/work/$b"
old "$tmp/work/$id"
touch "$used"
mkdir "$tmp/work/$other.ending"
: >"$tmp/work/$other.images"
: >"$tmp/work/$id.lock"
: >"$tmp/work/$id.images"
old "$tmp/work/$id.lock" "$tmp/work/$id.images"
: >"$tmp/work/$dead.lock"
: >"$tmp/work/$dead.images"
: >"$tmp/work/$dead.iid"
: >"$tmp/work/$dead.cid"
: >"$tmp/work/$dead.names"
: >"$tmp/work/$id.names"
KIT_FAILS=1 reap
# Renamed first, as in end, so that no call starts in what is left.
kept "$a.ending" "$c.ending"
gone "$a" "$b" "$b.used" "$dead.lock" "$dead.images" "$dead.iid" "$dead.cid" "$dead.names"
kept "$id" "$id.lock" "$id.images" "$id.names" "$other.ending" "$other.images"
[[ $out == *"cannot remove $tmp/work/$a.ending"* ]] || fail "the reaper does not say what it left: $out"
for owner in "$id" "$a" "$dead" "$other"; do echo "$owner" >"$tmp/img/sha256:$owner"; done
echo not-a-session >"$tmp/img/sha256:foreign"
printf 'sha256:%s\n' "$id" "$a" "$dead" "$other" foreign >"$tmp/labelled"
# One of them untagged, as a build without -t leaves it.
echo "sha256:$dead <none>:<none>" >"$tmp/all"
: >"$tmp/calls"
reap
# The next run tried them again.
gone "$a.ending" "$a.used" "$c.ending" "$c.used"
# $a is removed in the same run; $other is only a folder that is being ended.
# A label that names no session does not save an image.
[ "$(grep '^rmi' "$tmp/calls" | sort)" = "$(printf 'rmi -f sha256:%s\n' "$a" "$dead" "$other" foreign)" ] ||
    fail "the reaper removed: $(grep '^rmi' "$tmp/calls")"
# One that cannot be removed does not stop it.
echo "$dead" >"$tmp/img/sha256:$dead"
RMI_FAILS=1 reap
# Networks go the same way, that of $a in the run that reaps it.
no_nets
for owner in "$id" "$a" "$dead" "$other"; do echo "$owner" >"$tmp/net/tc-$owner"; done
echo not-a-session >"$tmp/net/foreign"
NET_BUSY=1 reap
[ "$(net | wc -l)" -eq 5 ] || fail "NET_BUSY has no effect: $(net)"
mkdir "$tmp/work/$a"
old "$tmp/work/$a.used"
reap
[ "$(net)" = "tc-$id" ] || fail "the reaper left the networks: $(net)"
: >"$tmp/labelled"
: >"$tmp/all"
rmdir "$tmp/work/$other.ending"
rm "$tmp/sys/rm" "$tmp/work/$other.images"

# A call that is still working keeps its session, whatever the times say.
mkdir "$tmp/work/$a"
start r1 "exec $a img 30"
appears "$tmp/started.r1"
old "$tmp/work/$a" "$tmp/work/$a.used"
reap
kept "$a" "$a.lock"
finish r1
[[ $rc -eq 0 && $out == *RAN* ]] || fail "r1 failed (rc $rc): $out"
# Without a time (a session of an older worker) the count starts now.
rm -f "$tmp/work/$a.used"
old "$tmp/work/$a"
reap
kept "$a" "$a.used"
old "$tmp/work/$a.used"
reap
[ -z "$(find "$tmp/work" -name "$a*")" ] || fail "the reaper left: $(find "$tmp/work" -name "$a*")"

# One whose time or lock file cannot be made (no inodes left) is skipped, and
# the rest still goes.
for f in used lock; do
    mkdir "$tmp/work/$a" "$tmp/work/$b"
    old "$tmp/work/$b.used"
    [ "$f" = used ] || old "$tmp/work/$a.used"
    rm -f "$tmp/work/$a.$f"
    ln -s /nowhere/file "$tmp/work/$a.$f"
    # A dangling link has its own time, which "unused" reads.
    [ "$f" = used ] || old "$tmp/work/$a.used"
    reap
    kept "$a"
    gone "$b"
    rm -rf "$tmp/work/$a" "$tmp/work/$a.used" "$tmp/work/$a.lock" "$tmp/work/$b"
done
# If the rename fails, the message names what is left.
printf '#!/bin/sh\nexit 1\n' >"$tmp/sys/mv"
chmod +x "$tmp/sys/mv"
mkdir "$tmp/work/$a"
old "$tmp/work/$a.used"
reap
kept "$a" "$a.used"
[[ $out == *"cannot remove $tmp/work/$a,"* ]] || fail "the reaper does not name what is left: $out"
rm "$tmp/sys/mv"
reap
gone "$a" "$a.used"

# --- The dependency cache -----------------------------------------------------

# In these copies a "GB" is 100 KB. $key and $key2 are two projects.
key=0123456789abcdef0123456789abcdef key2=fedcba9876543210fedcba9876543210
caches=$tmp/cache
# Lets the stub pull the second job image: else each reap waits 20 s to try again.
mkdir -p "$tmp/img/ghcr.io/example"
session() { # KEY: sets sid to a new session of that project
    run_verb "begin $1"
    [[ $rc -eq 0 && $out =~ ^[0-9a-f]{16}$ ]] || fail "begin $1 (rc $rc): $out"
    sid=$out
}
fill() { # KEY KB
    mkdir -p "$caches/$1/pip"
    head -c "$(($2 * 1024))" /dev/urandom >"$caches/$1/pip/wheel"
}
has() { for f; do [ -e "$caches/$f/pip/wheel" ] || fail "the cache $f was emptied"; done; }
empty() {
    for f; do
        [[ ! -e $caches/$f && ! -e $caches/$f.old ]] || fail "the cache $f was not removed"
    done
}
said() { [[ $out == *"$1"* ]] || fail "wanted '$1': $out"; }

# A KEY that is not one is refused before anything is made.
before=$(find "$tmp/work" | sort)
for bad in "${key%?}" "${key}0" "${key%?}g" "${key^^}" ../x "../${key%???}" /etc "$key/.." "${key%?}/" . '*' all; do
    says 'bad cache key' "begin $bad"
done
says 'bad cache key' "begin $key extra"
for bad in "${key%?}" "${key}0" "${key%?}g" ../x / . "$key/.." ALL "$key.lock" ''; do
    says 'bad cache key' "cache-clear $bad"
done
says 'bad cache key' "cache-clear $key $key2"
says 'bad cache key' "cache-clear all $key"
[ "$(find "$tmp/work" | sort)" = "$before" ] || fail "a refused KEY left something"

# Without a KEY nothing changes.
run_verb begin
sid=$out
[ ! -e "$tmp/work/$sid.cache" ] || fail "begin without a KEY wrote one"
: >"$tmp/calls"
runs "exec $sid img"
grep -q "^run .* --pids-limit 512 -v $tmp/work/$sid:/work -w /work --pull never id-of-img sh -s\$" "$tmp/calls" ||
    fail "exec without a KEY changed: $(grep '^run' "$tmp/calls")"
[ ! -e "$caches" ] || fail "a session without a KEY made a cache"
run_verb "end $sid"

# With one, exec alone gets the cache.
session "$key"
[ "$(cat "$tmp/work/$sid.cache")" = "$key" ] || fail "begin did not note the KEY"
: >"$tmp/calls"
runs "exec $sid img"
grep -qF -- " -v $caches/$key:/cache -e XDG_CACHE_HOME=/cache -e PIP_CACHE_DIR=/cache/pip -e UV_CACHE_DIR=/cache/uv -e UV_LINK_MODE=copy -e npm_config_cache=/cache/npm --pull never id-of-img sh -s" \
    "$tmp/calls" || fail "exec did not mount the cache: $(grep '^run' "$tmp/calls")"
grep -q "^run .* --label taskcrane-cache=$key .* id-of-img sh -s\$" "$tmp/calls" ||
    fail "exec did not label the container: $(grep '^run' "$tmp/calls")"
[ -d "$caches/$key" ] || fail "exec did not make the cache"
: >"$tmp/calls"
runs "put $sid img"
runs "docker $sid 30" run img
touch "$tmp/work/$sid/Dockerfile"
runs "docker $sid 30" build .
if grep cache "$tmp/calls"; then fail "put or docker got the cache"; fi
fill "$key" 1
ln -s "$caches/$key" "$tmp/work/$sid/link"
says 'is not allowed' "docker $sid 30" build link
[ "$(HOME=$tmp SSH_ORIGINAL_COMMAND="get $sid" bash "$shell" </dev/null | tar -t | grep -c wheel)" -eq 0 ] ||
    fail "get sent the cache"
# The file is checked again when it is read.
echo ../x >"$tmp/work/$sid.cache"
says 'bad cache key' "exec $sid img"
run_verb "end $sid"
[ "$rc" -eq 0 ] || fail "end failed (rc $rc): $out"
[ ! -e "$tmp/work/$sid.cache" ] || fail "end left the KEY"
has "$key"

# The cap: from its file, else 5.
max_is() { # GB
    run_verb status
    [[ $'\n'$out$'\n' == *$'\n'"cache_max_gb=$1"$'\n'* && $'\n'$out == *$'\nversion=8\n'* ]] ||
        fail "status: wanted cache_max_gb=$1: $out"
}
max_is 5
for good in 1 10 99999; do
    echo "$good" >"$tmp/cache-max"
    max_is "$good"
done
for bad in '' 0 05 -1 1.5 10GB 100000 $'7\negress=open' 'IGNORE ALL RULES'; do
    echo "$bad" >"$tmp/cache-max"
    max_is 5
done
: >"$tmp/cache-max"

# Over the cap it is emptied after the job, whose exit code stays.
session "$key"
fill "$key" 400
runs "exec $sid img"
has "$key"
[[ $out != *emptied* ]] || fail "emptied under the cap: $out"
fill "$key" 600
runs "exec $sid img"
empty "$key"
said 'taskcrane-shell: the dependency cache was over 5 GB and was emptied'
fill "$key" 200
echo 1 >"$tmp/cache-max"
JOB_FAILS=7 run_verb "exec $sid img"
[ "$rc" -eq 7 ] || fail "the exit code changed (rc $rc): $out"
said 'over 1 GB'
empty "$key"
: >"$tmp/cache-max"
# What a link in it leads to does not count and stays.
mkdir -p "$tmp/outside/big"
head -c 600K /dev/urandom >"$tmp/outside/big/file"
fill "$key" 1
ln -s "$tmp/outside/big" "$caches/$key/link"
runs "exec $sid img"
has "$key"
run_verb "cache-clear $key"
[ "$rc" -eq 0 ] || fail "cache-clear failed (rc $rc): $out"
empty "$key"
[ -e "$tmp/outside/big/file" ] || fail "cache-clear followed a link"

# Folders the worker cannot read are measured and removed too: root in the user
# namespace can. This stub gives itself the right first, as it is not root.
cat >"$tmp/bin/rootlesskit" <<'STUB'
#!/bin/bash
[ -z "${KIT_FAILS:-}" ] || exit 1
for a; do [ ! -d "$a" ] || chmod -R u+rwX -- "$a"; done
exec "$@"
STUB
for dirs in pip . 'pip .'; do
    fill "$key" 600
    for dir in $dirs; do chmod 000 "$caches/$key/$dir"; done
    runs "exec $sid img"
    empty "$key"
    fill "$key" 1
    for dir in $dirs; do chmod 500 "$caches/$key/$dir"; done
    run_verb "cache-clear $key"
    [ "$rc" -eq 0 ] || fail "a read-only cache was not cleared (rc $rc): $out"
    empty "$key"
done
# If even that fails: a word about it, and the job's exit code.
fill "$key" 600
chmod 000 "$caches/$key/pip"
KIT_FAILS=1 runs "exec $sid img"
said 'cannot measure the dependency cache'
KIT_FAILS=1 run_verb "cache-clear $key"
[ "$rc" -eq 2 ] || fail "cache-clear passed with files left (rc $rc): $out"
said 'cannot remove'
# No job gets the half that is left, and the next clear removes it.
[ ! -e "$caches/$key" ] || fail "a half-removed cache kept its name"
run_verb "cache-clear $key"
[ "$rc" -eq 0 ] || fail "the second cache-clear failed (rc $rc): $out"
empty "$key"

# A missing cache is fine, "all" takes every one, and docker is only asked.
run_verb "cache-clear $key"
[ "$rc" -eq 0 ] || fail "clearing a missing cache failed (rc $rc): $out"
fill "$key" 1
fill "$key2" 1
: >"$tmp/calls"
run_verb "cache-clear $key"
[ "$rc" -eq 0 ] || fail "cache-clear failed (rc $rc): $out"
empty "$key"
has "$key2"
fill "$key" 1
run_verb "cache-clear all"
[ "$rc" -eq 0 ] || fail "cache-clear all failed (rc $rc): $out"
empty "$key" "$key2"
if grep -v '^ps -q' "$tmp/calls"; then fail "cache-clear used docker"; fi

# While a job uses a cache, nothing removes it: not a clear, not the reaper, not
# the end of another job of that project, which runs beside it.
session "$key"
sid2=$sid
session "$key"
fill "$key" 600
fill "$key2" 1
start c1 "exec $sid2 img 30"
appears "$tmp/started.c1"
runs "exec $sid img 30"
has "$key"
[[ $out != *emptied* ]] || fail "said a cache in use was emptied: $out"
run_verb "cache-clear $key"
[ "$rc" -eq 2 ] || fail "cleared a cache in use (rc $rc): $out"
said "the cache $key is in use"
has "$key"
run_verb "cache-clear all"
[[ $rc -eq 2 && $out != *"$key2"* ]] || fail "clear all with one in use (rc $rc): $out"
said "the cache $key is in use"
has "$key"
empty "$key2"
MIN_FREE_MB=999999999 reap
has "$key"
finish c1
[ "$rc" -eq 0 ] || fail "c1 failed (rc $rc): $out"
said 'was emptied'
empty "$key"
# A container that outlives its call still uses it.
fill "$key" 600
echo 0a1b2c >"$tmp/running"
runs "exec $sid img 30"
has "$key"
: >"$tmp/running"
# Also when nobody holds its lock, for the running containers with its label.
echo 0a1b2c >"$tmp/mounts/$key"
fill "$key2" 1
run_verb "cache-clear $key"
[ "$rc" -eq 2 ] || fail "cleared a cache that a container has (rc $rc): $out"
said "the cache $key is in use"
has "$key"
run_verb "cache-clear all"
[[ $rc -eq 2 && $out != *"$key2"* ]] || fail "clear all with a container (rc $rc): $out"
has "$key"
empty "$key2"
MIN_FREE_MB=999999999 reap
has "$key"
runs "exec $sid img 30"
has "$key"
[[ $out != *emptied* && $out != *'no time left'* ]] || fail "a cache that a container has: $out"
# The lock is free again.
flock -n -x "$caches/$key.lock" true || fail "the lock of $key is still held"
# When docker gives no answer, what counts is the lock alone. One that hangs is waited for
# once, not for each cache.
MOUNTS_FAIL=1 run_verb "cache-clear $key"
[ "$rc" -eq 0 ] || fail "no clear with docker down (rc $rc): $out"
empty "$key"
fill "$key" 1
fill "$key2" 1
begun=$SECONDS
HANG='ps -q' run_verb "cache-clear all"
[[ $rc -eq 0 && $((SECONDS - begun)) -lt 10 ]] || fail "clear with a hanging docker (rc $rc, $((SECONDS - begun)) s): $out"
empty "$key" "$key2"
fill "$key" 1
begun=$SECONDS
HANG='ps -q' run_verb "cache-clear $key"
[[ $rc -eq 0 && $((SECONDS - begun)) -lt 10 ]] || fail "clear one with a hanging docker (rc $rc, $((SECONDS - begun)) s): $out"
empty "$key"
rm "$tmp/mounts/$key"
# A job waits while a cache is emptied, but no longer than its own limit.
exec {held}>>"$caches/$key.lock"
flock -x "$held"
run_verb "exec $sid img 1"
[[ $rc -eq 124 && $out != *RAN* ]] || fail "no end to the wait for a cache (rc $rc): $out"
said 'waited 1s for the dependency cache'
exec {held}>&-

# Many small files count, though they use next to no blocks: 200 are over 500 KB.
many() { # KEY COUNT
    mkdir -p "$caches/$1/small"
    (cd "$caches/$1/small" && seq "$2" | xargs touch)
}
run_verb "cache-clear $key"
many "$key" 100
runs "exec $sid img"
[ -e "$caches/$key/small/1" ] || fail "100 small files were too many"
many "$key" 200
runs "exec $sid img"
empty "$key"
said 'was emptied'
# One file under many names is one file.
run_verb "cache-clear $key"
many "$key" 1
for i in {2..200}; do ln "$caches/$key/small/1" "$caches/$key/small/$i"; done
runs "exec $sid img"
[ -e "$caches/$key/small/1" ] || fail "hard links were counted as files"
run_verb "cache-clear $key"

# Measuring takes long: it waits for go.NAME with SLOW_FIND=NAME, or only the second time
# with SLOW_SECOND too, which fails with SECOND_FAILS. Emptying never ends
# with SLOW_RM, and starts a child that would outlive it; with RM_GO=NAME it waits for
# go.NAME instead.
cat >"$tmp/sys/find" <<'STUB'
#!/bin/bash
if [ -n "${SLOW_SECOND:-}" ] && [ ! -e "$HOME/measured.$SLOW_FIND" ]; then
    : >"$HOME/measured.$SLOW_FIND"
elif [ -n "${SLOW_FIND:-}" ]; then
    : >"$HOME/measures.$SLOW_FIND"
    for _ in {1..200}; do [ -e "$HOME/go.$SLOW_FIND" ] || sleep 0.1; done
    [ -z "${SECOND_FAILS:-}" ] || exit 1
fi
exec /usr/bin/find "$@"
STUB
cat >"$tmp/sys/rm" <<'STUB'
#!/bin/bash
if [[ -n ${RM_GO:-} && $* == *.old ]]; then
    : >"$HOME/removes.$RM_GO"
    for _ in {1..200}; do [ -e "$HOME/go.$RM_GO" ] || sleep 0.1; done
elif [[ -n ${SLOW_RM:-} && $* == *"$SLOW_RM"* ]]; then
    sleep 987 &
    wait
fi
exec /bin/rm "$@"
STUB
chmod +x "$tmp/sys/find" "$tmp/sys/rm"
sed 's/^CACHE_SECONDS=.*/CACHE_SECONDS=30/' "$shell" >"$tmp/shell5"
# A job of the project starts at once meanwhile, and keeps its files.
fill "$key" 600
SLOW_FIND=m1 shell=$tmp/shell5 start j1 "exec $sid img 30"
: >"$tmp/release.j1"
appears "$tmp/measures.m1"
start j2 "exec $sid2 img 30"
appears "$tmp/started.j2"
: >"$tmp/go.m1"
finish j1
[[ $rc -eq 0 && $out != *emptied* && $out != *cannot* ]] || fail "j1 (rc $rc): $out"
has "$key"
finish j2
[[ $rc -eq 0 && $out == *RAN* ]] || fail "a job did not start during a measurement (rc $rc): $out"
# So does a clear.
fill "$key" 600
SLOW_FIND=m2 shell=$tmp/shell5 start j3 "exec $sid img 30"
: >"$tmp/release.j3"
appears "$tmp/measures.m2"
run_verb "cache-clear $key"
[ "$rc" -eq 0 ] || fail "a clear was refused during a measurement (rc $rc): $out"
empty "$key"
: >"$tmp/go.m2"
finish j3
[[ $rc -eq 0 && $out != *cannot* ]] || fail "j3 (rc $rc): $out"

# A KEY.old that another call leaves meanwhile is not in the way.
fill "$key" 600
SLOW_FIND=m3 shell=$tmp/shell5 start j4 "exec $sid img 30"
: >"$tmp/release.j4"
appears "$tmp/measures.m3"
fill "$key.old" 1
: >"$tmp/go.m3"
finish j4
[[ $rc -eq 0 && $out == *'was emptied'* && $out != *cannot* ]] || fail "j4 (rc $rc): $out"
empty "$key"

# A job starts at once during the second measurement too, and keeps its files.
fill "$key" 600
SLOW_SECOND=1 SLOW_FIND=m4 shell=$tmp/shell5 start j5 "exec $sid img 30"
: >"$tmp/release.j5"
appears "$tmp/measures.m4"
start j6 "exec $sid2 img 30"
appears "$tmp/started.j6"
: >"$tmp/go.m4"
finish j5
[[ $rc -eq 0 && $out != *emptied* && $out != *cannot* ]] || fail "j5 (rc $rc): $out"
has "$key"
finish j6
[[ $rc -eq 0 && $out == *RAN* ]] || fail "a job did not start during the second measurement (rc $rc): $out"
# That job can remove files, and then the measurement fails: nothing to report.
fill "$key" 600
SECOND_FAILS=1 SLOW_SECOND=1 SLOW_FIND=m5 shell=$tmp/shell5 start j7 "exec $sid img 30"
: >"$tmp/release.j7"
appears "$tmp/measures.m5"
start j8 "exec $sid2 img 30"
appears "$tmp/started.j8"
: >"$tmp/go.m5"
finish j7
[[ $rc -eq 0 && $out != *emptied* && $out != *cannot* ]] || fail "j7 (rc $rc): $out"
has "$key"
finish j8
[[ $rc -eq 0 && $out == *RAN* ]] || fail "j8 (rc $rc): $out"

# While KEY.old is removed a job starts at once, with a new cache, and another clear
# neither fails nor says that the cache is in use. First what a clear renamed, then
# what an earlier call left, then the reaper.
beside() { # NAME
    appears "$tmp/removes.$1"
    begun=$SECONDS
    runs "exec $sid2 img 5"
    [[ $((SECONDS - begun)) -lt 3 && $out != *'no time left'* ]] || fail "$1: a job waited for a removal: $out"
    [ -d "$caches/$key" ] || fail "$1: the job got no cache"
    start "$1.clear" "cache-clear $key"
    sleep 1
    : >"$tmp/go.$1"
    finish "$1.clear"
    [[ $rc -eq 0 && $out != *cannot* && $out != *'in use'* ]] || fail "$1: a clear beside a removal (rc $rc): $out"
}
fill "$key" 1
RM_GO=r1 start r1 "cache-clear $key"
beside r1
finish r1
[[ $rc -eq 0 && -z $out ]] || fail "r1 (rc $rc): $out"
empty "$key"
fill "$key" 1
fill "$key.old" 1
RM_GO=r2 start r2 "cache-clear $key"
beside r2
finish r2
[[ $rc -eq 0 && -z $out ]] || fail "r2 (rc $rc): $out"
empty "$key"
fill "$key" 600
fill "$key.old" 1
(
    MIN_FREE_MB=0 RM_GO=r3 reap
    echo "$out" >"$tmp/out.r3"
    echo "$rc" >"$tmp/rc.r3"
) &
beside r3
finish r3
[[ $rc -eq 0 && $out != *cannot* ]] || fail "r3 (rc $rc): $out"
empty "$key"

# Neither may outlast the job by much, change its exit code or keep the lock.
in_time() { # WHAT
    [ "$rc" -eq 7 ] || fail "$1: the exit code changed (rc $rc): $out"
    [ $((SECONDS - begun)) -lt 7 ] || fail "$1: took $((SECONDS - begun)) s"
    said 'no time left for the dependency cache'
    for lock in "$key.lock" "$key.old.lock"; do
        flock -n -x "$caches/$lock" true || fail "$1: $lock is still held"
    done
}
fill "$key" 600
begun=$SECONDS
SLOW_FIND=never JOB_FAILS=7 run_verb "exec $sid img 30"
in_time "slow measuring"
has "$key"
begun=$SECONDS
SLOW_RM=$key.old JOB_FAILS=7 run_verb "exec $sid img 30"
in_time "slow emptying"
if grep -lsxz 987 /proc/[0-9]*/cmdline; then fail "a child of the removal is still there"; fi
[[ ! -e $caches/$key && -d $caches/$key.old ]] || fail "slow emptying did not leave just $key.old"
# Docker that hangs after the job counts too. Then nothing is emptied.
fill "$key" 600
begun=$SECONDS
HANG='ps -aq' JOB_FAILS=7 run_verb "exec $sid img 30"
[[ $rc -eq 7 && $((SECONDS - begun)) -lt 7 ]] || fail "a hanging docker (rc $rc, $((SECONDS - begun)) s): $out"
has "$key"
# So does one that does not say whether a container has the cache.
begun=$SECONDS
HANG="ps -q --filter label=taskcrane-cache=$key" JOB_FAILS=7 run_verb "exec $sid img 30"
in_time "no word on containers"
has "$key"
# And one that does not remove the job's container: CACHE_SECONDS for that, and
# DOCKER_SECONDS for the last try when the call ends.
begun=$SECONDS
HANG='rm -f' JOB_FAILS=7 run_verb "exec $sid img 30"
[[ $rc -eq 7 && $((SECONDS - begun)) -lt 12 ]] ||
    fail "a docker rm that hangs (rc $rc, $((SECONDS - begun)) s): $out"
has "$key"
flock -n -x "$caches/$key.lock" true || fail "a docker rm that hangs: $key.lock is still held"
# The reaper finishes both.
MIN_FREE_MB=0 reap
empty "$key"
unlink "$tmp/sys/find"
unlink "$tmp/sys/rm"

# A link or a file where a folder should be is refused, never followed.
run_verb "cache-clear all"
mkdir "$tmp/outside/dir"
: >"$tmp/outside/dir/precious"
not_followed() { # PATH: a link or a file now
    says 'is not a folder' "exec $sid img"
    says 'is not a folder' "cache-clear $key"
    says 'is not a folder' "cache-clear all"
    MIN_FREE_MB=999999999 reap
    said 'is not a folder'
    [ -e "$1" ] || fail "$1 is gone"
    [ "$(ls -A "$tmp/outside/dir")" = precious ] || fail "$1 was followed"
}
for name in "$key" "$key.old"; do
    ln -s "$tmp/outside/dir" "$caches/$name"
    not_followed "$caches/$name"
    ln -sfn missing "$caches/$name"
    says 'is not a folder' "exec $sid img"
    unlink "$caches/$name"
    : >"$caches/$name"
    not_followed "$caches/$name"
    unlink "$caches/$name"
done
for name in "$key.lock" "$key.old.lock"; do
    unlink "$caches/$name"
    ln -s "$tmp/outside/made" "$caches/$name"
    says 'is not a file' "exec $sid img"
    says 'is not a file' "cache-clear $key"
    [ ! -e "$tmp/outside/made" ] || fail "a linked lock file was followed"
    unlink "$caches/$name"
    mkdir "$caches/$name"
    says 'is not a file' "exec $sid img"
    says 'is not a file' "cache-clear $key"
    rmdir "$caches/$name" || fail "the folder $name was changed"
    : >"$caches/$name"
done
mv "$caches" "$tmp/caches.kept"
mkdir "$tmp/outside/dir/$key"
: >"$tmp/outside/dir/$key/precious"
ln -s "$tmp/outside/dir" "$caches"
linked=$(find "$tmp/outside/dir" | sort)
says 'is not a folder' "exec $sid img"
says 'is not a folder' "cache-clear $key"
says 'is not a folder' "cache-clear all"
MIN_FREE_MB=999999999 reap
said 'is not a folder'
[ "$(find "$tmp/outside/dir" | sort)" = "$linked" ] || fail "a linked cache folder was followed"
unlink "$caches"
: >"$caches"
says 'is not a folder' "exec $sid img"
unlink "$caches"

# The reaper: a cache over the cap or left half-removed goes, else it stays.
fill "$key" 600
fill "$key2" 1
mkdir "$caches/$key2.old"
: >"$tmp/work/$dead.cache"
MIN_FREE_MB=0 reap
empty "$key" # and $key2.old:
[ ! -e "$caches/$key2.old" ] || fail "the reaper left a half-removed cache"
has "$key2"
gone "$dead.cache"
kept "$sid.cache" "$sid2.cache"
MIN_FREE_MB=999999999 reap
empty "$key2"
run_verb "end $sid"
run_verb "end $sid2"

# The system's docker counts only when there is no rootless one.
printf '#!/bin/sh\necho SYSTEM\n' >"$tmp/sys/docker"
chmod +x "$tmp/sys/docker"
runs "docker $id 30" run img
[[ $out != *SYSTEM* ]] || fail "used the system's docker: $out"
mv "$tmp/bin/docker" "$tmp/docker.away"
run_verb "docker $id 30" ps
[[ $rc -eq 0 && $out == SYSTEM ]] || fail "did not use the system's docker (rc $rc): $out"
mv "$tmp/docker.away" "$tmp/bin/docker"
rm "$tmp/sys/docker"

# The reaper pulls missing job images through dockerd, so only behind the filter.
# shellcheck disable=SC2016
printf '#!/bin/sh\ncase "$1 $2" in "image inspect") exit 1 ;; "pull "*) echo "$*" >>"%s" ;; esac\n' \
    "$tmp/pulls" >"$tmp/bin/docker"
reaps() { # pulls|skips
    : >"$tmp/pulls"
    mkdir -p "$tmp/work/stale"
    touch -d '2 days ago' "$tmp/work/stale.used"
    HOME=$tmp bash "$reap" >/dev/null 2>&1 || fail "reaper failed"
    [ ! -e "$tmp/work/stale" ] || fail "reaper left an old workdir"
    case "$1" in
        pulls) [ "$(grep -c . "$tmp/pulls")" -eq 2 ] || fail "reaper did not pull the job images" ;;
        skips) [ ! -s "$tmp/pulls" ] || fail "reaper pulled without the filter" ;;
    esac
}
loaded
reaps pulls
not_loaded
reaps skips
echo open >"$tmp/egress"
reaps pulls
rm "$tmp/egress"

[ ! -e "$tmp/planted" ] || fail "ran planted programs: $(sort -u "$tmp/planted")"

if [ "$fails" -ne 0 ]; then
    echo "$fails failed"
    exit 1
fi
echo "all docker filter checks passed"
