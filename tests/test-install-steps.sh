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
sed -e '/^# --- Main -/,$d' -e "s#/usr/sbin/sshd#$tmp/sshd#" "$root/install.sh" >"$lib"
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

files='install() { echo "$*" >>"$tmp/installed"; }; src=/src IMAGE_LIST=$tmp/images; install_files; cat "$tmp/images"'
image=$(sed -n 's/^JOB_IMAGE=//p' "$root/install.sh")
step "$files"
wants "a new image list" 0 "$image"
[[ $out != *warning* ]] || fail "a new image list: $out"
grep -q ' /etc/modules-load.d/taskcrane.conf$' "$tmp/installed" || fail "modules file: $(cat "$tmp/installed")"
if grep -q ' /etc/modules-load.d/nf_tables.conf$' "$tmp/installed"; then fail "takes the name nf_tables.conf"; fi
step "$files"
[[ $out != *warning* ]] || fail "an unchanged image list: $out"
echo example.com/other:1 >"$tmp/images"
step "$files"
wants "an older image list" 0 "warning: $tmp/images"
[[ $out == *$'\n'example.com/other:1 && $out == *"$image"* ]] || fail "an older image list was changed, or the image is not named: $out"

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

if [ "$fails" -ne 0 ]; then
    echo "$fails install step check(s) failed"
    exit 1
fi
echo "all install step checks passed"
