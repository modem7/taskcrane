#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Checks single steps of install.sh with stubs for what they call. It loads the
# functions only, never the part that installs, so it changes nothing.
# Run: bash tests/test-install-steps.sh
# The code in single quotes is for the shell that "step" starts.
# shellcheck disable=SC2016
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
lib=$tmp/lib.sh
sed -e '/^# --- Main -/,$d' -e "s#/usr/sbin/sshd#$tmp/sshd#" \
    -e "s#/run/systemd/system#$tmp#" "$root/install.sh" >"$lib"
if grep -q '^parse_args "' "$lib"; then
    echo "FAIL: the main part of install.sh was not cut off"
    exit 1
fi

fails=0
fail() {
    echo "FAIL: $*"
    fails=$((fails + 1))
}
# step CODE: runs CODE after the functions of install.sh; sets rc and out.
step() {
    rc=0
    out=$(tmp=$tmp LIB=$lib bash -c 'dir=$tmp; . "$LIB"; tmp=$dir; '"$1" 2>&1 </dev/null) || rc=$?
}
wants() { # NAME EXIT_CODE TEXT; an empty TEXT means no output
    if [ "$rc" -ne "$2" ] || { [ -n "$3" ] && [[ $out != *"$3"* ]]; } || { [ -z "$3" ] && [ -n "$out" ]; }; then
        fail "$1: exit $rc, want $2 with \"$3\"; got: $out"
    fi
}

# --- One run at a time --------------------------------------------------------

step 'LOCK_FILE=$tmp/lock; take_run_lock; (exec 9>&-; take_run_lock)'
wants "second run" 1 "another run"
step 'LOCK_FILE=$tmp/lock; take_run_lock; echo ran'
wants "a run after the first" 0 "ran"

# --- Somebody else's worker ---------------------------------------------------

# getent PASSWD-LINE GROUP-LINE
account='getent() { case "$1" in passwd) [ -n "$P" ] && echo "$P" ;; group) [ -n "$G" ] && echo "$G" ;; esac; }
WORKER_HOME=$tmp/home; check_account'
ours='worker:x:1001:1001:taskcrane worker:/home/worker:/bin/sh'
step "P= G=; $account"
wants "no worker" 0 ""
step "P= G=worker:x:1001:; $account"
wants "a foreign group" 1 'a group "worker"'
step "P='worker:x:1001:1001:Someone:/home/worker:/bin/sh' G=; $account"
wants "a foreign user" 1 'a user "worker"'
mkdir "$tmp/home"
step "P= G=; $account"
wants "a foreign home" 1 "$tmp/home exists"
step "P='$ours' G=worker:x:1001:; $account"
wants "our own user" 0 ""
rmdir "$tmp/home"
ln -s /nowhere "$tmp/home"
step "P= G=; $account"
wants "a dangling link as home" 1 "$tmp/home exists"
rm "$tmp/home"

# --- Supported systems --------------------------------------------------------

# system ID VERSION_ID
system() {
    printf 'ID=%s\nVERSION_ID="%s"\n' "$1" "$2" >"$tmp/os-release"
    step 'OS_RELEASE=$tmp/os-release; check_os'
}
for os in "ubuntu 24.04" "ubuntu 26.04" "debian 13"; do
    system "${os% *}" "${os#* }"
    wants "$os" 0 ""
done
for os in "debian 12" "ubuntu 25.10" "fedora 43"; do
    system "${os% *}" "${os#* }"
    wants "$os" 1 "needs Ubuntu 24.04 or 26.04, or Debian 13, this is: $os"
done

# --- Supported machines -------------------------------------------------------

# machine NAME CODE: runs CODE on a machine for which uname -m says NAME.
machine() {
    step "uname() { echo $1; }; $2"
}
checks='id() { echo 0; }; take_run_lock() { :; }; check_os() { :; }
check_account() { :; }; mode=install src=$tmp; : >"$tmp/taskcrane-shell"; check_machine'
for name in x86_64 aarch64; do
    machine "$name" "$checks"
    wants "a machine $name" 0 ""
done
for name in armv7l riscv64; do
    machine "$name" "$checks"
    wants "a machine $name" 1 "needs an amd64 or arm64 machine, this is: $name"
done
rm "$tmp/taskcrane-shell"

# buildx NAME ASSET SUM: the download and the checksum it is checked against.
buildx() {
    machine "$1" 'as_worker() { [ "$1" != sha256sum ] || return 1; }
        curl() { echo "${@: -1}"; echo x >"$tmp/buildx"; }; sha256sum() { cat; }
        WORKER_HOME=$tmp/home; install_buildx; rm "$tmp/buildx"'
    wants "buildx on $1" 0 "/download/$version/buildx-$version.$2"$'\n'"$3  $tmp/buildx"
    [[ $out != *warning* ]] || fail "buildx on $1: $out"
}
version=$(sed -n 's/^BUILDX_VERSION=//p' "$root/install.sh")
buildx x86_64 linux-amd64 "$(sed -nE 's/^BUILDX_SHA256_AMD64=([0-9a-f]{64}) .*/\1/p' "$root/install.sh")"
buildx aarch64 linux-arm64 "$(sed -nE 's/^BUILDX_SHA256_ARM64=([0-9a-f]{64}) .*/\1/p' "$root/install.sh")"

# --- apt ----------------------------------------------------------------------

# apt-get update does not wait for its lock by itself: it fails twice here.
apt='sleep() { :; }
apt-get() { echo "$*" >>"$tmp/apt-calls"; n=$(grep -c "^update" "$tmp/apt-calls"); [ "$n" -gt "$BUSY" ] || { echo "$MSG" >&2; return 100; }; }
MSG="E: Could not get lock /var/lib/apt/lists/lock. It is held by process 1 (apt-get)"'
: >"$tmp/apt-calls"
step "$apt; BUSY=2; apt_update; echo updated"
wants "busy apt" 0 "updated"
[ "$(wc -l <"$tmp/apt-calls")" -eq 3 ] || fail "busy apt: $(cat "$tmp/apt-calls")"
: >"$tmp/apt-calls"
step "$apt; BUSY=99 LOCK_SECONDS=0; apt_update; echo updated"
wants "apt busy for too long" 100 "Could not get lock"
[[ $out != *updated* ]] || fail "apt busy for too long: went on"
: >"$tmp/apt-calls"
step "$apt; BUSY=99 MSG='E: broken sources.list'; apt_update; echo updated"
wants "another apt error" 100 "broken sources.list"
[ "$(wc -l <"$tmp/apt-calls")" -eq 1 ] || fail "another apt error was tried again"

# --- Files --------------------------------------------------------------------

files='install() { echo "$*" >>"$tmp/installed"; }; src=/src IMAGE_LIST=$tmp/images LIMITS_FILE=$tmp/limits STATE=$tmp; install_files; cat "$tmp/images"'
image=$(sed -n 's/^JOB_IMAGE=//p' "$root/install.sh")
step "$files"
wants "a new image list" 0 "$image"
[[ $out != *warning* ]] || fail "a new image list: $out"
grep -q ' /etc/modules-load.d/taskcrane.conf$' "$tmp/installed" || fail "modules file: $(cat "$tmp/installed")"
if grep -q ' /etc/modules-load.d/nf_tables.conf$' "$tmp/installed"; then fail "takes the name nf_tables.conf"; fi
step "$files"
[[ $out != *warning* ]] || fail "an unchanged image list: $out"
[ "$(cat "$tmp/job-image")" = "$image" ] || fail "the job image was not recorded"
echo example.com/recorded:1 >"$tmp/job-image"
echo example.com/other:1 >"$tmp/images"
step "$files"
wants "an older image list" 0 "warning: $tmp/images"
[[ $out == *$'\n'example.com/other:1 && $out == *"$image"* ]] || fail "an older image list was changed, or the image is not named: $out"

