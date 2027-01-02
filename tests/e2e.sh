#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Installs v0.1.0 on this machine (this checkout on arm64, which v0.1.0 refuses),
# upgrades it to this checkout and uninstalls it; then installs this checkout,
# runs jobs on it over ssh with the client, and uninstalls it again. It runs
# install.sh with sudo, so it changes the machine: it is for a throwaway one, such
# as a GitHub Actions Ubuntu runner, and refuses to start unless CI=true.
# Run: bash tests/e2e.sh
set -euo pipefail

die() {
    echo "e2e.sh: $*" >&2
    exit 1
}
[ "${CI:-}" = true ] || die "this installs a worker on this machine; only for a throwaway one (CI=true)"

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
web=
cleanup() {
    [ -z "$web" ] || kill "$web" || true
    # The server in the namespace runs as root.
    sudo ip netns pids tc-lan 2>/dev/null | xargs -r sudo kill || true
    rm -rf -- "$tmp"
}
trap cleanup EXIT
# Older files are not worker's: the runner's image may hold some with its uid.
touch "$tmp/stamp"

ssh-keygen -q -t ed25519 -N '' -C e2e -f "$tmp/key"

# Docker's own log says why it did not start; install.sh cannot show it.
docker_log() {
    sudo journalctl --no-pager -n 80 _UID="$(id -u worker)" || true
}

# GitHub's runner images set XDG_* for the runner user in /etc/environment,
# which PAM gives to every user, worker included. A normal machine does not.
grep '^XDG_' /etc/environment || true
sudo sed -i '/^XDG_/d' /etc/environment

# A normal Ubuntu lets only programs with an AppArmor profile make user
# namespaces; GitHub's runner images turn that off.
restrict=kernel.apparmor_restrict_unprivileged_userns
sudo sysctl -w "$restrict=1"

worker_docker() {
    local uid
    uid=$(id -u worker)
    (cd / && sudo runuser -u worker -- env HOME=/home/worker \
        DOCKER_HOST="unix:///run/user/$uid/docker.sock" \
        /home/worker/bin/docker "$@")
}
containers() { worker_docker ps -aq --filter label=taskcrane-session; }
networks() { worker_docker network ls -q --filter "label=taskcrane-session${1:+=$1}"; } # [SESSION]
# A session's network comes from the pool that install.sh gives Docker, which has
# room for many more than Docker's own.
in_pool() { # SESSION WHEN
    local subnet
    subnet=$(worker_docker network inspect -f '{{(index .IPAM.Config 0).Subnet}}' "tc-$1") ||
        die "$2: the session has no network"
    [[ $subnet == 10.201.*/24 ]] || die "$2: the session's network is $subnet"
}
as_worker() { (cd / && sudo runuser -u worker -- "$@"); }

# --- Uninstall ----------------------------------------------------------------

PACKAGES=()
eval "$(sed -n '/^PACKAGES=(/,/)$/p' "$root/install.sh")"
[ "${#PACKAGES[@]}" -gt 0 ] || die "no package list in install.sh"

# Sets the ids of worker, which cannot be asked for after the uninstall.
note_worker() {
    old_uid=$(id -u worker)
    old_gid=$(id -g worker)
    read -r sub_first sub_count < <(awk -F: '$1 == "worker" { print $2, $3 }' /etc/subuid)
    read -r subg_first subg_count < <(awk -F: '$1 == "worker" { print $2, $3 }' /etc/subgid)
}
# Files of worker, or of the subordinate ids that its containers use, that were
# made or changed since this script started.
owned_by_worker() {
    # A file of another program may vanish while find looks at it.
    sudo find /tmp /var /run /etc /usr/local /home -xdev -cnewer "$tmp/stamp" \( \
        -uid "$old_uid" -o -gid "$old_gid" \
        -o -uid "+$((sub_first - 1))" -uid "-$((sub_first + sub_count))" \
        -o -gid "+$((subg_first - 1))" -gid "-$((subg_first + subg_count))" \) -print || true
}
worker_processes() {
    ps -e -o pid=,ruid=,euid=,suid=,fsuid=,args= |
        awk -v uid="$old_uid" -v first="$sub_first" -v count="$sub_count" \
            '{ for (i = 2; i <= 5; i++) if ($i == uid || ($i >= first && $i < first + count)) { print; next } }'
}
profile_loaded() {
    sudo grep -F '/home/worker/bin/rootlesskit ' /sys/kernel/security/apparmor/profiles >/dev/null
}