[ "$(cat "$tmp/job-image")" = example.com/recorded:1 ] || fail "recorded an image that the list does not hold"

# --- The key ------------------------------------------------------------------

# Each key gets its restrictions, also one that the file has without them. Another
# key in the file stays as it is.
printf '%s\n' 'ssh-ed25519 AAAAowner owner' 'ssh-ed25519 AAAAfirst plain' >"$tmp/key-file"
step 'install() { :; }; KEY_FILE=$tmp/key-file
keys=("ssh-ed25519 AAAAfirst" "ssh-rsa AAAAsecond"); install_key; install_key; cat "$KEY_FILE"'
wants "the key file" 0 "AAAAfirst"
restricted=no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding
[ "$out" = "ssh-ed25519 AAAAowner owner
$restricted ssh-ed25519 AAAAfirst
$restricted ssh-rsa AAAAsecond" ] || fail "the key file: $out"

# --- The limit of a dependency cache -------------------------------------------

# limit ARGS...: parses them, then writes the files as install and --upgrade do.
limit() {
    step "CACHE_MAX_FILE=\$tmp/cache-max; read_keys() { :; }; parse_args $*
        install() { :; }; src=/src IMAGE_LIST=\$tmp/limit-images LIMITS_FILE=\$tmp/limits STATE=\$tmp; install_files"
}
# What the worker's own scripts make of the file.
reads() { # NAME WANT
    local script got
    for script in taskcrane-shell taskcrane-reap; do
        got=$(CACHE_MAX_FILE=$tmp/cache-max bash -c "$(sed -n '/^cache_max() {/,/^}/p' "$root/worker/$script"); cache_max")
        [ "$got" = "$2" ] || fail "$1: $script reads \"$got\", want $2"
    done
}
rm -f "$tmp/cache-max"
limit --key x
wants "no limit given" 0 ""
[ ! -e "$tmp/cache-max" ] || fail "no limit given: wrote $(cat "$tmp/cache-max")"
for args in "--key x --cache-max-gb 10" "--upgrade --cache-max-gb 99999"; do
    n=${args##* }
    echo 3 >"$tmp/cache-max"
    chmod 600 "$tmp/cache-max"
    limit "$args"
    wants "$args" 0 ""
    [ "$(cat "$tmp/cache-max")" = "$n" ] || fail "$args: $(cat "$tmp/cache-max")"
    [ "$(stat -c %a "$tmp/cache-max")" = 644 ] || fail "$args: mode $(stat -c %a "$tmp/cache-max")"
    reads "$args" "$n"
done
for args in "--key x" "--upgrade"; do
    limit "$args"
    wants "$args keeps the limit" 0 ""
    [ "$(cat "$tmp/cache-max")" = 99999 ] || fail "$args: did not keep the limit: $(cat "$tmp/cache-max")"
done
# What a run that broke off left does not pass its mode on.
echo 3 >"$tmp/cache-max.new"
chmod 600 "$tmp/cache-max.new"
limit --upgrade --cache-max-gb 8
wants "a leftover cache-max.new" 0 ""
[ "$(cat "$tmp/cache-max")" = 8 ] || fail "a leftover cache-max.new: $(cat "$tmp/cache-max")"
[ "$(stat -c %a "$tmp/cache-max")" = 644 ] || fail "a leftover cache-max.new: mode $(stat -c %a "$tmp/cache-max")"
# Not taken from the environment of who runs it.
rm -f "$tmp/cache-max"
export cache_max_gb=7
limit --upgrade
unset cache_max_gb
[ ! -e "$tmp/cache-max" ] || fail "took the limit from the environment"

# --- The limits of a job --------------------------------------------------------

# What the worker's own script makes of the file: "MEMORY CPUS PIDS SECONDS", and
# after that what is set of BUILD_MEMORY and BUILD_CPUS.
job_limits() {
    LIMITS_FILE=$tmp/limits bash -c "nproc() { echo 8; }; die() { echo \"\$*\"; exit 2; }
        $(sed -n -e '/^MAX_SECONDS=/p' -e '/^size_within() {/,/^}/p' -e '/^enough_cpus() {/p' -e '/^read_limits() {/,/^}/p' "$root/worker/taskcrane-shell")
        read_limits; echo \$memory \$cpus \$pids \$max_seconds \$build_memory \$build_cpus"
}
rm -f "$tmp/limits"
(umask 077; limit --key x)
[ "$(stat -c %a "$tmp/limits")" = 644 ] || fail "a new limits file: mode $(stat -c %a "$tmp/limits")"
if grep -v '^#' "$tmp/limits"; then fail "a new limits file sets something"; fi
[ "$(job_limits)" = "4g 4 512 7200" ] || fail "a new limits file: $(job_limits)"
# The settings in it are the defaults, and for builds an example.
sed -i -E 's/^#([a-z_]+=)/\1/' "$tmp/limits"
[ "$(grep -c '^[a-z]' "$tmp/limits")" -eq 6 ] || fail "a new limits file: $(cat "$tmp/limits")"
[ "$(grep -c 'Default: ' "$tmp/limits")" -eq 6 ] || fail "a new limits file does not say each default"
grep -q '^# CPUs of one job, at least 0.01' "$tmp/limits" || fail "a new limits file does not say the least cpus"
[ "$(job_limits)" = "4g 4 512 7200 8g 4" ] || fail "the settings in a new limits file: $(job_limits)"
for args in "--key x" --upgrade; do
    echo pids=9 >"$tmp/limits"
    limit "$args"
    wants "$args keeps the job limits" 0 ""
    [ "$(cat "$tmp/limits")" = pids=9 ] || fail "$args: changed the job limits: $(cat "$tmp/limits")"
done
# Not written through a link that leads nowhere.
ln -sf missing "$tmp/limits"
limit --upgrade
[ ! -e "$tmp/missing" ] || fail "wrote the job limits through a link"
rm "$tmp/limits"

# --- Upgrade: the job image ---------------------------------------------------

# swap NAME RECORDED WANT LINES...: RECORDED may be empty, for no record.
swap() {
    local name=$1 recorded=$2 want=$3
    shift 3
    rm -f "$tmp/job-image"
    [ -z "$recorded" ] || echo "$recorded" >"$tmp/job-image"
    printf '%s\n' "$@" >"$tmp/images"
    step 'IMAGE_LIST=$tmp/images STATE=$tmp JOB_IMAGE=new:2; swap_job_image'
    wants "$name" 0 ""
    [ "$(cat "$tmp/images")" = "$want" ] || fail "$name: $(cat "$tmp/images")"
}
first=ghcr.io/modem7/tooling-linux-worker:0.3.0
swap "swap, no record" "" $'# mine\nmine:1\nnew:2\nubuntu:24.04' '# mine' mine:1 "$first" ubuntu:24.04
swap "swap, recorded" old:1 $'new:2\n'"$first"$'\nold:10\nx/old:1' old:1 "$first" old:10 x/old:1
swap "swap, the new one is there" old:1 $'mine:1\nnew:2' old:1 mine:1 new:2
swap "swap, the old one twice" old:1 $'new:2\nmine:1' old:1 mine:1 old:1
swap "swap, the old one was removed" old:1 $'mine:1' mine:1
swap "swap, the same image" new:2 $'new:2\nmine:1' new:2 mine:1

# --- Upgrade and uninstall, with every path under $tmp/root -------------------

R=$tmp/root
box=$tmp/box.sh
sed -E "s#(/etc/|/run/|/usr/local/|/var/lib/|/var/spool/|/home/worker|/sys/kernel/)#$R\1#g" "$lib" >"$box"

# What a finished install leaves, and things of the owner's beside it.
owner_files=(/etc/ssh/sshd_config.d/50-owner.conf /etc/systemd/system/owner.service
    /usr/local/bin/owner /usr/local/sbin/owner /etc/systemd/user/owner.timer /etc/modules-load.d/owner.conf
    /etc/apparmor.d/owner /var/lib/owner /elsewhere/file)
our_files=(/etc/ssh/authorized_keys.d/worker /etc/ssh/sshd_config.d/99-taskcrane.conf
    /etc/systemd/system/taskcrane-egress.service /etc/systemd/system/taskcrane-egress-watch.service
    /usr/local/sbin/taskcrane-egress /etc/systemd/system/user@1001.service.d/taskcrane.conf
    /run/taskcrane-egress.lock /home/worker/work/file
    /usr/local/bin/taskcrane-shell /usr/local/bin/taskcrane-reap
    /etc/systemd/user/taskcrane-reap.service /etc/systemd/user/taskcrane-reap.timer
    /etc/modules-load.d/taskcrane.conf /etc/apparmor.d/home.worker.bin.rootlesskit
    /etc/taskcrane/images /etc/taskcrane/egress /etc/taskcrane/egress-log /etc/taskcrane/limits
    /run/taskcrane-install.running
    /var/lib/taskcrane/install-done /var/lib/taskcrane/id-range /var/spool/cron/crontabs/worker
    /var/lib/systemd/linger/worker)
installed() {
    local file
    rm -rf -- "$R"
    for file in "${owner_files[@]}" "${our_files[@]}" /sys/kernel/security/apparmor/profiles; do
        mkdir -p "$R${file%/*}"
        echo x >"$R$file"
    done
    echo "$R/home/worker/bin/rootlesskit (unconfined)" >"$R/sys/kernel/security/apparmor/profiles"
    # The link has to go, not what it points to.
    ln -s "$R/elsewhere" "$R/etc/taskcrane/link"
    printf '%s\n' alice:100000:65536 worker:165536:65536 1001:300000:10 10011:400000:10 >"$R/etc/subuid"
    cp "$R/etc/subuid" "$R/etc/subgid"
    : >"$tmp/calls"
    : >"$tmp/ps-calls"
    : >"$tmp/atq"
    rm -rf -- "${tmp:?}/proc"
    : >"$tmp/sshd"
    chmod +x "$tmp/sshd"
    printf '%s\n' "1 0 0 0 0" "50 1000 1000 1000 1000" "60 165535 165535 165535 165535" >"$tmp/ps"
}
# The stubs note each call. P is the passwd line, G the group line, TAKEN the
# passwd line for a uid. PS_n is a process that the n-th ps shows for the first time.
# HIDDEN is a uid with an account that the list of all accounts leaves out, as LDAP's.
# $tmp/atq holds the queue of at, $tmp/proc the cgroups of processes. Only root can give
# a file away, so for find a file's uid is what its name ends with.
stubs='log() { echo "$*" >>"$tmp/calls"; }
id() { echo 0; }
PROC=$tmp/proc
getent() { case "$1" in
    passwd) case "${2:-}" in "") printf "%s\n" root:x:0:0::/root:/bin/sh ${OTHER:+"$OTHER"} ;; "${HIDDEN:-}") echo "$HIDDEN" ;; [0-9]*) [ -n "${TAKEN:-}" ] && echo "$TAKEN" ;; *) [ -n "$P" ] && echo "$P" ;; esac ;;
    group) [ -n "$G" ] && echo "$G" ;;
esac; }
timeout() { shift; "$@"; }
for c in systemctl loginctl as_worker apparmor_parser; do eval "$c() { log $c \"\$@\"; }"; done
nft() { log nft; cat >>"$tmp/calls"; }
atq() { cat "$tmp/atq"; }
atrm() { log atrm "$@"; sed -i -E "/^($(IFS="|"; echo "$*"))\t/d" "$tmp/atq"; }
rm() { log rm "$@"; [[ -z ${RM_FAILS:-} || $* != *"-- $WORKER_HOME" ]] || return 1; command rm "$@"; }
find() {
    local args=()
    log find "$@"
    while [ $# -gt 0 ]; do
        if [ "$1" = -uid ]; then args+=(-name "*.$2"); shift 2; else args+=("$1"); shift; fi
    done
    command find "${args[@]}"
}
sleep() { :; }
ps() {
    local new
    echo x >>"$tmp/ps-calls"
    new=PS_$(($(wc -l <"$tmp/ps-calls")))
    [ -z "${!new:-}" ] || echo "${!new} 1001 1001 1001 1001" >>"$tmp/ps"
    cat "$tmp/ps"
}
kill() { log kill "$@"; [ -n "${STUCK:-}" ] || sed -i -E "/^($(shift; IFS="|"; echo "$*")) /d" "$tmp/ps"; }
userdel() { log userdel "$@"; [ -z "${USERDEL_FAILS:-}" ] || return 8; P=; [ ! -e "$WORKER_HOME" ] || return 12; }
groupdel() { log groupdel "$@"; G=; }
'
box() { # CODE, as step
    rc=0
    out=$(tmp=$tmp LIB=$box P=${P-} G=${G-} bash -c 'dir=$tmp; . "$LIB"; tmp=$dir; '"$stubs$1" 2>&1 </dev/null) || rc=$?
}
ours="worker:x:1001:1001:taskcrane worker:$R/home/worker:/bin/sh"

# in_order NAME TEXT...: each text is in a later call than the one before it.
in_order() {
    local name=$1 text line last=0
    shift
    for text in "$@"; do
        line=$(tail -n "+$((last + 1))" "$tmp/calls" | grep -nF -- "$text" | sed -n '1s/:.*//p') || true
        [ -n "$line" ] || { fail "$name: no \"$text\" after line $last of: $(cat "$tmp/calls")"; return 0; }
        last=$((last + line))
    done
}

upgrade='check_account; check_installed; echo "egress=$egress"'
installed
P=$ours G=
box "$upgrade"
wants "upgrade, blocked" 0 "egress=blocked"
echo open >"$R/etc/taskcrane/egress"
box "$upgrade"
wants "upgrade, open" 0 "egress=open"
rm "$R/etc/taskcrane/egress"
box "$upgrade"
wants "upgrade, no filter setting" 0 "egress=blocked"
# The installer does not turn the log of blocked connections on or off.
mkdir -p "$R/usr/local/sbin"
box "src='$root/worker' uid=1001; install_egress"
wants "the filter, with the log on" 0 "blocked"
[ -f "$R/etc/taskcrane/egress-log" ] || fail "installing the filter removed the log's setting"
rm -f "$R/etc/taskcrane/egress-log"
box "src='$root/worker' uid=1001; install_egress"
if [ -e "$R/etc/taskcrane/egress-log" ]; then fail "installing the filter turned the log on"; fi
for file in /etc/taskcrane/images /etc/ssh/authorized_keys.d/worker; do
    installed
    rm "$R$file"
    box "$upgrade"
    wants "upgrade without $file" 1 "install it first"
done
installed
rm -r "$R/home/worker"
P=
box "$upgrade"
wants "upgrade without the account" 1 "install it first"

# An upgrade takes dockerd away, or Docker's installer would do nothing.
docker='as_worker() {
    log as_worker "$@"
    case "$*" in
        "systemctl --user cat docker.service") command cat "$WORKER_HOME"/.config/systemd/user/docker.service{,.d/*.conf} ;;
        rm\ *|test\ *|grep\ *|cat\ *|mkdir\ *|tee\ *|mv\ *) command "$@" ;;
    esac
}
wait_for_socket() { :; }; pgrep() { [[ $* != *detach* ]]; }; uid=1001; install_docker'
for mode in install upgrade; do
    installed
    mkdir -p "$R/home/worker/bin" "$R/home/worker/.config/systemd/user"
    : >"$R/home/worker/.config/systemd/user/docker.service"
    printf '#!/bin/sh\n' >"$R/home/worker/bin/dockerd"
    chmod +x "$R/home/worker/bin/dockerd"
    box "mode=$mode; $docker"
    wants "Docker, $mode" 0 "installing rootless Docker"
    if [ "$mode" = upgrade ]; then
        in_order "Docker, upgrade" "stop docker.service" "bin/dockerd" "daemon-reload" "get.docker.com" \
            "enable --now docker.service"
    elif grep -E 'stop docker|bin/dockerd|get\.docker' "$tmp/calls"; then
        fail "Docker, install: replaced a Docker that is there"
    fi
done

# --- Docker's address pool ----------------------------------------------------

daemon=$R/home/worker/.config/docker/daemon.json
pool='{"default-address-pools":[{"base":"10.201.0.0/16","size":24}]}'
# Docker's installer starts Docker itself, so no restart belongs on top of that.
restarts() { grep -c 'as_worker systemctl --user restart docker.service' "$tmp/calls" || true; }
pool_run() { # MODE: over a worker whose other settings are up to date
    : >"$tmp/calls"
    box "mode=$1; $docker"
    [ "$rc" -eq 0 ] || fail "Docker's pool, $1 (rc $rc): $out"
}
for mode in install upgrade; do
    installed
    mkdir -p "$R/home/worker/bin" "$R/home/worker/.config/systemd/user"
    : >"$R/home/worker/.config/systemd/user/docker.service"
    printf '#!/bin/sh\n' >"$R/home/worker/bin/dockerd"
    chmod +x "$R/home/worker/bin/dockerd"
    pool_run install
    rm -f "$daemon"
    # As an older version left it: everything but the pool.
    pool_run "$mode"
    [ "$(cat "$daemon")" = "$pool" ] || fail "pool, $mode: $(cat "$daemon")"
    if [ "$mode" = upgrade ]; then
        [ "$(restarts)" -eq 0 ] || fail "pool, upgrade: restarted the Docker that its installer had just started"
        in_order "pool, upgrade" "daemon.json" "stop docker.service" "get.docker.com"
    else
        [ "$(restarts)" -eq 1 ] || fail "pool, install: Docker was restarted $(restarts) times, not once"
        in_order "pool, install" "daemon.json" "restart docker.service"
    fi
    [[ $out != *warning* ]] || fail "pool, $mode: $out"
    [ "$(ls -A "${daemon%/*}")" = daemon.json ] || fail "pool, $mode: left $(ls -A "${daemon%/*}")"
    # The next run finds it and stops no job for it.
    pool_run install
    [ "$(cat "$daemon")" = "$pool" ] || fail "pool, $mode, again: $(cat "$daemon")"
    [ "$(restarts)" -eq 0 ] || fail "pool, $mode, again: restarted Docker"
    [[ $out != *warning* ]] || fail "pool, $mode, again: $out"
    # The owner's own file stays, with a word on what it lacks.
    for text in '{"debug":true}' '' '{"default-address-pools":[{"base":"10.9.0.0/16","size":24}]}'; do
        echo "$text" >"$daemon"
        pool_run "$mode"
        [ "$(cat "$daemon")" = "$text" ] || fail "pool, $mode: changed the owner's file: $(cat "$daemon")"
        [ "$(restarts)" -eq 0 ] || fail "pool, $mode: restarted Docker for the owner's file"
        case "$text" in
            *pools*) [[ $out != *warning* ]] || fail "pool, $mode: warned of the owner's own pool: $out" ;;
            *) [[ $out == *"warning: $daemon"* ]] || fail "pool, $mode: no warning for \"$text\": $out" ;;
        esac
    done
    # Nothing is written through a link that leads nowhere.
    ln -sfn missing "$daemon"
    pool_run "$mode"
    [ ! -e "${daemon%/*}/missing" ] || fail "pool, $mode: wrote through a link"
    [[ $out == *"warning: $daemon"* ]] || fail "pool, $mode: no warning for a link: $out"
    # dockerd does not start with a pool in a flag and in the file.
    rm -f "$daemon"
    override=$R/home/worker/.config/systemd/user/docker.service.d/override.conf
    printf '%s\n' '[Service]' 'ExecStart=' \
        'ExecStart=/home/worker/bin/dockerd-rootless.sh --default-address-pool base=10.9.0.0/16,size=24' >"$override"
    pool_run "$mode"
    [ ! -e "$daemon" ] || fail "pool, $mode: written next to the owner's flag"
    [ "$(restarts)" -eq 0 ] || fail "pool, $mode: restarted Docker for the owner's flag"
    [[ $out == *"warning: "*"--default-address-pool"* ]] || fail "pool, $mode: no warning for the flag: $out"
    echo '# no --default-address-pool here' >"$override"
    pool_run "$mode"
    [ "$(cat "$daemon")" = "$pool" ] || fail "pool, $mode: took a comment for the flag"
done

# A first install, and one that finds a unit but no dockerd: Docker's installer leaves a
# running Docker as it is, so that has to stop before the new settings can count.
for unit in no yes; do
    installed
    mkdir -p "$R/home/worker/.config/systemd/user"
    [ "$unit" = no ] || : >"$R/home/worker/.config/systemd/user/docker.service"
    pool_run install
    in_order "Docker, unit: $unit" "taskcrane.conf" "daemon.json" "daemon-reload" "get.docker.com" \
        "enable --now docker.service"
    [ "$(restarts)" -eq 0 ] || fail "Docker, unit: $unit: restarted the Docker that its installer had just started"
    [ "$unit" = no ] || in_order "Docker, no dockerd" "stop docker.service" "get.docker.com"
    grep -qzP '\[Unit\]\nStartLimitIntervalSec=0\n' "$R/home/worker/.config/systemd/user/docker.service.d/taskcrane.conf" ||
        fail "Docker, unit: $unit: systemd may still give up on restarting Docker"
done

# --- Uninstall ----------------------------------------------------------------

uninstall='check_uninstall; uninstall'
present() { [ -e "$R$1" ] || [ -L "$R$1" ]; }
untouched() { # NAME
    local file
    [ ! -s "$tmp/calls" ] || fail "$1: did $(cat "$tmp/calls")"
    for file in "${our_files[@]}"; do present "$file" || fail "$1: removed $file"; done
}
gone() { # NAME
    local file
    for file in "${our_files[@]}" /etc/taskcrane /var/lib/taskcrane /etc/ssh/authorized_keys.d \
        /etc/systemd/system/user@1001.service.d /run/taskcrane-install.lock; do
        if present "$file"; then fail "$1: left $file"; fi
    done
    for file in "${owner_files[@]}"; do present "$file" || fail "$1: removed $file"; done
}

installed
P="worker:x:1001:1001:Someone:$R/home/worker:/bin/sh" G=
box "$uninstall"
wants "uninstall, a foreign account" 1 'a user "worker"'
untouched "uninstall, a foreign account"
P="worker:x:1001:1001:taskcrane worker:$R/home/other:/bin/sh"
box "$uninstall"
wants "uninstall, another home" 1 "home"
untouched "uninstall, another home"
P="worker:x:0:0:taskcrane worker:$R/home/worker:/bin/sh"
box "$uninstall"
wants "uninstall, uid 0" 1 "uid"
untouched "uninstall, uid 0"
P=$ours
box "id() { echo 1000; }; $uninstall"
wants "uninstall, not root" 1 "run it as root"
untouched "uninstall, not root"
mv "$R/home/worker" "$R/home/moved"
ln -s "$R/home/moved" "$R/home/worker"
box "$uninstall"
wants "uninstall, a linked home" 1 "home"
untouched "uninstall, a linked home"

installed
G=worker:x:1001:
printf '%s\n' "70 1001 1001 1001 1001" "71 0 1001 0 0" "72 165536 165536 165536 165536" \
    "73 231071 231071 231071 231071" "74 300009 300009 300009 300009" \
    "75 231072 231072 231072 231072" "76 10010 10010 10010 10010" >>"$tmp/ps"
box "$uninstall"
wants "uninstall" 0 "uidmap"
gone "uninstall"
grep -qxF 'kill -KILL 70 71 72 73 74' "$tmp/calls" || fail "uninstall: $(grep '^kill' "$tmp/calls")"
for file in /etc/subuid /etc/subgid; do
    [ "$(cat "$R$file")" = $'alice:100000:65536\n10011:400000:10' ] || fail "uninstall: $file: $(cat "$R$file")"
done
in_order "uninstall" "authorized_keys.d/worker" "systemctl try-reload-or-restart ssh.service" \
    "loginctl disable-linger worker" "systemctl stop user@1001.service" "cron/crontabs/worker" "kill -KILL" \
    "loginctl disable-linger worker" "systemctl stop user@1001.service" "cron/crontabs/worker" \
    "systemctl disable --now taskcrane-egress-watch.service" "systemctl disable --now taskcrane-egress.service" \
    "delete table inet taskcrane" "rm -rf --one-file-system -- $R/home/worker" "userdel -r worker" "groupdel worker" "99-taskcrane.conf" \
    "systemctl try-reload-or-restart ssh.service" "apparmor_parser -R" \
    "systemctl daemon-reload" "/var/lib/taskcrane"
# A program that a job left in worker's home could hang it.
if grep '^as_worker' "$tmp/calls"; then fail "uninstall: ran something as worker"; fi
P='' G=
: >"$tmp/calls"
box "$uninstall"
wants "uninstall again" 0 "nothing to uninstall"
if grep -v '^rm .*taskcrane-install.lock$' "$tmp/calls"; then fail "uninstall again: did something"; fi
if present /run/taskcrane-install.lock; then fail "uninstall again: left its lock"; fi

# A process that does not go: the filter has to stay.
installed
P=$ours
echo "70 1001 1001 1001 1001" >>"$tmp/ps"
box "STUCK=1; $uninstall"
wants "uninstall, a process stays" 1 "70"
[[ $out == *"safe to run again"* ]] || fail "uninstall, a process stays: $out"
for file in /usr/local/sbin/taskcrane-egress /etc/systemd/system/taskcrane-egress.service /home/worker/work/file; do
    present "$file" || fail "uninstall, a process stays: removed $file"
done
if grep -E '^(nft|userdel|systemctl disable)' "$tmp/calls"; then fail "uninstall, a process stays: went on"; fi
# One that comes back whenever nothing is left ends too, with the filter there.
installed
box "PS_2=80 PS_4=80 PS_6=80 PS_8=80 PS_10=80 PS_12=80 PS_14=80 PS_16=80 PS_18=80 PS_20=80; $uninstall"
wants "uninstall, a process comes back" 1 "80"
present /usr/local/sbin/taskcrane-egress || fail "uninstall, a process comes back: removed the filter"
# One that came back once, after its linger or crontab was set again.
installed
box "PS_2=80; $uninstall"
wants "uninstall, a process came back once" 0 "uidmap"
in_order "uninstall, a process came back once" "disable-linger" "crontabs/worker" "disable-linger" "crontabs/worker" \
    "kill -KILL 80" "disable-linger" "stop user@1001.service" "crontabs/worker" "taskcrane-egress-watch.service"
# A user manager that does not stop is killed.
installed
echo "70 1001 1001 1001 1001" >>"$tmp/ps"
box "systemctl() { log systemctl \"\$@\"; [ \"\$1\" != stop ]; }; $uninstall"
wants "uninstall, the user manager hangs" 0 "uidmap"
in_order "uninstall, the user manager hangs" "stop user@1001.service" "kill -KILL 70" "userdel"
# Not knowing what runs is no better.
installed
box "ps() { return 1; }; $uninstall"
wants "uninstall, ps fails" 1 "safe to run again"
present /usr/local/sbin/taskcrane-egress || fail "uninstall, ps fails: removed the filter"

# The jobs that worker queued with at, before its processes: atd could start one. Only
# those: without its account, a job's line ends with the queue.
installed
echo "70 1001 1001 1001 1001" >>"$tmp/ps"
others=$(printf '%s\tFri Jan  1 12:00:00 2027 %s\n' 1 'a alice' 12 'a worker2' 13 'b notworker' 14 a)
printf '%s\n' "$others" >"$tmp/atq"
printf '%s\tFri Jan  1 12:00:00 2027 %s\n' 2 'a worker' 31 'b worker' 4 '= worker' >>"$tmp/atq"
box "$uninstall"
wants "uninstall removes worker's at jobs" 0 "uidmap"
[ "$(cat "$tmp/atq")" = "$others" ] || fail "uninstall removes worker's at jobs: left $(cat "$tmp/atq")"
in_order "uninstall removes worker's at jobs" "atrm 2 31 4" "kill -KILL 70"
[ "$(grep -c '^atrm' "$tmp/calls")" -eq 1 ] || fail "uninstall removes worker's at jobs: $(grep '^atrm' "$tmp/calls")"
installed
printf '%s\n' "$others" >"$tmp/atq"
box "$uninstall"
wants "uninstall, only others' at jobs" 0 "uidmap"
if grep '^atrm' "$tmp/calls"; then fail "uninstall, only others' at jobs: removed one"; fi
installed
box "unset -f atq atrm; command() { [[ \$* != '-v atq' ]] && builtin command \"\$@\"; }; $uninstall"
wants "uninstall works without atq" 0 "uidmap"
[[ $out != *"at jobs"* ]] || fail "uninstall works without atq: $out"
gone "uninstall works without atq"
# A queue that cannot be read or changed is no reason to leave the worker there.
for broken in 'atq() { return 1; }' 'atrm() { return 1; }'; do
    installed
    printf '2\tFri Jan  1 12:00:00 2027 a worker\n' >"$tmp/atq"
    box "$broken; $uninstall"
    wants "uninstall, $broken" 0 "warning: could not remove all of worker's at jobs"
    gone "uninstall, $broken"
done

# Without the account, atq does not name the user, but the job's file has the uid.
spool=$R/var/spool/cron/atjobs
spooled() {
    installed
    mkdir -p "$spool/folder.1001"
    touch "$spool/a1.1001" "$spool/a2.1002" "$spool/a3.11001" "$spool/.SEQ" "$spool/folder.1001/a4.1001"
}
for P in '' "$ours"; do
    spooled
    echo "70 1001 1001 1001 1001" >>"$tmp/ps"
    # With and without the program: the files can outlive its package.
    box "unset -f atq atrm; command() { [[ \$* != '-v atq' ]] && builtin command \"\$@\"; }; $uninstall"
    wants "uninstall, a job file of the old uid (account: ${P:-gone})" 0 "uninstalled"
    [ ! -e "$spool/a1.1001" ] || fail "a job file of the old uid (account: ${P:-gone}) was left"
    for file in a2.1002 a3.11001 .SEQ folder.1001/a4.1001; do
        [ -e "$spool/$file" ] || fail "a job file of the old uid (account: ${P:-gone}): removed $file"
    done
    in_order "a job file of the old uid" "find $spool" "kill -KILL 70"
done
spooled
P=''
box "find() { return 1; }; $uninstall"
wants "uninstall, the job files cannot be removed" 0 "warning: could not remove worker's at jobs from $spool"
spooled
box "TAKEN=bob:x:1001:1001::/home/bob:/bin/sh; $uninstall"
wants "uninstall, job files of a uid that is taken" 0 "uninstalled"
[ -e "$spool/a1.1001" ] || fail "uninstall, job files of a uid that is taken: removed one"
P=$ours

# A run that broke off is finished by the next one.
installed
box "USERDEL_FAILS=1; $uninstall"
wants "uninstall, userdel fails" 8 "safe to run again"
present /var/lib/taskcrane || fail "uninstall, userdel fails: removed the state"
box "$uninstall"
wants "uninstall after a failure" 0 "uidmap"
gone "uninstall after a failure"

# The home cannot be removed: the account stays, so that the next run goes on.
installed
box "RM_FAILS=1; $uninstall"
wants "uninstall, the home stays" 1 "safe to run again"
if grep '^userdel' "$tmp/calls"; then fail "uninstall, the home stays: removed the account"; fi
grep -q '^worker:' "$R/etc/subuid" || fail "uninstall, the home stays: removed the subordinate ids"
box "$uninstall"
wants "uninstall after the home stayed" 0 "uidmap"
gone "uninstall after the home stayed"
# Never through a link.
installed
mv "$R/home/worker" "$R/home/moved"
ln -s "$R/home/moved" "$R/home/worker"
box "uid=1001; remove_account"
wants "remove_account, a linked home" 1 "link"
present /home/moved/work/file || fail "remove_account, a linked home: followed it"
if grep '^userdel' "$tmp/calls"; then fail "remove_account, a linked home: removed the account"; fi

# The account is gone, the rest is not. A home or group that is there now may be
# somebody else's.
installed
P='' G=worker:x:1001:
box "$uninstall"
wants "uninstall without the account" 0 "$R/home/worker"
[[ $out == *'group "worker"'* ]] || fail "uninstall without the account: $out"
present /home/worker/work/file || fail "uninstall without the account: removed the home"
if grep -E '^(userdel|groupdel|kill|loginctl)' "$tmp/calls"; then fail "uninstall without the account: went for one"; fi
rm -r "$R/home/worker"
gone "uninstall without the account"

# The account is gone, but what it ran is not: the uid is in a folder's name.
installed
old_processes() {
    printf '%s\n' "70 1001 1001 1001 1001" "72 165536 165536 165536 165536" "77 1002 1002 1002 1002" >>"$tmp/ps"
}
old_processes
box "STUCK=1; $uninstall"
wants "uninstall, a process without its account stays" 1 "70 72"
present /usr/local/sbin/taskcrane-egress || fail "uninstall, a process without its account stays: removed the filter"
: >"$tmp/calls"
box "$uninstall"
wants "uninstall, a process without its account" 0 "left $R/home/worker"
in_order "uninstall, a process without its account" "systemctl stop user@1001.service" "kill -KILL 70 72" \
    "taskcrane-egress-watch.service"
if grep -E '^(userdel|groupdel|loginctl)' "$tmp/calls"; then fail "uninstall, a process without its account: went for one"; fi
present /home/worker/work/file || fail "uninstall, a process without its account: removed the home"
# Not when the uid is somebody else's now, or when the name holds no uid.
installed
old_processes
box "TAKEN=bob:x:1001:1001::/home/bob:/bin/sh; $uninstall"
wants "uninstall, the uid is taken" 0 "1001"
if grep -E '^(kill|systemctl stop)' "$tmp/calls"; then fail "uninstall, the uid is taken: stopped something"; fi
installed
old_processes
mv "$R/etc/systemd/system/user@1001.service.d" "$R/etc/systemd/system/user@0.service.d"
for name in 01001 1001x '' 1001@1001; do
    cp -r "$R/etc/systemd/system/user@0.service.d" "$R/etc/systemd/system/user@$name.service.d"
done
box "$uninstall"
wants "uninstall, no uid in the name" 0 "uidmap"
if grep -E '^(kill|systemctl stop)' "$tmp/calls"; then fail "uninstall, no uid in the name: stopped something"; fi

# --- The remembered id range ----------------------------------------------------

# create_user notes worker's range, in an install and in an upgrade.
range_noted() { # NAME WANT SUBUID-LINES...
    local name=$1 want=$2
    shift 2
    installed
    printf '%s\n' "$@" >"$R/etc/subuid"
    box 'id() { echo 1001; }; passwd() { :; }
        usermod() { echo "worker:${2%-*}:65536" >>"$R/etc/subuid"; }
        R='"$R"'; create_user'
    wants "$name" 0 ""
    [ "$(cat "$R/var/lib/taskcrane/id-range")" = "$want" ] || fail "$name: $(cat "$R/var/lib/taskcrane/id-range")"
}
range_noted "range, by name" "165536 65536" alice:100000:65536 worker:165536:65536
range_noted "range, by uid" "300000 70000" 10011:400000:10 1001:300000:70000
range_noted "range, a new one" "165536 65536" alice:100000:65536

# range_kills NAME WANT RANGE SUBUID-LINES...: the account is gone, worker's line too.
range_kills() {
    local name=$1 want=$2 range=$3
    shift 3
    installed
    printf '%s\n' "$@" >"$R/etc/subuid"
    printf '%s\n' "$range" >"$R/var/lib/taskcrane/id-range"
    printf '%s\n' "70 1001 1001 1001 1001" "72 165536 165536 165536 165536" \
        "73 231071 231071 231071 231071" "75 231072 231072 231072 231072" \
        "78 5 5 5 5" "79 500005 500005 500005 500005" >>"$tmp/ps"
    box "$uninstall"
    wants "$name" 0 "uninstalled"
    grep -qxF "kill -KILL $want" "$tmp/calls" || fail "$name: $(grep '^kill' "$tmp/calls")"
    [ "$(grep -c '^kill' "$tmp/calls")" -eq 1 ] || fail "$name: $(grep '^kill' "$tmp/calls")"
    # Once, and only for a good range that is somebody else's now.
    warnings=0
    [[ $want != 70 || $range != "165536 65536" ]] || warnings=1
    [ "$(grep -c 'warning: .*ids 165536 to 231071.*left.*alone' <<<"$out")" -eq "$warnings" ] ||
        fail "$name: want $warnings warning(s) of the range: $out"
}
P='' G=''
others=(alice:100000:65536 bob:231072:65536)
range_kills "the remembered range" "70 72 73" "165536 65536" "${others[@]}"
range_kills "the remembered range, no other user" "70 72 73" "165536 65536" ""
for line in bob:165536:65536 bob:231071:10 bob:100000:65537 bob:170000:1 bob:1:4000000000 1002:165536:65536; do
    range_kills "the remembered range is $line now" 70 "165536 65536" alice:100000:65536 "$line"
done
OTHER="carol:x:170000:170000::/home/carol:/bin/sh"
export OTHER
range_kills "the remembered range holds another account" 70 "165536 65536" "${others[@]}"
unset OTHER
# One that only a question for its uid finds.
export HIDDEN=165536
range_kills "the remembered range holds a hidden account" 70 "165536 65536" "${others[@]}"
HIDDEN=170000
range_kills "a hidden account that runs nothing" "70 72 73" "165536 65536" "${others[@]}"
# Any of a process's uids counts. When that process has ended, the range is still not ours.
installed
printf '%s\n' "${others[@]}" >"$R/etc/subuid"
echo "165536 65536" >"$R/var/lib/taskcrane/id-range"
printf '%s\n' "70 1001 1001 1001 1001" "73 231071 231071 231071 231071" "90 0 170000 0 0" >>"$tmp/ps"
box "kill() { log kill \"\$@\"; sed -i -E '/^(70|90) /d' \"\$tmp/ps\"; }; $uninstall"
wants "a hidden account's process ends" 0 "uninstalled"
[ "$(grep '^kill' "$tmp/calls")" = "kill -KILL 70" ] || fail "a hidden account's process ends: $(grep '^kill' "$tmp/calls")"
unset HIDDEN
for range in x "" 165536 "165536 0" "0 65536" "-1 300000" "165536 -1" "165536 65536 1" "165536 65536x" \
    "165536.5 65536" "0165536 65536" "165536:65536" "1 99999999999" $'165536 65536\n1 10'; do
    range_kills "a malformed range \"$range\"" 70 "$range" "${others[@]}"
done
# The line in /etc/subuid is the truth while there is one.
range_kills "a stale range" "70 72 73" "500000 10" "${others[0]}" worker:165536:65536
range_kills "a stale range, a line with the uid" "70 72 73" "500000 10" "${others[0]}" 1001:165536:65536
range_kills "a stale range, a broken line" 70 "500000 10" "${others[0]}" worker:x:65536
# The account is there, its line is not.
P=$ours
range_kills "the remembered range, with the account" "70 72 73" "165536 65536" "${others[@]}"

# --- A system Docker's containers -----------------------------------------------

# Without the account, a container of the machine's own Docker may use the old uid.
id64=$(printf 'a%.0s' {1..64})
cgroup() { # PID LINES...
    mkdir -p "$tmp/proc/$1"
    printf '%s\n' "${@:2}" >"$tmp/proc/$1/cgroup"
}
in_docker() {
    local pid
    installed
    for pid in 70 81 82 83 84 85 86 87 88; do echo "$pid 1001 1001 1001 1001" >>"$tmp/ps"; done
    cgroup 70 "0::/user.slice/user-1001.slice/session-1.scope"
    cgroup 81 "0::/system.slice/docker-$id64.scope"
    cgroup 82 "0::/docker/$id64"
    cgroup 83 "12:pids:/docker/$id64" "1:name=systemd:/docker/$id64"
    # Worker's own Docker, and names that only look like the system's.
    cgroup 84 "0::/user.slice/user-1001.slice/user@1001.service/user.slice/docker-$id64.scope"
    cgroup 85 "0::/user.slice/user-1001.slice/user@1001.service/app.slice/docker.service/docker/$id64"
    cgroup 86 "0::/system.slice/docker.service"
    cgroup 87 "0::/user.slice/user-1001.slice/user@1001.service/system.slice/docker-$id64.scope"
    # 88 has no cgroup file: it has ended.
}
P='' G=''
in_docker
box "$uninstall"
wants "a system Docker's container" 0 "uninstalled"
grep -qxF 'kill -KILL 70 84 85 86 87 88' "$tmp/calls" || fail "a system Docker's container: $(grep '^kill' "$tmp/calls")"
if present /usr/local/sbin/taskcrane-egress; then fail "a system Docker's container: left the filter"; fi
for pid in 81 82 83; do grep -q "^$pid " "$tmp/ps" || fail "a system Docker's container: killed $pid"; done
# With the account, the uid is worker's: nothing is spared.
P=$ours
in_docker
box "$uninstall"
wants "a system Docker's container, with the account" 0 "uninstalled"
grep -qxF 'kill -KILL 70 81 82 83 84 85 86 87 88' "$tmp/calls" ||
    fail "a system Docker's container, with the account: $(grep '^kill' "$tmp/calls")"

# An install that failed at its packages.
installed
rm -r "$R" "$tmp/sshd"
mkdir -p "$R/run" "$R/var/lib/taskcrane"
P='' G=''
box "systemctl() { [ \"\$1\" = daemon-reload ]; }; $uninstall"
wants "uninstall after a failed apt" 0 "uidmap"
if present /var/lib/taskcrane; then fail "uninstall after a failed apt: left the state"; fi

# --- ssh login lists ----------------------------------------------------------

login() { # SSHD-CONFIG-LINES...
    printf '#!/bin/sh\ncat <<"EOT"\nport 22\n%s\nEOT\n' "$(printf '%s\n' "$@")" >"$tmp/sshd"
    chmod +x "$tmp/sshd"
    # From /, like install.sh: a pattern must not turn into file names there.
    step 'cd /; id() { echo "worker docker"; }; warn_login_lists'
}
login "passwordauthentication no"
wants "no lists" 0 ""
login "allowusers carol" "allowusers bob"
wants "AllowUsers without worker" 0 "AllowUsers"
login "allowusers carol" "allowusers worker"
wants "AllowUsers with worker" 0 ""
for pattern in 'work*' 'w?rker' '*' 'worker@192.0.2.*' 'carol worker'; do
    login "allowusers $pattern"
    wants "AllowUsers $pattern" 0 ""
done
login "allowusers workers"
wants "AllowUsers workers" 0 "AllowUsers"
login "allowgroups sudo" "allowgroups ssh-*"
wants "AllowGroups without worker's" 0 "AllowGroups"
login "allowgroups sudo" "allowgroups dock*"
wants "AllowGroups with one of worker's" 0 ""
login "allowusers worker" "allowgroups sudo"
wants "AllowUsers with, AllowGroups without" 0 "AllowGroups"
[[ $out != *AllowUsers* ]] || fail "AllowUsers with worker: $out"

# --- as_worker ----------------------------------------------------------------

# The caller's own proxy settings would show up in what is checked here.
unset http_proxy https_proxy no_proxy
step 'runuser() { shift 3; "$@"; }
export XDG_CONFIG_HOME=/x DOCKER_CONTEXT=x BASH_ENV=/x LD_PRELOAD= SECRET=x
uid=1001; as_worker env | cut -d= -f1 | sort | tr "\n" " "'
wants "as_worker" 0 "DBUS_SESSION_BUS_ADDRESS DOCKER_HOST HOME LOGNAME PATH USER XDG_RUNTIME_DIR "
[ "$out" = "DBUS_SESSION_BUS_ADDRESS DOCKER_HOST HOME LOGNAME PATH USER XDG_RUNTIME_DIR " ] || fail "as_worker passes on: $out"
# The three proxy settings, each only when it is set.
step 'runuser() { shift 3; "$@"; }
export http_proxy=http://proxy.example:3128 no_proxy="a, b" https_proxy=
uid=1001; as_worker env | grep -i proxy | sort'
wants "as_worker with a proxy" 0 "http_proxy=http://proxy.example:3128"
[ "$out" = $'http_proxy=http://proxy.example:3128\nno_proxy=a, b' ] || fail "as_worker with a proxy: $out"
# What it starts can outlive the install, so it must not hold the lock.
step 'runuser() { shift 3; "$@"; }
LOCK_FILE=$tmp/lock uid=1001; take_run_lock
as_worker bash -c "if [ -e /dev/fd/9 ]; then echo inherited; else echo closed; fi"'
wants "the lock in as_worker" 0 "closed"
# A session of its own, with the exit status and stdin as without one. The second
# runuser starts it as the leader of a process group, where setsid has to fork.
for runuser in 'shift 3; "$@"' 'shift 3; setsid "$@"'; do
    step "runuser() { $runuser; }"'
uid=1001; read -r _ _ _ _ _ mine _ </proc/$$/stat
echo sent | as_worker bash -c "read -r line; read -r _ _ _ _ _ sid _ </proc/\$\$/stat
    [ \$sid = $mine ] || echo \"own session, \$line\"; exit 7"'
    wants "as_worker's session ($runuser)" 7 "own session, sent"
done
# Stdin that is not a pipe.
echo file >"$tmp/stdin"
step 'runuser() { shift 3; "$@"; }
uid=1001; as_worker cat <<<string; as_worker cat <"$tmp/stdin"'
wants "as_worker's stdin" 0 $'string\nfile'
# Ctrl-C on a terminal, and a TERM to install.sh alone, stop the command with all of
# its session, and then install.sh: also where a failed command only warns.
cat >"$tmp/on-terminal.py" <<'EOF'
import os, pty, select, signal, sys, time

pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", sys.argv[2]])
out = b""
while b"up" not in out:
    out += os.read(fd, 1024)
if sys.argv[1] == "INT":
    os.write(fd, b"\x03")
else:
    os.kill(pid, signal.SIGTERM)
for _ in range(100):
    done, status = os.waitpid(pid, os.WNOHANG)
    if done:
        break
    time.sleep(0.1)
else:
    sys.exit("still running after 10 seconds")
try:
    # Something that is left keeps the terminal open.
    while select.select([fd], [], [], 0.5)[0]:
        out += os.read(fd, 1024)
except OSError:
    pass
print(out.decode(), "status", os.waitstatus_to_exitcode(status))
EOF
for signal in INT TERM; do
    for command in \
        'as_worker bash -c "sleep 61.$mark & echo up; timeout 60 sleep 62.$mark" </dev/null || echo went on' \
        'as_worker bash -c "echo up; sleep 61.$mark | sh" </dev/null; echo went on' \
        'if as_worker bash -c "echo up >&2; sleep 61.$mark" | grep x; then :; fi; echo went on'; do
        # A TERM to install.sh alone does not reach a command in a pipe.
        [[ $signal != TERM || $command != if* ]] || continue
        rc=0
        out=$(LIB=$lib mark=$$ python3 "$tmp/on-terminal.py" "$signal" '. "$LIB"
runuser() { shift 3; "$@"; }
trap "echo cleaned up" EXIT
uid=1001; '"$command" 2>&1 </dev/null) || rc=$?
        want=-2
        [ "$signal" = INT ] || want=-15
        if [ "$rc" -ne 0 ] || [[ $out != *"cleaned up"*"status $want" ]] || [[ $out == *"went on"* ]]; then
            fail "$signal during $command: exit $rc, got: $out"
        fi
        if pkill -KILL -f "^sleep 6[12]\.$$\$"; then fail "$signal during $command left a process"; fi
    done
done
# The same for a signal to all of install.sh's process group, where the step runs in
# a subshell that can outlive install.sh. The rest of the caller's session stays. All
# of it is in a session made for the test, and only the group in it is signalled.
cat >"$tmp/login.py" <<'EOF'
import os, signal, subprocess, sys, time

name, code, up, mark = sys.argv[1:]
os.setsid()
other = subprocess.Popen(["sleep", "63." + mark], process_group=0)
install = subprocess.Popen(["bash", "-c", code], process_group=0)
def wait_until(what, check):
    for _ in range(100):
        if check():
            return
        time.sleep(0.1)
    print("after 10 seconds, not", what, flush=True)
wait_until("started", lambda: os.path.exists(up))
os.killpg(install.pid, getattr(signal, "SIG" + name))
# At once, as a login shell does; the alarm ends a wait that takes too long.
signal.alarm(20)
install.wait()
signal.alarm(0)
step = ["pgrep", "-f", rf"^sleep 6[12]\.{mark}$"]
wait_until("stopped", lambda: subprocess.run(step, stdout=subprocess.DEVNULL).returncode)
print("status", install.returncode, "other", other.poll(), flush=True)
other.kill()
EOF
for signal in INT TERM HUP; do
    for command in \
        'x=$(as_worker bash -c ": >\"$up\"; sleep 61.$mark | sh" || true)' \
        'if grep -q x <<<"$(as_worker bash -c ": >\"$up\"; sleep 61.$mark" || true)"; then :; fi' \
        'if as_worker bash -c ": >\"$up\"; sleep 61.$mark" | grep x; then :; fi' \
        'as_worker bash -c ": >\"$up\"; sleep 61.$mark & sleep 62.$mark" </dev/null || true'; do
        rm -f "$tmp/up"
        rc=0
        # As runuser does, the stub outlives the signal; the command gets it as usual.
        out=$(LIB=$lib up=$tmp/up mark=$$ python3 "$tmp/login.py" "$signal" '. "$LIB"
runuser() { trap : INT TERM HUP; shift 3; "$@"; }
uid=1001; '"$command; echo went on" "$tmp/up" "$$" 2>/dev/null </dev/null) || rc=$?
        want=-$(kill -l "$signal")
        [ "$rc" -eq 0 ] && [ "$out" = "status $want other None" ] ||
            fail "$signal to the group during $command: exit $rc, got: $out"
        if pkill -KILL -f "^sleep 6[123]\.$$\$"; then fail "$signal to the group during $command left a process"; fi
    done
done
# The system's programs come before those in worker's home, which are still found.
mkdir -p "$tmp/planted/bin"
for name in cat tc-only-here; do printf '#!/bin/sh\necho planted\n' >"$tmp/planted/bin/$name"; done
chmod +x "$tmp/planted/bin/cat" "$tmp/planted/bin/tc-only-here"
step 'runuser() { shift 3; "$@"; }
WORKER_HOME=$tmp/planted uid=1001; echo system | as_worker cat; as_worker tc-only-here'
wants "as_worker with a planted program" 0 "system"
[ "$out" = $'system\nplanted' ] || fail "as_worker with a planted program: $out"

# The images are pulled with the rootless Docker if it is there.
pull='as_worker() { case "$1" in test) "$@" ;; *) echo "$*" >>"$tmp/pulled" ;; esac; }
WORKER_HOME=$tmp/planted IMAGE_LIST=$tmp/pull-images; pull_images'
echo example.com/a:1 >"$tmp/pull-images"
for docker in docker "$tmp/planted/bin/docker"; do
    : >"$tmp/pulled"
    step "$pull"
    wants "pull with $docker" 0 "pulling example.com/a:1"
    [ "$(cat "$tmp/pulled")" = "timeout 600 $docker pull --quiet example.com/a:1" ] ||
        fail "pull with $docker: $(cat "$tmp/pulled")"
    # For the second round.
    cp "$tmp/planted/bin/cat" "$tmp/planted/bin/docker"
done

if [ "$fails" -ne 0 ]; then
    echo "$fails install step check(s) failed"
    exit 1
fi
echo "all install step checks passed"