# Uninstalls while a job runs, and checks that only the apt packages are left.
uninstall_and_check() {
    local session job path left unit pkg out
    note_worker
    # So that the checks below can fail.
    profile_loaded || die "the AppArmor profile is not loaded before the uninstall"
    [[ $(owned_by_worker) == */home/worker/* ]] || die "no file of worker is found before the uninstall"

    session=$(client begin)
    client exec "$session" -- sleep 600 >/dev/null 2>&1 &
    job=$!
    for _ in $(seq 1 60); do
        [ -z "$(containers)" ] || break
        sleep 1
    done
    [ -n "$(containers)" ] || die "the job to uninstall under did not start"
    # A process of a subordinate uid that Docker's own stop does not reach.
    sudo setpriv --reuid="$sub_first" --regid="$subg_first" --clear-groups sleep 601 >/dev/null 2>&1 &
    for _ in $(seq 1 10); do
        left=$(worker_processes)
        [[ $left != *'sleep 601'* ]] || break
        sleep 1
    done
    [[ $left == *'sleep 601'* ]] || die "no process of a subordinate uid to test with"
    if command -v crontab >/dev/null; then
        echo '@reboot true' | sudo crontab -u worker -
    else
        echo "no crontab here: its removal is not tested"
    fi

    sudo "$root/install.sh" --uninstall || die "uninstall failed"
    wait "$job" || true

    left=$(worker_processes)
    [ -z "$left" ] || die "processes left after uninstall: $left"
    # logind removes this a little after the user's last process.
    for _ in $(seq 1 60); do
        [ -e "/run/user/$old_uid" ] || break
        sleep 1
    done
    if getent passwd worker >/dev/null; then die "the account is left after uninstall"; fi
    if getent group worker >/dev/null; then die "the group is left after uninstall"; fi
    if grep -E "^(worker|$old_uid):" /etc/subuid /etc/subgid; then die "subordinate ids are left after uninstall"; fi
    for path in /home/worker "/run/user/$old_uid" \
        /etc/ssh/authorized_keys.d/worker /etc/ssh/authorized_keys.d/worker.new \
        /etc/ssh/sshd_config.d/99-taskcrane.conf \
        /usr/local/bin/taskcrane-shell /usr/local/bin/taskcrane-reap /usr/local/sbin/taskcrane-egress \
        /etc/systemd/user/taskcrane-reap.service /etc/systemd/user/taskcrane-reap.timer \
        /etc/systemd/system/taskcrane-egress.service /etc/systemd/system/taskcrane-egress-watch.service \
        /etc/systemd/system/multi-user.target.wants/taskcrane-egress.service \
        /etc/systemd/system/multi-user.target.wants/taskcrane-egress-watch.service \
        "/etc/systemd/system/user@$old_uid.service.d" \
        /etc/modules-load.d/taskcrane.conf /etc/apparmor.d/home.worker.bin.rootlesskit \
        /etc/taskcrane /var/lib/taskcrane \
        /var/lib/systemd/linger/worker /var/spool/cron/crontabs/worker \
        /run/taskcrane-egress.lock /run/taskcrane-install.lock /run/taskcrane-install.running; do
        # With sudo: not every folder on the way can be read without it.
        if sudo test -e "$path" || sudo test -L "$path"; then die "$path is left after uninstall"; fi
    done
    if profile_loaded; then die "the AppArmor profile is still loaded after uninstall"; fi
    out=$(sudo nft list tables)
    [[ $out != *taskcrane* ]] || die "the nft table is left after uninstall"
    left=$(systemctl list-unit-files --no-legend 'taskcrane*' || true)
    [ -z "$left" ] || die "units left after uninstall: $left"
    for unit in taskcrane-egress.service taskcrane-egress-watch.service "user@$old_uid.service"; do
        if systemctl is-active --quiet "$unit"; then die "$unit still runs after uninstall"; fi
    done
    left=$(owned_by_worker)
    [ -z "$left" ] || die "files of worker's ids left after uninstall: $left"
    for pkg in "${PACKAGES[@]}"; do
        [ "$(dpkg-query -W -f='${db:Status-Status}' "$pkg")" = installed ] ||
            die "uninstall removed the package $pkg"
    done
    sudo /usr/sbin/sshd -t || die "sshd's settings are broken after uninstall"

    out=$(sudo "$root/install.sh" --uninstall) || die "a second uninstall failed"
    [[ $out == *'nothing to uninstall'* ]] || die "a second uninstall: $out"
}

# --- Upgrade from the first release -------------------------------------------

machine=$(uname -m)
if [ "$machine" = aarch64 ]; then
    old=$root
else
    old=$tmp/old
    git -C "$root" fetch --depth 1 https://github.com/modem7/taskcrane tag v0.1.0
    mkdir "$old"
    git -C "$root" archive v0.1.0 | tar -x -C "$old"
fi
sudo "$old/install.sh" --key "$tmp/key.pub" --allow-lan || { docker_log; die "install of the old version failed"; }

# install.sh reloads sshd but does not start it.
sudo systemctl start ssh.service

# The alias "tc", in a config of our own so that ~/.ssh is left alone. The host
# key is read from the file, so it is pinned without trusting the connection.
echo "localhost $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)" >"$tmp/known_hosts"
cat >"$tmp/ssh_config" <<EOF
Host tc
    HostName localhost
    User worker
    IdentityFile $tmp/key
    IdentitiesOnly yes
    UserKnownHostsFile $tmp/known_hosts
    StrictHostKeyChecking yes
EOF
printf '#!/bin/sh\nexec ssh -F "%s" "$@"\n' "$tmp/ssh_config" >"$tmp/ssh"
chmod +x "$tmp/ssh"

export LINUX_RUN_SSH=$tmp/ssh LINUX_RUN_HOST=tc
unset LINUX_RUN_BACKEND LINUX_RUN_IMAGE LINUX_RUN_TIMEOUT LINUX_RUN_CACHE
client() { python3 "$root/client/linux_run.py" "$@"; }

# What an owner adds, which an upgrade has to keep.
echo busybox:1.37 | sudo tee -a /etc/taskcrane/images >/dev/null
echo 192.0.2.7 | sudo tee -a /etc/taskcrane/egress-allow >/dev/null
sudo touch /etc/taskcrane/egress-log
cp /etc/ssh/authorized_keys.d/worker "$tmp/keys.before"
# The upgrade puts its own job image in the place of the old one.
job_image() { sed -n 's/^JOB_IMAGE=//p' "$1/install.sh"; }
sed "s#^$(job_image "$old")\$#$(job_image "$root")#" /etc/taskcrane/images >"$tmp/images.want"
cp /etc/taskcrane/egress-allow "$tmp/allow.before"
# When the file was made: a download keeps the time of its content.
dockerd_made() { sudo stat -c %z /home/worker/bin/dockerd; }
made=$(dockerd_made)
# A session that goes on after the upgrade.
old_session=$("$tmp/ssh" tc begin)
status=$("$tmp/ssh" tc status)
if [ "$machine" != aarch64 ] && grep '^release=' <<<"$status"; then die "v0.1.0 reports a release, so the upgrade check proves nothing"; fi

# Programs in worker's own folder do not stand in for the system's. Each notes its
# use and then does its work. Only names that Docker's own scripts do not use.
planted=(tee timeout sha256sum flock df curl)
for name in "${planted[@]}"; do
    # shellcheck disable=SC2016
    printf '#!/bin/sh\necho %s >>/home/worker/tc-e2e-planted\nPATH=/usr/bin:/bin exec %s "$@"\n' "$name" "$name" |
        as_worker tee "/home/worker/bin/$name" >/dev/null
    as_worker chmod 755 "/home/worker/bin/$name"
done
planted_ran() { as_worker cat /home/worker/tc-e2e-planted 2>/dev/null; }
# The old release's reaper timer looks in ~/bin first; the upgrade enables it again.
as_worker env XDG_RUNTIME_DIR="/run/user/$(id -u worker)" systemctl --user stop taskcrane-reap.timer || true
# So that the check below can fail.
as_worker /home/worker/bin/df / >/dev/null
[ "$(planted_ran)" = df ] || die "a planted program does not note its use"
as_worker rm /home/worker/tc-e2e-planted

sudo "$root/install.sh" --upgrade || { docker_log; die "upgrade failed"; }
cmp "$tmp/keys.before" /etc/ssh/authorized_keys.d/worker || die "upgrade changed the key file"
cmp "$tmp/images.want" /etc/taskcrane/images || die "upgrade: the image list is not as it should be"
cmp "$tmp/allow.before" /etc/taskcrane/egress-allow || die "upgrade changed the allow list"
[ "$(cat /etc/taskcrane/egress)" = open ] || die "upgrade turned the filter on"
[ -f /etc/taskcrane/egress-log ] || die "upgrade turned the log of blocked connections off"
[ "$(dockerd_made)" != "$made" ] || die "upgrade did not reinstall rootless Docker"
release=$(sed -n 's/^RELEASE=//p' "$root/install.sh")
status=$("$tmp/ssh" tc status)
echo "$status"
case $machine in aarch64) expected=arm64 ;; *) expected=amd64 ;; esac
for line in "release=$release" "arch=$expected" firstboot=done docker=ok egress=open; do
    grep -xF "$line" <<<"$status" >/dev/null || die "status after the upgrade lacks $line"
done
worker_docker image inspect busybox:1.37 >/dev/null || die "upgrade did not pull the owner's image"

mkdir "$tmp/src"
echo sent >"$tmp/src/in.txt"
id=$(client begin)
client put "$id" --src "$tmp/src"
[ "$(client exec "$id" -- cat in.txt)" = sent ] || die "no job runs after the upgrade"
in_pool "$id" "after the upgrade"
client end "$id"
client put "$old_session" --src "$tmp/src"
[ "$(client exec "$old_session" -- cat in.txt)" = sent ] || die "no job runs in a session from before the upgrade"
client end "$old_session"
(cd / && sudo runuser -u worker -- env HOME=/home/worker /usr/local/bin/taskcrane-reap) || die "the reaper failed after the upgrade"
ran=$(planted_ran) || true
[ -z "$ran" ] || die "ran programs from worker's own folder: $ran"
for name in "${planted[@]}"; do as_worker rm "/home/worker/bin/$name"; done

# install.sh's own as_worker, with the real sudo and runuser: a session of its own,
# and the exit status, stdin and output of the command.
rc=0
# For the shells that it starts to expand.
# shellcheck disable=SC2016
got=$(cd / && echo sent | sudo bash -c "WORKER_HOME=/home/worker uid=$(id -u worker)
$(sed -n '/^as_worker() {/,/^}/p' "$root/install.sh")"'
read -r _ _ _ _ _ mine _ </proc/$$/stat
as_worker bash -c "read -r line; read -r _ _ _ _ _ sid _ </proc/\$\$/stat
    [ \$sid = $mine ] || echo \"\$(id -un), own session, \$line\"; exit 7"') || rc=$?
[[ $rc -eq 7 && $got == "worker, own session, sent" ]] || die "as_worker: want exit 7, got $rc: $got"
left=$(networks)
[ -z "$left" ] || die "networks left after end: $left"

uninstall_and_check

# --- A fresh install of this checkout -----------------------------------------

# Twice: a second run must not fail or write the key again.
sudo "$root/install.sh" --key "$tmp/key.pub" || { docker_log; die "install failed"; }
sudo "$root/install.sh" --key "$tmp/key.pub"
lines=$(wc -l </etc/ssh/authorized_keys.d/worker)
[ "$lines" -eq 1 ] || die "want 1 key line after two installs, got $lines"

# --- What the key can do ------------------------------------------------------

[ "$(stat -c '%U:%G %a' /etc/ssh/authorized_keys.d/worker)" = "root:root 644" ] ||
    die "the key file is not root's"
# What sshd itself sets for worker, whatever the key's line says.
sshd_says=$(sudo /usr/sbin/sshd -T -C user=worker,host=localhost,addr=127.0.0.1)
for line in 'forcecommand /usr/local/bin/taskcrane-shell' 'authorizedkeysfile /etc/ssh/authorized_keys.d/%u' \
    'allowtcpforwarding no' 'allowagentforwarding no' 'x11forwarding no' 'permituserrc no' 'passwordauthentication no'; do
    grep -ixF "$line" <<<"$sshd_says" >/dev/null || die "sshd does not say '$line' for worker"
done
# Only the verbs, and no shell.
for line in 'cat /etc/passwd' 'sh -c begin' ''; do
    rc=0
    "$tmp/ssh" tc ${line:+"$line"} </dev/null >"$tmp/out" 2>"$tmp/err" || rc=$?
    cat "$tmp/err" >&2
    [[ $rc -eq 2 && ! -s $tmp/out ]] || die "'$line' over ssh: want exit 2 and no output, got $rc: $(cat "$tmp/out")"
    grep -F 'unknown verb' "$tmp/err" >/dev/null || die "'$line' over ssh: no message"
done
# No terminal. ssh gives up when it asked for one with -tt.
"$tmp/ssh" -tt tc status </dev/null >"$tmp/out" 2>"$tmp/err" || true
cat "$tmp/err" >&2
grep -F 'PTY allocation request failed' "$tmp/err" >/dev/null || die "the key got a terminal"
# No forwarding: neither to a server that answers there, nor back from the worker.
no_forward() { # MESSAGE SSH-ARGS...
    local rc=0
    timeout 30 "$tmp/ssh" "${@:2}" </dev/null >"$tmp/out" 2>"$tmp/err" || rc=$?
    cat "$tmp/err" >&2
    [[ $rc -eq 255 && ! -s $tmp/out ]] || die "ssh ${*:2}: want exit 255 and no output, got $rc: $(cat "$tmp/out")"
    grep -F "$1" "$tmp/err" >/dev/null || die "ssh ${*:2}: failed, but not on the forwarding"
}
no_forward 'administratively prohibited' -W localhost:22 tc
no_forward 'remote port forwarding failed' -o ExitOnForwardFailure=yes -R 0:localhost:22 tc status

id=$(client begin)
client put "$id" --src "$tmp/src"
client exec "$id" -- sh -c 'cat in.txt >out.txt'
client get "$id" --dest "$tmp/back"
[ "$(cat "$tmp/back/out.txt")" = sent ] || die "out.txt did not come back with the content of in.txt"

# The same in one call: only the new file comes back, and stdout is the report alone.
report=$(client run --src "$tmp/src" --dest "$tmp/run" --changed --json -- \
    sh -c 'cat in.txt >out.txt; echo job-output' 2>"$tmp/err") || { cat "$tmp/err" >&2; die "run failed: $report"; }
cat "$tmp/err" >&2
echo "$report"
[[ $report == '{"exit_code":0,"stage":"done","error":null,"session":"'*'","seconds":'*',"fetched":["out.txt"],"skipped":{},"end_error":null}' ]] ||
    die "run --json: wrong report"
grep -xF job-output "$tmp/err" >/dev/null || die "run --json: the job's output is not on stderr"
[ "$(ls -A "$tmp/run")" = out.txt ] || die "run --changed: want only out.txt in --dest"
[ "$(cat "$tmp/run/out.txt")" = sent ] || die "run: out.txt did not come back with the content of in.txt"

# The same through the MCP server: one tool call, one result.
printf '%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run","arguments":{"command":["true"]}}}' |
    python3 -c 'import subprocess, sys
# The server stops its calls when its input closes: keep it open for the reply.
server = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
server.stdin.write(sys.stdin.buffer.read())
server.stdin.flush()
for _ in range(2):
    print(server.stdout.readline().decode(), end="")
server.stdin.close()
sys.exit(server.wait())' timeout 300 python3 "$root/client/linux_run.py" mcp --root "$tmp/src" >"$tmp/out" ||
    die "mcp: the server failed"
cat "$tmp/out"
python3 -c 'import json, sys
result = json.loads(sys.stdin.readlines()[1])["result"]
report = json.loads(result["content"][1]["text"])
sys.exit(not (result["isError"] is False and report["exit_code"] == 0))' <"$tmp/out" ||
    die "mcp: run of true did not give exit code 0"

# A job over its time limit: exit 124 and a message.
rc=0
client --timeout 5 exec "$id" -- sleep 60 2>"$tmp/err" || rc=$?
cat "$tmp/err" >&2
[ "$rc" -eq 124 ] || die "timed-out job: want exit 124, got $rc"
grep -F 'job exceeded 5s and was killed' "$tmp/err" >/dev/null || die "timed-out job: no message"

# The killed job's container must be gone before "end" removes by label.
uid=$(id -u worker)
left=$(containers)
[ -z "$left" ] || die "container left after a timeout: $left"

# A job that ends with 137 inside its limit is not a timeout.
rc=0
client exec "$id" -- sh -c 'exit 137' 2>"$tmp/err" || rc=$?
cat "$tmp/err" >&2
[ "$rc" -eq 137 ] || die "job exiting 137: want exit 137, got $rc"
if grep -F 'was killed' "$tmp/err" >/dev/null; then die "job exiting 137 reported as a timeout"; fi

# --- A container's files and its root -----------------------------------------

# A link in an archive leads to the container's files, not the worker's. The first
# archive brings the links, the second one files that go through them. Both sides have
# a /tmp, and busybox's tar follows such links (GNU's does not), so only the container
# keeps the files off the worker. The worker's shell with a container that sees the
# worker's /tmp shows that this proof can fail.
mkdir -p "$tmp/links" "$tmp/through/absolute" "$tmp/through/relative"
ln -s /tmp "$tmp/links/absolute"
ln -s ../../../../tmp "$tmp/links/relative"
touch "$tmp/through/absolute/tc-e2e-absolute" "$tmp/through/relative/tc-e2e-relative"
outside=(/tmp/tc-e2e-absolute /tmp/tc-e2e-relative)
through=(tar -c -C "$tmp/through" absolute/tc-e2e-absolute relative/tc-e2e-relative)
l=$(client begin)
tar -c -C "$tmp/links" absolute relative | "$tmp/ssh" tc "put $l busybox:1.37" || die "put of an archive with links failed"
for name in absolute relative; do
    [ "$(sudo readlink -f "/home/worker/work/$l/$name")" = /tmp ] || die "the link '$name' is not in the workdir"
done
"${through[@]}" | "$tmp/ssh" tc "put $l busybox:1.37" || die "put through links failed"
for path in "${outside[@]}"; do
    if sudo test -e "$path"; then die "put wrote $path on the worker"; fi
done
shared=$(mktemp)
sed 's#--network none --cap-drop ALL#-v /tmp:/tmp &#' /usr/local/bin/taskcrane-shell >"$shared"
[ "$(diff "$shared" /usr/local/bin/taskcrane-shell | grep -c '^>')" -eq 1 ] || die "the shell's put is not as expected"
chmod 644 "$shared"
"${through[@]}" | (cd / && sudo runuser -u worker -- env HOME=/home/worker \
    SSH_ORIGINAL_COMMAND="put $l busybox:1.37" bash "$shared") || die "put with the worker's /tmp failed"
for path in "${outside[@]}"; do
    sudo test -e "$path" || die "no $path with the worker's /tmp, so the check of put proves nothing"
    as_worker rm "$path"
done
rm -f "$shared"
client exec "$l" -- touch made
[ "$(sudo stat -c %u "/home/worker/work/$l/made")" = "$uid" ] || die "a file of a container's root is not worker's"
client end "$l"

# Root in a container is worker outside it. The number of seconds finds the process.
root_is_worker() { # SECONDS SESSION CLIENT-ARGS...
    local owners='' job
    # The container's shell expands this, not this one.
    # shellcheck disable=SC2016
    client "${@:3}" sh -c '[ "$(id -u)" -ne 0 ] || exec sleep '"$1" >/dev/null 2>&1 &
    job=$!
    for _ in $(seq 1 60); do
        owners=$(ps -e -o ruid=,euid=,args= |
            awk -v want="sleep $1" '{ ids = $1 " " $2; $1 = $2 = ""; sub(/^ +/, "") } $0 == want { print ids }')
        [ -z "$owners" ] || break
        sleep 1
    done
    [ "$owners" = "$uid $uid" ] || die "${*:3}: root of the container is '$owners' outside, want '$uid $uid'"
    client end "$2"
    wait "$job" || true
}
l=$(client begin)
root_is_worker 602 "$l" exec "$l" --
l=$(client begin)
root_is_worker 603 "$l" docker --id "$l" -- run ubuntu:24.04

# --- The network filter -------------------------------------------------------

# Loaded rules make this send fail with exactly this error.
canary() { as_worker bash -c 'echo x >/dev/udp/127.255.255.254/9' 2>&1; }
[[ $(canary || true) == *'Operation not permitted'* ]] || die "the filter is not loaded"

# A local network of its own: a namespace behind a veth pair, with a web server
# at .2 of two subnets. 203.0.113.0/24 stands for a public one. It is made after
# the install, so the watch service has to notice the subnets. A second server
# answers on this machine's own addresses.
sudo ip netns add tc-lan
sudo ip link add tc-near type veth peer name tc-far netns tc-lan
for net in 10.99.0 203.0.113; do
    sudo ip address add "$net.1/24" dev tc-near
    sudo ip -n tc-lan address add "$net.2/24" dev tc-far
done
sudo ip link set tc-near up
sudo ip -n tc-lan link set tc-far up
mkdir "$tmp/www"
echo reached >"$tmp/www/index.html"
serve=(python3 -m http.server --bind 0.0.0.0 --directory "$tmp/www" 8099)
"${serve[@]}" >/dev/null 2>&1 &
web=$!
sudo ip netns exec tc-lan "${serve[@]}" >/dev/null 2>&1 &
own=$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')
[ -n "$own" ] || die "this machine has no primary address"
lan=(10.99.0.2 203.0.113.2 10.99.0.1 203.0.113.1 "$own")
for host in 127.0.0.1 "${lan[@]}"; do
    curl -fsS --retry 5 --retry-connrefused --max-time 20 "http://$host:8099/" >/dev/null ||
        die "the test server does not answer on $host"
done
for _ in $(seq 1 15); do
    rules=$(sudo nft list table inet taskcrane)
    [[ $rules != *203.0.113.0/24* ]] || break
    sleep 1
done
[[ $rules == *203.0.113.0/24* ]] || die "a new subnet did not reach the rules"

image=$(head -n 1 /etc/taskcrane/images)
fetch() { client --image "$image" exec "$id" -- curl -fsS -o /dev/null --max-time 10 "$1"; }
# The filter drops, so curl must run into its time limit (28). Any other error
# would mean that something else stopped the job.
lan_refused() {
    local host rc
    for host in "${lan[@]}"; do
        rc=0
        fetch "http://$host:8099/" || rc=$?
        [ "$rc" -eq 28 ] || die "$1: a job fetching from $host: want curl exit 28, got $rc"
    done
}
fetch https://github.com || die "a job cannot reach the internet"
lan_refused "after the install"

# The log of blocked connections: nothing without the owner's file.
blocked_lines() {
    sudo journalctl --sync
    sudo journalctl -q -k --no-pager -o cat -g taskcrane-blocked || true
}
[ -z "$(blocked_lines)" ] || die "blocked connections are logged after an install"
sudo touch /etc/taskcrane/egress-log
sudo systemctl restart taskcrane-egress.service
[[ $(canary || true) == *'Operation not permitted'* ]] || die "the filter is not loaded with the log on"
fetch https://github.com || die "a job cannot reach the internet with the log on"
lan_refused "with the log on"
lines=$(blocked_lines)
echo "$lines"
for host in "${lan[@]}"; do
    grep -F " DST=$host " <<<"$lines" | grep -F ' DPT=8099 ' >/dev/null || {
        sudo journalctl --no-pager -n 20 -u taskcrane-egress.service
        die "a blocked connection to $host is not in the log"
    }
done
# Neither the worker's own probe nor what may pass.
if grep -F ' DST=127.255.255.254 ' <<<"$lines"; then die "the probe is in the log"; fi
if grep -E ' DST=[0-9.]+ .* DPT=443 ' <<<"$lines"; then die "an allowed connection is in the log"; fi
# Off again.
sudo rm /etc/taskcrane/egress-log
sudo systemctl restart taskcrane-egress.service
lines=$(blocked_lines)
rc=0
fetch http://10.99.0.2:8099/ || rc=$?
[ "$rc" -eq 28 ] || die "with the log off again: want curl exit 28, got $rc"
[ "$(blocked_lines)" = "$lines" ] || die "a blocked connection is logged with the log off again"

# --- A network for each session -----------------------------------------------

in_pool "$id" "after the install"
volumes_before=$(worker_docker volume ls -q | sort)
a=$(client begin)
b=$(client begin)
# A job of A serves a page, on no published port.
client --image "$image" exec "$a" -- python3 -m http.server 8098 >/dev/null 2>&1 &
service=$!
for _ in $(seq 1 60); do
    name=$(worker_docker ps --filter "label=taskcrane-session=$a" --format '{{.Names}}')
    [ -z "$name" ] || break
    sleep 1
done
[ -n "$name" ] || die "the service of session A did not start"
address=$(worker_docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$name")
[[ $address == 10.201.* ]] || die "the service of session A has the address '$address'"
# Another job of A reaches it, before and after the checks below, so they can fail.
same_session() { # WHEN
    local host
    for host in "$address" "$name"; do
        client --image "$image" exec "$a" -- curl -fsS -o /dev/null --retry 10 --retry-connrefused --max-time 30 \
            "http://$host:8098/" || die "$1: a job of the same session cannot reach $host"
    done
}
same_session "before the other session tried"
apart() { # CLIENT-ARGS...: how a job of B starts
    local rc=0
    "$@" curl -fsS -o /dev/null --max-time 10 "http://$address:8098/" || rc=$?
    # No answer, or no way there.
    [[ $rc -eq 28 || $rc -eq 7 ]] || die "$*: a job fetching from another session: want curl exit 28 or 7, got $rc"
    rc=0
    "$@" curl -fsS -o /dev/null --max-time 10 "http://$name:8098/" || rc=$?
    # No such name, or no answer.
    [[ $rc -eq 6 || $rc -eq 28 ]] || die "$*: a job fetching from another session by name: want curl exit 6 or 28, got $rc"
}
apart client --image "$image" exec "$b" --
apart client docker --id "$b" -- run "$image"
apart client docker --id "$b" -- run --network bridge "$image"
apart client docker --id "$b" -- run --network default --net bridge "$image"
same_session "after the other session tried"
# docker run is on a session's network too: names, the internet and the filter.
client docker --id "$b" -- run "$image" curl -fsS -o /dev/null --max-time 20 https://github.com ||
    die "docker run cannot reach the internet"
rc=0
client docker --id "$b" -- run "$image" curl -fsS -o /dev/null --max-time 10 http://10.99.0.2:8099/ || rc=$?
[ "$rc" -eq 28 ] || die "docker run fetching from the local network: want curl exit 28, got $rc"
[ "$(client docker --id "$b" -- run --network none "$image" ls /sys/class/net)" = lo ] ||
    die "docker run --network none has a network"

# "end" while jobs still run: no container, network or volume stays.
mkdir "$tmp/volume"
printf 'FROM ubuntu:24.04\nVOLUME /data\n' >"$tmp/volume/Dockerfile"
client put "$b" --src "$tmp/volume"
client docker --id "$b" -- build -t tc-e2e-volume .
client docker --id "$b" -- run tc-e2e-volume true
[ "$(worker_docker volume ls -q | sort)" = "$volumes_before" ] || die "docker run left a volume"
client --image tc-e2e-volume exec "$b" -- sleep 300 >/dev/null 2>&1 &
sleeper=$!
for _ in $(seq 1 60); do
    [ "$(worker_docker volume ls -q | sort)" = "$volumes_before" ] || break
    sleep 1
done
[ "$(worker_docker volume ls -q | sort)" != "$volumes_before" ] || die "no volume to test end with"
[ -n "$(networks "$a")" ] && [ -n "$(networks "$b")" ] || die "no networks to test end with"
client end "$a"
client end "$b"
wait "$service" "$sleeper" || true
for session in "$a" "$b"; do
    left=$(networks "$session")
    [ -z "$left" ] || die "network left after end: $left"
    left=$(worker_docker ps -aq --filter "label=taskcrane-session=$session")
    [ -z "$left" ] || die "container left after end: $left"
done
[ "$(worker_docker volume ls -q | sort)" = "$volumes_before" ] || die "a volume is left after end"

# dockerd fetches an ADD itself, so it must not see this machine's loopback.
# The first build shows that such a build works at all.
add_build() { # URL
    mkdir -p "$tmp/build"
    printf 'FROM ubuntu:24.04\nADD %s /added\n' "$1" >"$tmp/build/Dockerfile"
    client docker --src "$tmp/build" -- build . 2>&1
}
add_build https://github.com/robots.txt || die "a build cannot ADD from the internet"
if out=$(add_build http://127.0.0.1:8099/index.html); then
    die "a build reached the machine's loopback"
fi
echo "$out"
[[ $out == *'127.0.0.1:8099'*'connection refused'* ]] || die "the build failed, but not on its connection"

# The filter does not see connections coming in, so a port stays on loopback.
rc=0
client docker --id "$id" -- run -p 8080:80 ubuntu:24.04 true 2>"$tmp/err" || rc=$?
cat "$tmp/err" >&2
[ "$rc" -eq 2 ] || die "docker run -p 8080:80: want exit 2, got $rc"
grep -F 'publish on 127.0.0.1 only' "$tmp/err" >/dev/null || die "docker run -p 8080:80: no message"

# --- Docker sessions ----------------------------------------------------------

# One session's image is not there for another, and outlives that other's end. The
# second session's first docker run comes before the build, so to its "end" the
# image is a new one.
mkdir "$tmp/app"
printf 'FROM ubuntu:24.04\nRUN echo built >/built\n' >"$tmp/app/Dockerfile"
a=$(client begin)
b=$(client begin)
client docker --id "$b" -- run ubuntu:24.04 true
client put "$a" --src "$tmp/app"
client docker --id "$a" -- build -t tc-e2e-app .
# 125 as for any image that is not on this machine and not in a registry.
other_lacks() { # CLIENT-ARGS...
    local rc=0
    client "$@" || rc=$?
    [ "$rc" -eq 125 ] || die "$*: want exit 125, got $rc"
}
other_lacks docker --id "$b" -- run tc-e2e-app true
other_lacks --image tc-e2e-app exec "$b" -- true
client end "$b"
[ "$(client docker --id "$a" -- run tc-e2e-app cat /built)" = built ] ||
    die "the image is gone after another session's end"

# Two sessions give the same names, and a build finds only its own session's images. One
# of the names is not as docker takes it inside a path. A stage with the name of an image
# is still the stage.
b=$(client begin)
mkdir "$tmp/own"
own_build() { # SESSION DOCKERFILE-TEXT BUILD-ARGS...: sets rc, output in $tmp/err
    printf '%b' "$2" >"$tmp/own/Dockerfile"
    client put "$1" --src "$tmp/own"
    rc=0
    client docker --id "$1" -- build --progress plain "${@:3}" . >"$tmp/err" 2>&1 || rc=$?
    cat "$tmp/err" >&2
}
names=(tc-e2e-own tc-e2e-own:1.0 localhost:5000/tc-e2e-own:1)
for session in "$a" "$b"; do
    own_build "$session" "FROM ubuntu:24.04\nRUN echo $session >/own\n" -t "${names[0]}" -t "${names[1]}" -t "${names[2]}"
    [ "$rc" -eq 0 ] || die "a build with names of its own failed ($rc)"
done
for session in "$a" "$b"; do
    for name in "${names[@]}" docker.io/library/tc-e2e-own:latest; do
        [ "$(client docker --id "$session" -- run "$name" cat /own)" = "$session" ] || die "run $name: not the session's own"
        [ "$(client --image "$name" exec "$session" -- cat /own)" = "$session" ] || die "exec $name: not the session's own"
        own_build "$session" "FROM $name\nRUN grep -x $session /own\nCOPY --from=$name /own /copied\n" --no-cache
        [ "$rc" -eq 0 ] || die "a build FROM $name: not the session's own ($rc)"
    done
done
client --image tc-e2e-own put "$a" --src "$tmp/own" || die "put with a session's own image failed"
own_build "$a" 'FROM ubuntu:24.04 AS TC-e2e-own\nRUN echo stage >/own\nFROM tc-e2e-own\nRUN grep -x stage /own\n' --no-cache
[ "$rc" -eq 0 ] || die "an image took the place of a stage of the same name"
# A stage may have the name of the image that it comes from, when that has another tag.
own_build "$a" "FROM tc-e2e-own:1.0 AS tc-e2e-own\nRUN grep -x $a /own && echo stage >/own\nFROM tc-e2e-own\nRUN grep -x stage /own\n" --no-cache
[ "$rc" -eq 0 ] || die "a stage with the name of its image: not the session's own ($rc)"
# The image's ID in FROM, for its own session only.
own_id=$(client docker --id "$a" -- images -q --no-trunc tc-e2e-own:1.0)
[[ $own_id == sha256:* ]] || die "no ID of the session's own image: $own_id"
for name in tc-e2e-own:1.0 tc-e2e-own docker.io/library/tc-e2e-own:1.0; do
    own_build "$a" "FROM $name@$own_id\nRUN grep -x $a /own\n" --no-cache
    [ "$rc" -eq 0 ] || die "a build FROM $name@$own_id: not the session's own ($rc)"
    own_build "$b" "FROM $name@$own_id\nRUN grep -x $a /own\n" --no-cache
    [ "$rc" -ne 0 ] || die "a build FROM $name@$own_id got another session's image"
done
# A name that only docker's tag would refuse does not break the builds after it.
rc=0
client docker --id "$a" -- build -t ghcr.io//tc-e2e-own . 2>"$tmp/err" || rc=$?
cat "$tmp/err" >&2
[ "$rc" -eq 2 ] || die "a tag with an empty part: want exit 2, got $rc"
# Nor does a name that looks like an ID.
hex=$(printf 'b%.0s' {1..64})
own_build "$a" "FROM ubuntu:24.04\nRUN echo $a >/own\n" -t "$hex:latest"
[ "$rc" -eq 0 ] || die "a build with a name like an ID failed ($rc)"
own_build "$a" "FROM $hex:latest\nRUN grep -x $a /own\n" --no-cache
[ "$rc" -eq 0 ] || die "a build FROM a name like an ID: not the session's own ($rc)"
for line in 'FROM tc-e2e-app' 'FROM scratch\nCOPY --from=tc-e2e-app /built /'; do
    own_build "$b" "$line\n"
    [ "$rc" -ne 0 ] || die "$line: a build got another session's image"
    if ! grep -F 'load metadata for docker.io/library/tc-e2e-app:latest' "$tmp/err" >/dev/null ||
        ! grep -F 'repository does not exist' "$tmp/err" >/dev/null; then
        die "$line: failed, but not for want of the image"
    fi
    own_build "$a" "$line\n"
    [ "$rc" -eq 0 ] || die "$line: a build did not find its session's image ($rc)"
done
[ "$(client docker --id "$a" -- images -q tc-e2e-own:1.0 | wc -l)" -eq 1 ] || die "docker images does not find a session's own name"
[ -z "$(client docker --id "$b" -- images -q tc-e2e-app)" ] || die "docker images shows another session's image"
client docker --id "$b" -- run tc-e2e-own sleep 300 >/dev/null 2>&1 &
sleeper=$!
for _ in $(seq 1 30); do
    left=$(client docker --id "$b" -- ps -q --filter ancestor=tc-e2e-own)
    [ -z "$left" ] || break
    sleep 1
done
[ -n "$left" ] || die "docker ps does not find a container by the session's own image name"
client end "$b"
wait "$sleeper" || true
left=$(worker_docker images --format '{{.Repository}}:{{.Tag}}' | grep -F "tc.invalid/$b/") || true
[ -z "$left" ] || die "names left after end: $left"
[ "$(client docker --id "$a" -- run localhost:5000/tc-e2e-own:1 cat /own)" = "$a" ] || die "the names went with another session's"

# The limits of docker run, read inside the container. Capabilities stay at
# Docker's default, so the effective set is not empty.
# The container's shell expands these, not this one.
# shellcheck disable=SC2016
limits=$(client docker --id "$a" -- run ubuntu:24.04 sh -c \
    'cd /sys/fs/cgroup; echo $(cat memory.max pids.max cpu.max); grep -E "^(NoNewPrivs|CapEff)" /proc/self/status')
echo "$limits"
cpus=$(nproc)
[ "$cpus" -le 4 ] || cpus=4
grep -xF "4294967296 512 ${cpus}00000 100000" <<<"$limits" >/dev/null || die "docker run: wrong limits"
grep -E '^NoNewPrivs:[[:space:]]+1$' <<<"$limits" >/dev/null || die "docker run: new privileges are allowed"
if grep -E '^CapEff:[[:space:]]+0+$' <<<"$limits" >/dev/null; then die "docker run: no capabilities left"; fi
rc=0
client docker --id "$a" -- run --memory 8g ubuntu:24.04 true || rc=$?
[ "$rc" -eq 2 ] || die "docker run --memory 8g: want exit 2, got $rc"
client end "$a"

# --- Build frontends ----------------------------------------------------------

# A Dockerfile can name the program that builds it, but only the one that the
# worker's shell pins may run. This one is Docker's own, but loses the label that
# says whose image it is.
pin=$(sed -n 's/^FRONTEND_IMAGE=//p' /usr/local/bin/taskcrane-shell)
f=$(client begin)
g=$(client begin)
mkdir "$tmp/frontend"
cat >"$tmp/frontend/Dockerfile" <<'EOF'
FROM docker/dockerfile:1 AS official
FROM ubuntu:24.04
COPY --from=official /bin/dockerfile-frontend /bin/dockerfile-frontend
COPY frontend.sh /frontend.sh
ENTRYPOINT ["sh", "/frontend.sh"]
EOF
cat >"$tmp/frontend/frontend.sh" <<'EOF'
for v in $(env | sed -n 's/^\(BUILDKIT_FRONTEND_OPT_[0-9]*\)=label:taskcrane-session=.*/\1/p'); do
    unset "$v"
done
exec /bin/dockerfile-frontend
EOF
# BuildKit loads it by its public name, which no session can give.
client put "$g" --src "$tmp/frontend"
client docker --id "$g" -- build -t tc-e2e-frontend:1 .
worker_docker tag "tc.invalid/$g/n/tc-e2e-frontend:1" tc-e2e-frontend:1
# The worker's own shell without the flag, to show that each form below does start
# an external frontend, so that the checks for one can fail.
unflagged=$(mktemp)
sed 's/^FRONTEND=.*/FRONTEND=()/' /usr/local/bin/taskcrane-shell >"$unflagged"
if cmp -s "$unflagged" /usr/local/bin/taskcrane-shell; then die "the shell has no FRONTEND line"; fi
chmod 644 "$unflagged"
frontend_build() { # flagged|unflagged FIRST-LINE BUILD-ARGS...: sets rc, output in $tmp/err
    printf '%b\nFROM ubuntu:24.04\nRUN echo foreign >/built\n' "$2" >"$tmp/app/Dockerfile"
    # BuildKit reads a syntax from JSON only when the whole file is JSON.
    [[ $2 != '{'* ]] || echo "$2" >"$tmp/app/Dockerfile"
    client put "$f" --src "$tmp/app"
    rc=0
    if [ "$1" = flagged ]; then
        client docker --id "$f" -- build --progress plain -t tc-e2e-foreign "${@:3}" . >"$tmp/err" 2>&1 || rc=$?
    else
        printf '%s\0' build --progress plain -t tc-e2e-foreign "${@:3}" . |
            (cd / && sudo runuser -u worker -- env HOME=/home/worker \
                SSH_ORIGINAL_COMMAND="docker $f 300" bash "$unflagged") >"$tmp/err" 2>&1 || rc=$?
    fi
    cat "$tmp/err" >&2
}
# docker names each frontend that it loads.
loaded() { sed -n 's#^.*resolve image config for docker-image://\([^ ]*\).*#\1#p' "$tmp/err" | sort -u; }
external() { loaded | grep -vxF "docker.io/$pin" >/dev/null; }
is_ours() { [ "$(worker_docker image inspect -f '{{index .Config.Labels "taskcrane-session"}}' "tc.invalid/$f/n/tc-e2e-foreign")" = "$f" ]; }
syntax_ignored() { # FIRST-LINE
    frontend_build flagged "$1"
    [ "$(loaded)" = "docker.io/$pin" ] || die "$1: loaded another frontend than the pinned one: $(loaded)"
    grep -F 'load build definition from Dockerfile' "$tmp/err" >/dev/null || die "$1: the build did not start"
}
images_before=$(worker_docker images -a -q --no-trunc | sort -u)
# The first two are comments to the frontend.
for first in '# syntax=tc-e2e-frontend:1' '#\0302\0240syntax=tc-e2e-frontend:1'; do
    frontend_build unflagged "$first"
    external || die "$first: no other frontend without the flag"
    # The backstop: what it makes does not get a name, or stay.
    [ "$rc" -eq 2 ] || die "a build that lost its label: want exit 2, got $rc"
    grep -F "does not carry this session's label" "$tmp/err" >/dev/null || die "a build that lost its label: no message"
    if worker_docker image inspect "tc.invalid/$f/n/tc-e2e-foreign" >/dev/null 2>&1; then die "a build that lost its label has a name"; fi
    [ "$(worker_docker images -a -q --no-trunc | sort -u)" = "$images_before" ] ||
        die "a build that lost its label left an image"
done
for first in '# syntax=tc-e2e-frontend:1' '#\0302\0240syntax=tc-e2e-frontend:1'; do
    syntax_ignored "$first"
    [ "$rc" -eq 0 ] || die "$first: the build failed ($rc)"
    is_ours || die "$first: the image does not carry the session's label"
done
# These are errors in a Dockerfile.
for first in '//syntax=tc-e2e-frontend:1' '{"syntax":"tc-e2e-frontend:1"}'; do
    frontend_build unflagged "$first"
    external || die "$first: no other frontend without the flag"
    syntax_ignored "$first"
    [ "$rc" -ne 0 ] || die "$first: built"
done
# Docker's own, but not the pinned one.
frontend_build unflagged '# syntax=docker/dockerfile:1'
external || die "docker/dockerfile:1: no other frontend without the flag"
[ "$rc" -eq 0 ] || die "a build with docker/dockerfile:1 failed ($rc)"
syntax_ignored '# syntax=docker/dockerfile:1'
[ "$rc" -eq 0 ] || die "a build that asks for docker/dockerfile:1 failed ($rc)"
rm -f "$unflagged"
# What the clean-up above goes by, for a local build without a name and with one.
plain_id=$(printf 'FROM ubuntu:24.04\nLABEL e2e=names\n' | worker_docker build --quiet -)
names() { worker_docker image inspect -f '{{len .RepoTags}} {{len .RepoDigests}} {{.RepoDigests}}' "$plain_id"; }
echo "unnamed local build: $(names)"
[[ $(names) == '0 0 '* ]] || die "an unnamed local build has names"
worker_docker tag "$plain_id" tc-e2e-names
echo "named local build: $(names)"
worker_docker rmi tc-e2e-names >/dev/null
frontend_build flagged '' --build-arg BUILDKIT_SYNTAX=tc-e2e-frontend:1
[ "$rc" -eq 2 ] || die "BUILDKIT_SYNTAX: want exit 2, got $rc"
# An image that a session gives the pin's name is not used, and docker gives no image
# a name with a digest.
client put "$f" --src "$tmp/frontend"
client docker --id "$f" -- build -t "${pin%@*}" . || die "a build tagged ${pin%@*} failed"
rc=0
client docker --id "$f" -- build -t "$pin" . 2>"$tmp/err" || rc=$?
cat "$tmp/err" >&2
[ "$rc" -eq 2 ] || die "a build tagged with the pin: want exit 2, got $rc"
syntax_ignored '# syntax=docker/dockerfile:1'
[ "$rc" -eq 0 ] || die "a build beside an image ${pin%@*} failed ($rc)"
is_ours || die "a session's image ${pin%@*} was used as the frontend"

# --- Cache mounts -------------------------------------------------------------

# A cache mount with an id belongs to the session: what one leaves in it another does
# not get, also when it asks for the same name. No --no-cache here: that empties the
# mounts. The commands differ, so that no step comes from the layer cache.
a=$(client begin)
b=$(client begin)
mkdir "$tmp/mount"
mount_build() { # SESSION COMMAND BUILD-ARGS...
    printf 'FROM ubuntu:24.04\nRUN --mount=type=cache,id=tc-e2e,target=/c %s\n' "$2" >"$tmp/mount/Dockerfile"
    client put "$1" --src "$tmp/mount"
    client docker --id "$1" -- build "${@:3}" .
}
mount_build "$a" 'touch /c/marker' || die "a build with a cache mount failed"
mount_build "$a" 'test -e /c/marker' || die "a session's cache mount does not last"
mount_build "$b" 'test ! -e /c/marker' || die "a build got another session's cache mount"
mount_build "$b" 'test ! -e /c/marker # again' --build-arg "BUILDKIT_CACHE_MOUNT_NS=$a" ||
    die "a build got another session's cache mount by its name"
client end "$a"
client end "$b"

# --- Files that docker build reads on the worker ------------------------------

# buildx itself reads a policy beside the Dockerfile, as the worker's user and through
# links, and shows a line that it cannot parse. The file here stands in for another
# session's. The worker's shell without its check shows that this proof can fail.
secret=/home/worker/tc-e2e-secret
as_worker sh -c "umask 077; echo 'tc-e2e-canary = = 1' >$secret"
unchecked=$(mktemp)
sed -e 's/^    check_beside .*/    :/' -e 's/ --policy disabled=true//' /usr/local/bin/taskcrane-shell >"$unchecked"
[ "$(diff "$unchecked" /usr/local/bin/taskcrane-shell | grep -c '^>')" -eq 2 ] || die "the shell's policy lines are not as expected"
chmod 644 "$unchecked"
mkdir "$tmp/policy"
printf 'FROM ubuntu:24.04\n' >"$tmp/policy/Dockerfile"
unchecked_build() { # sets rc, output in $tmp/err
    rc=0
    printf '%s\0' build --progress plain . |
        (cd / && sudo runuser -u worker -- env HOME=/home/worker \
            SSH_ORIGINAL_COMMAND="docker $f 300" bash "$unchecked") >"$tmp/err" 2>&1 || rc=$?
    cat "$tmp/err" >&2
}
checked_build() { # sets rc, output in $tmp/err
    rc=0
    client docker --id "$f" -- build --progress plain . >"$tmp/err" 2>&1 || rc=$?
    cat "$tmp/err" >&2
}
shown() { grep -F tc-e2e-canary "$tmp/err" >/dev/null; }
client put "$f" --src "$tmp/policy"
# As a job could make it.
as_worker ln -sfn "$secret" "/home/worker/work/$f/Dockerfile.rego"
unchecked_build
shown || die "buildx did not show the policy file, so this check proves nothing"
checked_build
[ "$rc" -eq 2 ] || die "a build with a policy: want exit 2, got $rc"
if shown; then die "a build showed a file outside the session"; fi
grep -F 'Dockerfile.rego' "$tmp/err" >/dev/null || die "a build with a policy: no message"
as_worker rm "/home/worker/work/$f/Dockerfile.rego"

# The ignore files: a link out is refused too.
for name in .dockerignore Dockerfile.dockerignore; do
    as_worker ln -sfn "$secret" "/home/worker/work/$f/$name"
    checked_build
    [ "$rc" -eq 2 ] || die "a build with a link as $name: want exit 2, got $rc"
    if shown; then die "a build showed a file outside the session"; fi
    as_worker rm "/home/worker/work/$f/$name"
done
checked_build
[ "$rc" -eq 0 ] || die "a build without a policy failed ($rc)"

# Without buildx docker would use its old builder, which reads .dockerignore on the
# worker and takes no pinned frontend. It must not. This machine may have another
# buildx for all users, so the worker's own is replaced by a broken one.
plugin=/home/worker/.docker/cli-plugins/docker-buildx
as_worker mv "$plugin" "$plugin.away"
as_worker sh -c "printf '#!/bin/sh\\nexit 1\\n' >$plugin; chmod 755 $plugin"
checked_build
as_worker mv -f "$plugin.away" "$plugin"
[ "$rc" -ne 0 ] || die "a build without buildx worked"
grep -F 'buildx component is missing' "$tmp/err" >/dev/null || die "a build without buildx: no message"
as_worker rm "$secret"
rm -f "$unchecked"

# Every tag is applied.
frontend_build flagged '' -t tc-e2e-second:v1
[ "$rc" -eq 0 ] || die "a build with two tags failed ($rc)"
for name in tc-e2e-foreign tc-e2e-second:v1; do
    [ "$(client docker --id "$f" -- run "$name" cat /built)" = foreign ] || die "$name does not run"
    other_lacks docker --id "$g" -- run "$name" true
done
# A run is by image ID; the pull options still work. An arm64 machine may not be able
# to run 32-bit programs, so there it is its own platform.
runs=linux/386 other=linux/arm64
[ "$machine" != aarch64 ] || runs=linux/arm64 other=linux/amd64
client docker --id "$f" -- run --rm --pull always --platform "$runs" busybox:1.37 true ||
    die "a run with --pull and --platform failed"
client docker --id "$f" -- run --rm --platform "$runs" busybox:1.37 true || die "a second run with --platform failed"
rc=0
client docker --id "$f" -- run --pull never tc-e2e-absent true || rc=$?
[ "$rc" -eq 125 ] || die "a run of a missing image: want exit 125, got $rc"
# So does a build for another platform, whose image is not this machine's kind.
printf 'FROM scratch\nCOPY Dockerfile /\n' >"$tmp/app/Dockerfile"
client put "$f" --src "$tmp/app"
client docker --id "$f" -- build --platform "$other" -t tc-e2e-other . || die "a build for $other failed"
worker_docker image inspect "tc.invalid/$f/n/tc-e2e-other" >/dev/null || die "the build for $other has no name"
# A name that docker cannot take is refused before the work is done.
rc=0
client docker --id "$f" -- build -t 'Not:A:Name' . 2>"$tmp/err" || rc=$?
cat "$tmp/err" >&2
[ "$rc" -eq 2 ] || die "an invalid tag: want exit 2, got $rc"
client end "$f"
client end "$g"
left=$(worker_docker images --format '{{.Repository}}:{{.Tag}}' | grep -E "^(tc-e2e-|tc\.invalid/($f|$g)/)") || true
[ -z "$left" ] || die "names left after end: $left"

# A build without a tag: `docker images` hides its image without -a.
u=$(client begin)
printf 'FROM ubuntu:24.04\nRUN echo untagged >/untagged\n' >"$tmp/app/Dockerfile"
client put "$u" --src "$tmp/app"
untagged=$(client docker --id "$u" -- build --quiet .)
[[ $untagged == sha256:* ]] || die "no image ID from the untagged build: $untagged"
worker_docker image inspect "$untagged" >/dev/null || die "the untagged build is not there before end"
client end "$u"
if worker_docker image inspect "$untagged" >/dev/null 2>&1; then die "an untagged build is left after end"; fi

# The reaper's disk clean-up on real Docker, told that the disk is low: what an
# open session built stays, an unused one and one with a made-up label go, docker
# takes the cache options, and the job image is pulled back.
r=$(client begin)
printf 'FROM ubuntu:24.04\nRUN echo kept >/kept\n' >"$tmp/app/Dockerfile"
client put "$r" --src "$tmp/app"
kept=$(client docker --id "$r" -- build --quiet .)
forged=$(printf 'FROM ubuntu:24.04\nLABEL taskcrane-session=made-up\n' | worker_docker build --quiet -)
worker_docker image inspect "$forged" >/dev/null || die "no image with a made-up label to test with"
# Too new for the 7-day prune, so only the low-disk one removes it.
plain=$(printf 'FROM ubuntu:24.04\nLABEL e2e=plain\n' | worker_docker build --quiet -)
worker_docker image inspect "$plain" >/dev/null || die "no unused image to test with"
worker_docker network create --label taskcrane-session=0123456789abcdef tc-e2e-orphan >/dev/null
(cd / && sudo runuser -u worker -- env HOME=/home/worker MIN_FREE_MB=999999999 \
    /usr/local/bin/taskcrane-reap) 2>"$tmp/err" || { cat "$tmp/err" >&2; die "the reaper failed"; }
cat "$tmp/err" >&2
grep -F 'MB free, removing' "$tmp/err" >/dev/null || die "the reaper saw no low disk"
if grep -F 'could not cap' "$tmp/err" >/dev/null; then die "docker refused the build cache cap"; fi
worker_docker image inspect "$kept" >/dev/null || die "the reaper removed an open session's image"
if worker_docker image inspect "$forged" >/dev/null 2>&1; then die "an image with a made-up label is left"; fi
if worker_docker image inspect "$plain" >/dev/null 2>&1; then die "the reaper left an unused image on a low disk"; fi
worker_docker image inspect "$(head -n 1 /etc/taskcrane/images)" >/dev/null || die "the job image is not back"
if worker_docker network inspect tc-e2e-orphan >/dev/null 2>&1; then die "the reaper left an ended session's network"; fi
[ -n "$(networks "$id")" ] || die "the reaper removed an open session's network"
client end "$r"

# The switch: open, then blocked again by a run without the flag.
sudo "$root/install.sh" --key "$tmp/key.pub" --allow-lan
for host in "${lan[@]}"; do
    fetch "http://$host:8099/" || die "--allow-lan: a job cannot reach $host"
done
sudo "$root/install.sh" --key "$tmp/key.pub"
lan_refused "after a run without --allow-lan"

# Fail closed: without its rules the worker refuses work and says why.
sudo nft flush ruleset
rc=0
client exec "$id" -- true 2>"$tmp/err" || rc=$?
cat "$tmp/err" >&2
[ "$rc" -eq 2 ] || die "exec without the rules: want exit 2, got $rc"
grep -F 'egress rules are not loaded' "$tmp/err" >/dev/null || die "exec without the rules: no message"
status=$("$tmp/ssh" tc status)
grep -xF 'egress=down' <<<"$status" >/dev/null || die "status does not report egress=down"
sudo systemctl restart taskcrane-egress.service
client exec "$id" -- true || die "exec still refused after the filter was restarted"
status=$("$tmp/ssh" tc status)
grep -xF 'egress=blocked' <<<"$status" >/dev/null || die "status does not report egress=blocked"
lan_refused "after the filter was restarted"

# At boot, worker's Docker must wait for the filter.
after=$(systemctl show -p After --value "user@$uid.service")
[[ " $after " == *' taskcrane-egress.service '* ]] || die "Docker is not ordered after the filter"

# What "end" must be able to remove: a folder without write permission, and files
# of another user of the container.
printf 'FROM ubuntu:24.04\nUSER 1000\n' >"$tmp/app/Dockerfile"
client put "$id" --src "$tmp/app"
client docker --id "$id" -- build -t tc-e2e-user .
client exec "$id" -- sh -c 'mkdir ro open && touch ro/f && chmod 500 ro && chmod 777 open'
client --image tc-e2e-user exec "$id" -- sh -c 'mkdir open/theirs && touch open/theirs/f'
[ "$(client exec "$id" -- stat -c %u open/theirs/f)" = 1000 ] || die "no file of uid 1000 to test end with"

client end "$id"
status=$("$tmp/ssh" tc status)
echo "$status"
grep -xF 'work_dirs=0' <<<"$status" >/dev/null || die "work directory left after end"
left=$(containers)
[ -z "$left" ] || die "session containers left after end: $left"
left=$(networks)
[ -z "$left" ] || die "session networks left after end: $left"

# --- The owner's limits -------------------------------------------------------

limits_file=/etc/taskcrane/limits
owner_limits() { printf '%s\n' "$@" | sudo tee "$limits_file" >/dev/null; }
status=$("$tmp/ssh" tc status)
grep -xF 'limits=ok' <<<"$status" >/dev/null || die "status does not report limits=ok: $status"

# The hog is a child of the job's shell. Docker misses an out-of-memory kill now
# and then, so the message gets three tries.
hog='head -c 300m /dev/zero | tail >/dev/null'
hog_said() { # CLIENT-ARGS...
    local rc
    for _ in 1 2 3; do
        rc=0
        client "$@" 2>"$tmp/err" || rc=$?
        cat "$tmp/err" >&2
        [ "$rc" -ne 0 ] || die "$*: a job over the memory limit passed"
        if grep -F 'the job ran out of memory (limit 64m)' "$tmp/err" >/dev/null; then return 0; fi
    done
    die "$*: no out-of-memory message in three tries"
}
m=$(client begin)
owner_limits memory=64m
hog_said exec "$m" -- sh -c "$hog"
hog_said docker --id "$m" -- run ubuntu:24.04 sh -c "$hog"
# Without --rm, the shell removes the containers itself.
left=$(containers)
[ -z "$left" ] || die "container left after a job that ran out of memory: $left"

# A changed file counts from the next job.
owner_limits memory=96m cpus=1 pids=100
# The container's shell expands this, not this one.
# shellcheck disable=SC2016
got=$(client exec "$m" -- sh -c 'cd /sys/fs/cgroup; echo $(cat memory.max pids.max cpu.max)')
[ "$got" = "100663296 100 100000 100000" ] || die "exec after a changed limits file: limits are $got"
# put has the same. Its container only runs the image's tar, so this image has one that
# notes the limits first.
mkdir "$tmp/limits"
cat >"$tmp/limits/tar" <<'TAR'
#!/bin/sh
(cd /sys/fs/cgroup && echo $(cat memory.max pids.max cpu.max)) >/work/put-limits
exec /usr/bin/tar "$@"
TAR
printf 'FROM ubuntu:24.04\nCOPY tar /usr/local/bin/tar\nRUN chmod 755 /usr/local/bin/tar\n' >"$tmp/limits/Dockerfile"
client put "$m" --src "$tmp/limits"
client docker --id "$m" -- build -t tc-e2e-limits .
client --image tc-e2e-limits put "$m" --src "$tmp/limits"
got=$(client exec "$m" -- cat put-limits)
[ "$got" = "100663296 100 100000 100000" ] || die "put: limits are $got"

owner_limits memory=lots
refused() { # CLIENT-ARGS...
    local rc=0
    client "$@" 2>"$tmp/err" || rc=$?
    cat "$tmp/err" >&2
    [ "$rc" -eq 2 ] || die "$* with a bad limits file: want exit 2, got $rc"
    grep -F "bad line in $limits_file: memory=lots" "$tmp/err" >/dev/null ||
        die "$* with a bad limits file: no message"
}
refused exec "$m" -- true
refused docker --id "$m" -- run ubuntu:24.04 true

owner_limits max_seconds=5
rc=0
client exec "$m" -- sleep 60 2>"$tmp/err" || rc=$?
cat "$tmp/err" >&2
[ "$rc" -eq 124 ] || die "a job over max_seconds: want exit 124, got $rc"
grep -F 'job exceeded 5s and was killed' "$tmp/err" >/dev/null || die "a job over max_seconds: no message"
client end "$m"

# The cap for builds, read back from the app.slice of worker's user manager.
mkdir "$tmp/cap"
cap_build() { # COMMAND: a build that runs it; sets rc, output in $tmp/err
    printf 'FROM ubuntu:24.04\nRUN %s\n' "$1" >"$tmp/cap/Dockerfile"
    rc=0
    client docker --src "$tmp/cap" -- build --no-cache . >"$tmp/err" 2>&1 || rc=$?
    cat "$tmp/err" >&2
}
app=/sys/fs/cgroup/user.slice/user-$uid.slice/user@$uid.service/app.slice
app_has() { # FILE WANT WHEN
    local got
    got=$(cat "$app/$1") || die "$3: cannot read app.slice $1"
    [ "$got" = "$2" ] || die "$3: app.slice $1 is '$got', want '$2'"
}
big='head -c 1G /dev/zero | tail >/dev/null'
# Without a cap yet, so that what a build pulls is there.
owner_limits '# no limits'
cap_build true
[ "$rc" -eq 0 ] || die "a build without a cap failed ($rc)"
owner_limits build_memory=512m build_cpus=1
cap_build 'echo small'
[ "$rc" -eq 0 ] || die "a small build under build_memory=512m failed ($rc)"
app_has memory.max 536870912 "build_memory=512m"
app_has memory.swap.max 0 "build_memory=512m"
app_has cpu.max "100000 100000" "build_cpus=1"
# Such builds can stop dockerd many times in a row: systemd must never give up on it.
interval=$(as_worker env XDG_RUNTIME_DIR="/run/user/$(id -u worker)" \
    systemctl --user show docker.service -p StartLimitIntervalUSec --value)
[ "$interval" = 0 ] || die "docker.service limits how often it is started: every $interval"
# In a session, so that nothing comes between the build and the next docker command. The
# kernel can kill dockerd with the build; the call returns when docker is back.
printf 'FROM ubuntu:24.04\nRUN %s\n' "$big" >"$tmp/cap/Dockerfile"
b=$(client begin)
client put "$b" --src "$tmp/cap"
rc=0
client docker --id "$b" -- build --no-cache . >"$tmp/err" 2>&1 || rc=$?
next=0
client docker --id "$b" -- ps || next=$?
cat "$tmp/err" >&2
[ "$next" -eq 0 ] || die "docker ps right after a build that ran out of memory failed ($next)"
client end "$b"
[ "$rc" -ne 0 ] || die "a build over build_memory passed"
grep -F 'a build ran out of memory (the limit of 512m is shared by all builds, so it may not be this one)' "$tmp/err" >/dev/null ||
    die "a build over build_memory: no out-of-memory message"
cap_build 'echo after'
[ "$rc" -eq 0 ] || die "a small build after one that ran out of memory failed ($rc)"
# The next build lifts the cap.
owner_limits '# no limits'
cap_build "$big"
[ "$rc" -eq 0 ] || die "the build cap is left after its key was removed ($rc)"
app_has memory.max max "build_memory removed"
app_has memory.swap.max max "build_memory removed"
app_has cpu.max "max 100000" "build_cpus removed"

# The owner's own limits for app.slice are back when a key is gone, each on its own. Their
# file sorts before those of systemctl set-property (50-...), which so win while they exist.
own_dropin=/etc/systemd/user/app.slice.d/10-tc-e2e.conf
reload_worker() { as_worker env XDG_RUNTIME_DIR="/run/user/$uid" systemctl --user daemon-reload; }
set_by_builds() { # WANT WHEN: the files that builds have systemd write
    local got
    got=$(sudo ls "/run/user/$uid/systemd/user.control/app.slice.d" 2>/dev/null | xargs) || true
    [ "$got" = "$1" ] || die "$2: the files for app.slice are '$got', want '$1'"
}
capped_as() { # WHEN MEMORY SWAP CPU FILES: after a build
    cap_build 'echo small'
    [ "$rc" -eq 0 ] || die "$1: a small build failed ($rc)"
    app_has memory.max "$2" "$1"
    app_has memory.swap.max "$3" "$1"
    app_has cpu.max "$4" "$1"
    set_by_builds "$5" "$1"
}
sudo mkdir -p "${own_dropin%/*}"
printf '[Slice]\nMemoryMax=3G\nMemorySwapMax=1G\nCPUQuota=150%%\n' | sudo tee "$own_dropin" >/dev/null
reload_worker
owner_limits build_memory=512m build_cpus=1
capped_as "both keys over the owner's" 536870912 0 "100000 100000" \
    "50-CPUQuota.conf 50-MemoryMax.conf 50-MemorySwapMax.conf"
# That was set directly; a reload goes by the files. The kernel can follow a moment later.
reload_worker
sleep 2
app_has memory.max 536870912 "both keys, after a reload"
app_has memory.swap.max 0 "both keys, after a reload"
app_has cpu.max "100000 100000" "both keys, after a reload"
owner_limits build_cpus=1
capped_as "only build_memory removed" 3221225472 1073741824 "100000 100000" 50-CPUQuota.conf
owner_limits build_memory=512m
capped_as "only build_cpus removed" 536870912 0 "150000 100000" "50-MemoryMax.conf 50-MemorySwapMax.conf"
owner_limits '# no limits'
capped_as "both keys removed" 3221225472 1073741824 "150000 100000" ""
sudo rm -- "$own_dropin"
sudo rmdir -- "${own_dropin%/*}" 2>/dev/null || true
reload_worker
sudo rm -- "$limits_file"

# --- The dependency cache -----------------------------------------------------

# A pip project run twice with --cache: the second run takes its files from the
# cache. The times are printed, not compared: they depend on the network.
mkdir "$tmp/pip" "$tmp/other"
echo numpy==2.3.5 >"$tmp/pip/requirements.txt"
pip_run() { # LABEL: output in $tmp/pip.out
    local start
    start=$(date +%s%3N)
    client --image "$image" run --cache --src "$tmp/pip" -- sh -c \
        'python3 -m venv /tmp/venv && /tmp/venv/bin/pip install --only-binary :all: -r requirements.txt' \
        >"$tmp/pip.out" 2>&1 || { cat "$tmp/pip.out" >&2; die "pip run $1 failed"; }
    cat "$tmp/pip.out"
    echo "e2e: pip run $1 took $(($(date +%s%3N) - start)) ms"
}
pip_run "with an empty cache"
grep -F 'Downloading numpy-' "$tmp/pip.out" >/dev/null || die "the first pip run did not download"
pip_run "with the cache"
grep -F 'Using cached numpy-' "$tmp/pip.out" >/dev/null || die "the second pip run did not use the cache"
if grep -F 'Downloading numpy-' "$tmp/pip.out" >/dev/null; then die "the second pip run downloaded again"; fi

# Another project's key gives another cache.
c=$(client begin --cache --src "$tmp/pip")
client exec "$c" -- test -d /cache/pip || die "a session with the same key does not see the cache"
o=$(client begin --cache --src "$tmp/other")
got=$(client exec "$o" -- ls -A /cache)
[ -z "$got" ] || die "a session with another key sees: $got"
client end "$o"

client cache clear --src "$tmp/pip"
pip_run "after cache clear"
grep -F 'Downloading numpy-' "$tmp/pip.out" >/dev/null || die "pip did not download after cache clear"
if grep -F 'Using cached' "$tmp/pip.out" >/dev/null; then die "the cache is left after cache clear"; fi

# The smallest limit that the installer takes. fallocate takes the blocks without
# writing them, and they count like written ones.
sudo "$root/install.sh" --key "$tmp/key.pub" --cache-max-gb 1
status=$("$tmp/ssh" tc status)
grep -xF 'cache_max_gb=1' <<<"$status" >/dev/null || die "status does not report the cache limit"
cache=/home/worker/cache/$(sudo cat "/home/worker/work/$c.cache")
over_cap() { # SCRIPT: the job leaves the cache over the limit, and it is emptied
    sudo test -d "$cache" || die "no cache at $cache"
    client exec "$c" -- sh -c "$1" 2>"$tmp/err" || { cat "$tmp/err" >&2; die "$1: the job failed"; }
    cat "$tmp/err" >&2
    grep -F 'the dependency cache was over 1 GB and was emptied' "$tmp/err" >/dev/null ||
        die "$1: a cache over the limit was not emptied"
    if sudo test -e "$cache" || sudo test -e "$cache.old"; then die "$1: the cache is left"; fi
}
over_cap 'fallocate -l 1100M /cache/big'

# What only rootlesskit can measure and remove: the large file is in a folder
# without permissions, beside a file of another user of the container.
printf 'FROM ubuntu:24.04\nUSER 1000\n' >"$tmp/app/Dockerfile"
client put "$c" --src "$tmp/app"
client docker --id "$c" -- build -t tc-e2e-cache-user .
client exec "$c" -- sh -c 'mkdir /cache/open /cache/locked && chmod 777 /cache/open'
client --image tc-e2e-cache-user exec "$c" -- sh -c 'mkdir /cache/open/theirs && touch /cache/open/theirs/f'
[ "$(sudo stat -c %u "$cache/open/theirs/f")" != "$uid" ] || die "no file of another uid in the cache"
over_cap 'fallocate -l 1100M /cache/locked/big && chmod 000 /cache/locked'
client end "$c"

client doctor

# This one is filtered, so there is a table to delete.
sudo nft list table inet taskcrane >/dev/null || die "no nft table before the last uninstall"
uninstall_and_check
echo "e2e: all checks passed"
