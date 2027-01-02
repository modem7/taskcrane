#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Turns a fresh Ubuntu or Debian machine into a Taskcrane worker. Run it as root:
#   sudo ./install.sh --key <public-key-file> [--allow-lan] [--cache-max-gb N]
#   sudo ./install.sh --upgrade [--cache-max-gb N]
#   sudo ./install.sh --uninstall
# It is meant for a machine or VM used for nothing else. It creates the user
# "worker", limits that user's ssh login to taskcrane-shell, installs rootless
# Docker for it, keeps its jobs off the local network (unless --allow-lan is
# given), starts the hourly clean-up and pulls the job images. Other
# users' ssh login and a rootful Docker are left alone. Safe to run again.
# Exit status: 0 done, 2 bad arguments (nothing changed), any other
# status: something failed.
# The last thing an install does is write /var/lib/taskcrane/install-done, which the
# "status" verb reports as firstboot=done.
set -euo pipefail
umask 022
# "su" without "-" on Debian keeps a PATH without the sbin folders.
PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin

# This release; the same as in pyproject.toml.
RELEASE=0.11.0
# The job image is modem7/tooling's linux-worker, at tag linux-worker-v0.4.0.
JOB_IMAGE=ghcr.io/modem7/tooling-linux-worker:0.4.0
# The job image of the releases that did not record theirs in job-image.
FIRST_JOB_IMAGE=ghcr.io/modem7/tooling-linux-worker:0.3.0
BASE_IMAGE=ubuntu:24.04
BUILDX_VERSION=v0.39.1
# From the release's checksums.txt. Renovate changes these with the version, and
# needs the version after each of them.
BUILDX_SHA256_AMD64=903090816da68f8bc1a2ff5346dd163a5adacfce4548d003c75df42cd47a9bf4 # v0.39.1
BUILDX_SHA256_ARM64=05c88e0f9152825e609a1cdb391faf14d5f94d23d071eaecb87bae69d98da8b8 # v0.39.1

PACKAGES=(uidmap iptables nftables dbus-user-session slirp4netns ca-certificates curl
    tar xz-utils rsync openssh-server procps iproute2 kmod)
KEY_OPTIONS=no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding
# Marks the account as ours, so that somebody else's "worker" is not taken over.
ACCOUNT_COMMENT="taskcrane worker"

STATE=/var/lib/taskcrane
RUNNING=/run/taskcrane-install.running
IMAGE_LIST=/etc/taskcrane/images
CACHE_MAX_FILE=/etc/taskcrane/cache-max
LIMITS_FILE=/etc/taskcrane/limits
KEY_FILE=/etc/ssh/authorized_keys.d/worker
DROP_IN=/etc/ssh/sshd_config.d/99-taskcrane.conf
WORKER_HOME=/home/worker
# "START COUNT": the subordinate uids that worker had at the last install or upgrade.
ID_RANGE=$STATE/id-range
PROC=/proc
LOCK_FILE=/run/taskcrane-install.lock
# How long to wait for another apt or dpkg.
LOCK_SECONDS=300

say() { echo "install.sh: $*"; }
warn() { echo "install.sh: warning: $*" >&2; }
die() { echo "install.sh: $*" >&2; exit 1; }
usage() {
    cat <<'EOT'
usage: sudo ./install.sh --key <public-key-file> [--allow-lan] [--cache-max-gb N]
       sudo ./install.sh --upgrade [--cache-max-gb N]
       sudo ./install.sh --uninstall
  --key        the public ssh key that may use the worker. Over an older
               worker it can restart Docker once, which stops running jobs.
  --allow-lan  let jobs reach the local network. Without it they cannot; a
               later --key run without it turns the filter back on.
  --cache-max-gb
               the largest size of one project's dependency cache, in GB (5 if
               never given). A later run without it keeps the setting.
  --upgrade    bring an installed worker to this release, with the latest
               rootless Docker. Keys, network settings and added images stay.
               Running jobs stop.
  --uninstall  remove the worker, its jobs and its settings. The apt packages
               stay.
EOT
}
bad_args() {
    echo "install.sh: $*" >&2
    usage >&2
    exit 2
}

# --- Checks: nothing is changed before all of these pass ---------------------

# Fills keys with "type base64" for each public key in the file.
keys=()
read_keys() {
    local file=$1 line
    local re='^((ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) AAAA[A-Za-z0-9+/]+=*)([[:space:]].*)?$'
    if [ ! -f "$file" ] || [ ! -r "$file" ]; then
        bad_args "cannot read key file $file"
    fi
    if grep -q -e '-----BEGIN' -- "$file"; then
        bad_args "$file holds a private key; give the public one (.pub)"
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
        [[ $line =~ $re ]] || bad_args "$file has a line that is not a public key"
        line=${BASH_REMATCH[1]}
        if command -v ssh-keygen >/dev/null && ! ssh-keygen -l -f - <<<"$line" >/dev/null 2>&1; then
            bad_args "$file has a line that is not a public key"
        fi
        keys+=("$line")
    done <"$file"
    [ "${#keys[@]}" -gt 0 ] || bad_args "no public key in $file"
}

egress=blocked
mode=install
# Empty: the file stays as it is, and without one the worker's limit is 5 GB.
cache_max_gb=
parse_args() {
    local key_file='' other=''
    while [ $# -gt 0 ]; do
        case "$1" in
            --key)
                [ $# -ge 2 ] || bad_args "--key needs a file"
                key_file=$2 other=$1
                shift 2 ;;
            --allow-lan)
                egress=open other=$1
                shift ;;
            --cache-max-gb)
                # What taskcrane-shell and taskcrane-reap accept.
                [[ ${2:-} =~ ^[1-9][0-9]{0,4}$ ]] ||
                    bad_args "--cache-max-gb needs a whole number of GB from 1 to 99999"
                cache_max_gb=$2
                shift 2 ;;
            --upgrade|--uninstall)
                [ "$mode" = install ] || [ "--$mode" = "$1" ] ||
                    bad_args "$1 does not go with --$mode"
                mode=${1#--}
                shift ;;
            -h|--help)
                usage
                exit 0 ;;
            *) bad_args "unknown argument $1" ;;
        esac
    done
    if [ "$mode" != install ]; then
        [ -z "$other" ] || bad_args "--$mode does not go with $other"
        [ "$mode" != uninstall ] || [ -z "$cache_max_gb" ] ||
            bad_args "--uninstall does not go with --cache-max-gb"
        return 0
    fi
    [ -n "$key_file" ] || bad_args "--key is required"
    read_keys "$key_file"
}

# Held on fd 9 until this script exits.
take_run_lock() {
    exec 9>"$LOCK_FILE"
    flock -n 9 || die "another run of this script is still going"
}

# Refuses a user, group or home called worker that this script did not make.
check_account() {
    local entry
    if entry=$(getent passwd worker); then
        [ "$(cut -d: -f5 <<<"$entry")" = "$ACCOUNT_COMMENT" ] ||
            die "a user \"worker\" that this script did not create exists already"
        return 0
    fi
    if getent group worker >/dev/null; then
        die "a group \"worker\" that this script did not create exists already"
    fi
    if [ -e "$WORKER_HOME" ] || [ -L "$WORKER_HOME" ]; then
        die "$WORKER_HOME exists already, but the user \"worker\" does not"
    fi
}

# For an upgrade. Takes the filter setting over from the install.
check_installed() {
    if ! getent passwd worker >/dev/null || [ ! -f "$IMAGE_LIST" ] || [ ! -f "$KEY_FILE" ]; then
        die "no finished install to upgrade; install it first (--key)"
    fi
    [ "$(cat /etc/taskcrane/egress 2>/dev/null)" != open ] || egress=open
}

check_os() {
    local os
    # shellcheck source=/dev/null
    os=$(. "${OS_RELEASE:-/etc/os-release}" && echo "${ID:-} ${VERSION_ID:-}")
    case "$os" in
        "ubuntu 24.04"|"ubuntu 26.04"|"debian 13") ;;
        *) die "needs Ubuntu 24.04 or 26.04, or Debian 13, this is: $os" ;;
    esac
}

check_machine() {
    [ "$(id -u)" -eq 0 ] || die "run it as root (sudo)"
    # First: a run that is still going has made half of what is checked here.
    take_run_lock
    check_os
    case "$(uname -m)" in
        x86_64|aarch64) ;;
        *) die "needs an amd64 or arm64 machine, this is: $(uname -m)" ;;
    esac
    [ -d /run/systemd/system ] || die "needs a machine that runs systemd"
    check_account
    [ "$mode" != upgrade ] || check_installed
    [ -f "$src/taskcrane-shell" ] || die "no worker files in $src; run it from a full copy of the repo"
}

# --- Steps -------------------------------------------------------------------

# Runs on every exit once the work has started.
finished=0
tmp=
finish() {
    local rc=$?
    trap - EXIT
    [ -z "$tmp" ] || rm -rf -- "$tmp"
    rm -f "$RUNNING"
    if [ "$finished" -eq 1 ]; then
        say "done"
        exit 0
    fi
    date -u +%Y-%m-%dT%H:%M:%SZ >"$STATE/install-failed" || true
    echo "install.sh: FAILED, see the messages above; it is safe to run again" >&2
    [ "$rc" -ne 0 ] || rc=1
    exit "$rc"
}

# DPkg::Lock::Timeout does nothing for the lock that update takes, so wait here.
apt_update() {
    local deadline=$((SECONDS + LOCK_SECONDS)) rc
    while true; do
        rc=0
        LC_ALL=C apt-get update -q 2>&1 | tee "$tmp/apt-update" || rc=$?
        [ "$rc" -ne 0 ] || return 0
        grep -qF 'Could not get lock' "$tmp/apt-update" || return "$rc"
        [ "$SECONDS" -lt "$deadline" ] || return "$rc"
        sleep 5
    done
}

install_packages() {
    say "installing packages"
    # NEEDRESTART_SUSPEND: do not restart the machine's other services.
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1
    apt_update
    apt-get install -y -q --no-upgrade -o DPkg::Lock::Timeout="$LOCK_SECONDS" "${PACKAGES[@]}"
}

# Rootless Docker needs 65536 subordinate ids. useradd normally adds them; if
# not, take the first range after everybody else's.
add_id_range() { # FILE USERMOD_OPTION
    local start
    # A line may name the user or give its uid.
    if grep -qE "^(worker|$(id -u worker)):" "$1"; then return 0; fi
    start=$(awk -F: 'BEGIN { s = 100000 } $2 + $3 > s { s = $2 + $3 } END { print s }' "$1")
    usermod "$2" "$start-$((start + 65535))" worker
}

create_user() {
    # Locked account: key login only, no password, no sudo.
    touch /etc/subuid /etc/subgid
    if ! id worker >/dev/null 2>&1; then
        useradd --create-home --home-dir "$WORKER_HOME" --shell /bin/sh \
            --comment "$ACCOUNT_COMMENT" worker
    fi
    passwd -l worker >/dev/null
    add_id_range /etc/subuid --add-subuids
    add_id_range /etc/subgid --add-subgids
    # For an uninstall after the account, and this line with it, was removed by hand.
    awk -F: -v uid="$(id -u worker)" '$1 == "worker" || $1 == uid { print $2, $3; exit }' \
        /etc/subuid >"$ID_RANGE"
}

# For an upgrade: puts this release's job image where the list has the one of the
# release before. Other lines stay, and a list without the old one is not changed.
swap_job_image() {
    local old have=0
    old=$(cat "$STATE/job-image" 2>/dev/null || true)
    old=${old:-$FIRST_JOB_IMAGE}
    [ "$old" != "$JOB_IMAGE" ] || return 0
    if grep -qxF -- "$JOB_IMAGE" "$IMAGE_LIST"; then have=1; fi
    awk -v old="$old" -v new="$JOB_IMAGE" -v have="$have" \
        '$0 == old { if (!have) print new; have = 1; next } { print }' "$IMAGE_LIST" >"$IMAGE_LIST.new"
    mv -f "$IMAGE_LIST.new" "$IMAGE_LIST"
}

install_files() {
    install -m 755 "$src/taskcrane-shell" "$src/taskcrane-reap" /usr/local/bin/
    install -d -m 755 /etc/systemd/user /etc/modules-load.d /etc/taskcrane
    install -m 644 "$src/taskcrane-reap.service" "$src/taskcrane-reap.timer" /etc/systemd/user/
    install -m 644 "$src/nf_tables.conf" /etc/modules-load.d/taskcrane.conf
    if [ -n "$cache_max_gb" ]; then
        # One that a broken-off run left would keep its mode.
        rm -f "$CACHE_MAX_FILE.new"
        echo "$cache_max_gb" >"$CACHE_MAX_FILE.new"
        mv -f "$CACHE_MAX_FILE.new" "$CACHE_MAX_FILE"
    fi
    # The owner's to edit, so one that is there stays. Read by the shell for each job.
    [ -e "$LIMITS_FILE" ] || [ -L "$LIMITS_FILE" ] || cat >"$LIMITS_FILE" <<'EOT'
# Limits for jobs. To set one, remove the "#" before it and change the value: no
# spaces around "=", and no comment after it. It counts from the next job. A line that
# is not valid stops every job until it is corrected.
# Memory of one job, from 6m to 4095p. Default: 4g
#memory=4g
# CPUs of one job, at least 0.01 and never more than the machine has. Default: 4
#cpus=4
# Processes and threads of one job, at most 4194304. Default: 512
#pids=512
# Longest time of one job in seconds; more than 7200 has no effect. Default: 7200
#max_seconds=7200
# Memory of all builds together, not of each one, from 512m to 8191p. The Docker daemons
# count too, so leave some for them. When it runs out, any build can fail. Default: none
#build_memory=8g
# CPUs of all builds and the Docker daemons together, at least 0.01. Default: none
# The cap stays on between builds and slows dockerd, so a low value slows every
# job. A reboot clears it, and so can a daemon-reload if you have an app.slice
# limit of your own, until the next build sets it again.
#build_cpus=4
EOT
    # Images the worker keeps pulled, also read by the shell and the reaper. A
    # list that is there already may have been edited, so it stays.
    [ -f "$IMAGE_LIST" ] || printf '%s\n' "$JOB_IMAGE" "$BASE_IMAGE" >"$IMAGE_LIST"
    if grep -qxF -- "$JOB_IMAGE" "$IMAGE_LIST"; then
        # Tells the next upgrade which line to replace.
        echo "$JOB_IMAGE" >"$STATE/job-image"
    else
        warn "$IMAGE_LIST was kept and does not list $JOB_IMAGE, this version's job image"
    fi
}

# Before Docker is there, so that no job ever runs unfiltered. An allow list
# that is there already stays.
install_egress() {
    local dir=/etc/taskcrane user_dir=/etc/systemd/system/user@$uid.service.d
    say "local network for jobs: $egress"
    install -m 755 "$src/taskcrane-egress" /usr/local/sbin/
    install -m 644 "$src/taskcrane-egress.service" "$src/taskcrane-egress-watch.service" /etc/systemd/system/
    echo "$egress" >"$dir/egress.new"
    mv -f "$dir/egress.new" "$dir/egress"
    [ -f "$dir/egress-allow" ] || cat >"$dir/egress-allow" <<'EOT'
# Local addresses that jobs may reach although the filter is on: one IP or
# CIDR per line. After a change: systemctl restart taskcrane-egress
EOT
    # Docker starts at boot with worker's user manager, so that has to wait for
    # the filter. Wants, not Requires: a failed load must not stop the manager.
    install -d -m 755 "$user_dir"
    cat >"$user_dir/taskcrane.conf" <<'EOT'
[Unit]
Wants=taskcrane-egress.service
After=taskcrane-egress.service
EOT
    systemctl daemon-reload
    systemctl enable taskcrane-egress.service taskcrane-egress-watch.service
    # restart, not start: a second run must load what it has just written.
    systemctl restart taskcrane-egress.service taskcrane-egress-watch.service
}

# Root-owned, so worker cannot change it. The forced command comes from the
# sshd drop-in. Other keys in the file stay; ours is written once.
install_key() {
    local key
    install -d -m 755 /etc/ssh/authorized_keys.d
    [ -f "$KEY_FILE" ] || install -m 644 /dev/null "$KEY_FILE"
    for key in "${keys[@]}"; do
        {
            awk -v blob="${key#* }" 'NF { for (i = 1; i <= NF; i++) if ($i == blob) next; print }' "$KEY_FILE"
            printf '%s %s\n' "$KEY_OPTIONS" "$key"
        } >"$KEY_FILE.new"
        mv -f "$KEY_FILE.new" "$KEY_FILE"
    done
}

sshd_config_ok() {
    /usr/sbin/sshd -t || return 1
    # A valid file that sshd does not include would do nothing.
    /usr/sbin/sshd -T -C user=worker,host=localhost,addr=127.0.0.1 |
        grep -xF 'forcecommand /usr/local/bin/taskcrane-shell' >/dev/null
}

configure_sshd() {
    say "limiting worker's ssh login to taskcrane-shell"
    # sshd -t needs this folder, which is missing until ssh.service first starts.
    install -d -m 755 /run/sshd
    install -m 644 "$src/99-taskcrane.conf" "$DROP_IN"
    if ! sshd_config_ok; then
        rm -f "$DROP_IN"
        die "sshd does not accept $DROP_IN; removed it and did not reload sshd"
    fi
    # Does nothing when sshd is started per connection and is not running now.
    systemctl try-reload-or-restart ssh.service
    warn_login_lists
}

# sshd refuses a user that AllowUsers or AllowGroups leaves out. Those lists are
# the owner's, so this only warns.
warn_login_lists() {
    local config option key value name found values names
    config=$(/usr/sbin/sshd -T -C user=worker,host=localhost,addr=127.0.0.1) || return 0
    for option in AllowUsers AllowGroups; do
        found='' names=(worker)
        [ "$option" = AllowUsers ] || read -ra names <<<"$(id -Gn worker)"
        while read -r key value; do
            [ "$key" = "${option,,}" ] || continue
            [ -n "$found" ] || found=no
            read -ra values <<<"$value"
            for value in "${values[@]}"; do
                # USER@HOST counts: which host the client is on is not known here.
                [ "$option" = AllowGroups ] || value=${value%%@*}
                for name in "${names[@]}"; do
                    # The value is a pattern.
                    # shellcheck disable=SC2053
                    [[ $name != $value ]] || found=yes
                done
            done
        done <<<"$config"
        [ "$found" != no ] || warn "sshd's $option leaves worker out, so its key cannot log in; add worker to it"
    done
}

# Rootless Docker's installer wants nf_tables loaded, and Ubuntu's AppArmor
# may block user namespaces unless the profile for worker's rootlesskit is
# loaded. Only that profile is loaded: a reload of all can fail on another one.
prepare_kernel() {
    local restricted=/proc/sys/kernel/apparmor_restrict_unprivileged_userns
    modprobe nf_tables
    if [ -r "$restricted" ] && [ "$(cat "$restricted")" = 1 ]; then
        install -m 644 "$src/home.worker.bin.rootlesskit" /etc/apparmor.d/home.worker.bin.rootlesskit
        apparmor_parser -r /etc/apparmor.d/home.worker.bin.rootlesskit
    fi
}

# Anything in worker's home is written through this, never as root: a link
# that a job managed to leave there must not lead root elsewhere. Nothing of the
# caller's environment is passed on but the proxy settings: some of it points into
# the caller's own home. Nor is fd 9: a child that stays would hold the run lock.
# Each command gets a session of its own, and the system's programs before ~/bin.
# It is waited for in the background, because bash runs a trap only between commands:
# Ctrl-C, a hangup or a TERM stops the command and then this script.
as_worker() {
    local rc=0
    trap 'stop_step INT' INT
    trap 'stop_step TERM' TERM
    trap 'stop_step HUP' HUP
    runuser -u worker -- setsid --wait env -i \
        HOME="$WORKER_HOME" USER=worker LOGNAME=worker \
        XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
        DOCKER_HOST="unix:///run/user/$uid/docker.sock" \
        PATH="/usr/local/bin:/usr/bin:/bin:$WORKER_HOME/bin" \
        ${http_proxy:+"http_proxy=$http_proxy"} \
        ${https_proxy:+"https_proxy=$https_proxy"} \
        ${no_proxy:+"no_proxy=$no_proxy"} \
        "$@" <&0 9>&- &
    wait "$!" || rc=$?
    trap - INT TERM HUP
    return "$rc"
}

# Stops the running command of as_worker with all of its session, then this shell.
stop_step() { # SIGNAL
    local pid pids found sids='' _
    trap '' INT TERM HUP
    # A command that has only just started may have no session of its own yet.
    for _ in $(seq 1 20); do
        # Empty when no command runs.
        pid=$(jobs -pr)
        [ -n "$pid" ] || break
        pids=$pid found=$pid
        while found=$(pgrep -d, -P "$found"); do pids+=,$found; done
        # Only a session that one of these processes leads: never the caller's own.
        sids=$(ps -o pid=,sid= -p "$pids" | awk '$1 == $2 { print $1 }' | paste -sd, -) || true
        [ -z "$sids" ] || break
        sleep 0.1
    done
    if [ -n "$sids" ]; then
        pkill -TERM -s "$sids" || true
        for _ in $(seq 1 20); do
            pgrep -s "$sids" >/dev/null || break
            sleep 0.1
        done
        pkill -KILL -s "$sids" || true
    elif [ -n "$pid" ]; then
        kill "$pid" || true
    fi
    trap - "$1"
    kill -s "$1" "$BASHPID"
}

wait_for_socket() { # PATH
    local _
    for _ in $(seq 1 30); do
        [ ! -S "$1" ] || return 0
        sleep 1
    done
    die "$1 did not appear"
}

install_docker() {
    local units=$WORKER_HOME/.config/systemd/user
    local conf=$units/docker.service.d/taskcrane.conf want changed=0
    local daemon=$WORKER_HOME/.config/docker/daemon.json
    say "installing rootless Docker for worker"

    # Keep the user manager running with no login, so Docker starts at boot.
    loginctl enable-linger worker
    systemctl start "user@$uid.service"
    wait_for_socket "/run/user/$uid/bus"

    # Name the network driver instead of leaving it to what is installed: the
    # traffic of a user-space one leaves the machine as the user worker, which
    # is what taskcrane-egress filters. The other two keep containers, and
    # dockerd with its builds, away from services on the machine's loopback.
    want=$'[Service]\nEnvironment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns'
    want+=$'\nEnvironment=DOCKERD_ROOTLESS_ROOTLESSKIT_DISABLE_HOST_LOOPBACK=true'
    want+=$'\nEnvironment=DOCKERD_ROOTLESS_ROOTLESSKIT_DETACH_NETNS=false'
    # The unit gives up after 3 starts in 60 seconds, and builds that run out of memory
    # can stop dockerd more often than that. It would then stay down until the owner acted.
    want+=$'\n[Unit]\nStartLimitIntervalSec=0'
    if [ "$(as_worker cat "$conf" 2>/dev/null || true)" != "$want" ]; then
        as_worker mkdir -p "${conf%/*}"
        as_worker tee "$conf" >/dev/null <<<"$want"
        changed=1
    fi

    # Each session has a network of its own, and Docker's own address ranges are enough
    # for 30. These are enough for 255. A file that is there already is the owner's.
    # So is a pool in a flag, and dockerd does not start with one in both places.
    if grep -q '^[^#;]*--default-address-pool' <<<"$(as_worker systemctl --user cat docker.service 2>/dev/null || true)"; then
        warn "docker.service sets --default-address-pool, so $daemon was left as it is; jobs of new sessions fail once that pool is used up"
    elif as_worker test -e "$daemon" || as_worker test -L "$daemon"; then
        as_worker grep -qs '"default-address-pools"' "$daemon" ||
            warn "$daemon was kept and sets no \"default-address-pools\", so jobs of new sessions fail once about 30 sessions are open"
    else
        as_worker mkdir -p "${daemon%/*}"
        as_worker tee "$daemon.new" >/dev/null \
            <<<'{"default-address-pools":[{"base":"10.201.0.0/16","size":24}]}'
        as_worker mv -f "$daemon.new" "$daemon"
        changed=1
    fi

    # Docker's own installer (binaries go to ~/bin). It does nothing while there is a
    # dockerd, so an upgrade takes that away; a later run then goes on from here if this
    # one stops. It writes the unit last, so without a unit an earlier run stopped half
    # way: start over.
    if [ "$mode" = upgrade ] || [ ! -f "$units/docker.service" ] || [ ! -x "$WORKER_HOME/bin/dockerd" ]; then
        if [ -f "$units/docker.service" ]; then as_worker systemctl --user stop docker.service </dev/null; fi
        as_worker rm -f "$WORKER_HOME/bin/dockerd"
        # It starts Docker, and with the settings above: it reloads only for a unit that it
        # wrote. No restart after that: it has just started.
        as_worker systemctl --user daemon-reload </dev/null
        as_worker bash -c 'set -o pipefail; curl -fsSL https://get.docker.com/rootless | sh' </dev/null
        changed=0
    fi
    as_worker systemctl --user daemon-reload </dev/null
    if [ "$changed" -eq 1 ]; then as_worker systemctl --user restart docker.service </dev/null; fi
    as_worker systemctl --user enable --now docker.service </dev/null
    wait_for_socket "/run/user/$uid/docker.sock"
    pgrep -u worker -f -- 'rootlesskit .*--net=slirp4netns' >/dev/null ||
        die "rootless Docker does not use the slirp4netns network driver"
    if pgrep -u worker -f -- 'rootlesskit .*--detach-netns' >/dev/null; then
        die "rootless Docker runs with --detach-netns, which lets builds reach this machine's loopback"
    fi
}

# The rootless installer ships no buildx, and without it `docker build` fails: the
# worker's shell does not let docker fall back to its legacy builder. The other verbs
# still work, so a failure here only warns.
install_buildx() {
    local plugin=$WORKER_HOME/.docker/cli-plugins/docker-buildx
    local asset=buildx-$BUILDX_VERSION.linux-amd64 sum=$BUILDX_SHA256_AMD64
    if [ "$(uname -m)" = aarch64 ]; then
        asset=buildx-$BUILDX_VERSION.linux-arm64 sum=$BUILDX_SHA256_ARM64
    fi
    if as_worker sha256sum "$plugin" 2>/dev/null | grep "^$sum " >/dev/null &&
        [ -x "$plugin" ]; then
        return 0
    fi
    say "installing buildx $BUILDX_VERSION"
    if ! {
        curl -fsSL -o "$tmp/buildx" \
            "https://github.com/docker/buildx/releases/download/$BUILDX_VERSION/$asset" &&
            echo "$sum  $tmp/buildx" | sha256sum -c --quiet - &&
            as_worker mkdir -p "${plugin%/*}" &&
            as_worker tee "$plugin.new" <"$tmp/buildx" >/dev/null &&
            as_worker chmod 755 "$plugin.new" &&
            as_worker mv -f "$plugin.new" "$plugin"
    }; then
        warn "could not install buildx $BUILDX_VERSION; if the worker has none or an old one, docker build fails until you run this again"
    fi
}

# A registry outage must not make the worker unusable, so this only warns.
pull_images() {
    local img docker=$WORKER_HOME/bin/docker
    # As in taskcrane-shell.
    as_worker test -x "$docker" || docker=docker
    while read -r img; do
        [ -n "$img" ] || continue
        say "pulling $img"
        as_worker timeout 600 "$docker" pull --quiet "$img" >/dev/null </dev/null ||
            warn "could not pull $img"
    done <"$IMAGE_LIST"
}

# --- Uninstall ---------------------------------------------------------------
# Every step has to work when what it removes is gone already: a run that broke
# off is finished by the next one.

# Sets uid, or leaves it empty when only the account is gone.
uid=
check_uninstall() {
    local entry
    [ "$(id -u)" -eq 0 ] || die "run it as root (sudo)"
    take_run_lock
    if entry=$(getent passwd worker); then
        check_account
        if [ "$(cut -d: -f6 <<<"$entry")" != "$WORKER_HOME" ] || [ -L "$WORKER_HOME" ]; then
            die "worker's home is not $WORKER_HOME, or that is a link; nothing was removed"
        fi
        uid=$(cut -d: -f3 <<<"$entry")
        [[ $uid =~ ^[1-9][0-9]*$ ]] || die "worker has the uid $uid; nothing was removed"
    elif [ ! -d "$STATE" ]; then
        rm -f "$LOCK_FILE"
        say "nothing to uninstall"
        exit 0
    fi
}

reload_sshd() {
    # No sshd: an install that stopped before its packages were there.
    [ ! -x /usr/sbin/sshd ] || systemctl try-reload-or-restart ssh.service
}

# The key file only. The drop-in stays while the account does: it is what keeps
# sshd from reading a key that a job left in worker's own home.
remove_ssh_access() {
    rm -f "$KEY_FILE" "$KEY_FILE.new"
    # Only if it is empty: it may hold other users' keys.
    rmdir /etc/ssh/authorized_keys.d 2>/dev/null || true
    reload_sshd
}

# After the account is gone.
remove_sshd_dropin() {
    rm -f "$DROP_IN"
    reload_sshd
}

# Sets remembered to "FIRST LAST", the remembered subordinate uids, or to nothing: when
# the file is not as create_user wrote it, when /etc/subuid (or the file given) has a
# line for worker, and when somebody else has any of the ids now. That last one holds
# for the whole run: the process that showed it may end before the others are looked at.
remembered=
foreign_range=0
remember_ids() { # SUBUID-FILE PROCESSES
    local range first last id ids
    remembered=
    [ "$foreign_range" -eq 0 ] || return 0
    range=$(cat "$ID_RANGE" 2>/dev/null) || return 0
    [[ $range =~ ^([1-9][0-9]{0,9})\ ([1-9][0-9]{0,9})$ ]] || return 0
    first=${BASH_REMATCH[1]}
    last=$((first + BASH_REMATCH[2] - 1))
    awk -F: -v uid="$uid" '$1 == "worker" || $1 == uid { bad = 1 } END { exit bad }' "$1" || return 0
    awk -F: -v first="$first" -v last="$last" '
        $2 + 0 <= last + 0 && $2 + $3 > first + 0 { bad = 1 }
        END { exit bad }' "$1" || foreign_range=1
    # An account of its own in the range is somebody else's too.
    getent passwd | awk -F: -v first="$first" -v last="$last" '
        $3 + 0 >= first + 0 && $3 + 0 <= last + 0 { bad = 1 }
        END { exit bad }' || foreign_range=1
    # That list leaves out accounts of LDAP and the like, so ask for each uid in use.
    ids=$(awk -v uid="$uid" -v first="$first" -v last="$last" '
        { for (i = 2; i <= 5; i++)
            if ($i != uid && $i + 0 >= first + 0 && $i + 0 <= last + 0 && !seen[$i]++) print $i
        }' <<<"$2")
    for id in $ids; do
        if getent passwd "$id" >/dev/null; then foreign_range=1; fi
    done
    if [ "$foreign_range" -eq 1 ]; then
        warn "the ids $first to $last, once worker's, are somebody else's now; left their processes alone"
        return 0
    fi
    remembered="$first $last"
}

# Whether a process is in a container of the machine's own Docker. Worker's Docker is
# below user.slice, so the path counts from its start.
in_system_docker() { # PID
    grep -qsE '^[0-9]+:[^:]*:/(system\.slice/docker-[^/]+\.scope|docker/[^/]+)(/|$)' "$PROC/$1/cgroup"
}

# Sets found to the processes of worker and of its subordinate uids, which containers
# run as. Not for a subshell, which would forget foreign_range. With spare_docker set, not
# those in the machine's own Docker.
spare_docker=
worker_pids() {
    local subuid=/etc/subuid processes
    [ -f "$subuid" ] || subuid=/dev/null
    processes=$(ps -e -o pid= -o ruid= -o euid= -o suid= -o fsuid=)
    remember_ids "$subuid" "$processes"
    found=$(awk -v uid="$uid" -v remembered="$remembered" '
        BEGIN { if (split(remembered, r, " ") == 2) { n = 1; from[1] = r[1] + 0; to[1] = r[2] + 0 } }
        ids && ($1 == "worker" || $1 == uid) && $2 ~ /^[1-9][0-9]*$/ && $3 ~ /^[1-9][0-9]*$/ {
            n++; from[n] = $2; to[n] = $2 + $3 - 1 }
        ids { next }
        { for (i = 2; i <= 5; i++) {
            hit = $i == uid
            for (j = 1; j <= n; j++) if ($i >= from[j] && $i <= to[j]) hit = 1
            if (hit) { print $1; next }
        } }' ids=1 FS=: "$subuid" ids=0 FS=' ' - <<<"$processes" |
        while read -r pid; do
            if [ -z "$spare_docker" ] || ! in_system_docker "$pid"; then echo "$pid"; fi
        done)
}

# Stops worker's user manager, with Docker and the timer in it, and removes what
# could start something of worker's again. Nothing here runs as worker: a program
# that a job left in its home could hang this.
stop_worker() {
    local queued jobs=() spool=/var/spool/cron/atjobs
    # logind does not know the name when the account is gone.
    if getent passwd worker >/dev/null; then loginctl disable-linger worker; fi
    # systemd gives it 120 seconds, but the manager may ask for more.
    timeout 150 systemctl stop "user@$uid.service" ||
        warn "worker's user manager did not stop; its processes are killed instead"
    rm -f /var/spool/cron/crontabs/worker
    if command -v atq >/dev/null; then
        # Root sees every user's jobs: a line starts with the number and ends with the user.
        if ! queued=$(LC_ALL=C atq | awk '$1 ~ /^[0-9]+$/ && $NF == "worker" { print $1 }'); then
            warn "could not remove all of worker's at jobs: atq failed"
        elif [ -n "$queued" ]; then
            mapfile -t jobs <<<"$queued"
            atrm "${jobs[@]}" || warn "could not remove all of worker's at jobs; atq lists them"
        fi
    fi
    # atq names no user when the account is gone, but the job's file has the uid. A later
    # user with that uid would run it.
    [ ! -d "$spool" ] || find "$spool" -maxdepth 1 -type f -uid "$uid" -delete ||
        warn "could not remove worker's at jobs from $spool"
}

# Dies when something of worker's still runs, so that the filter stays.
stop_jobs() {
    local found pids=() _
    stop_worker
    for _ in $(seq 1 10); do
        worker_pids
        if [ -z "$found" ]; then
            # Before it was killed, a process may have set linger or a crontab again.
            stop_worker
            worker_pids
            [ -n "$found" ] || return 0
        fi
        mapfile -t pids <<<"$found"
        # One that has ended by now is no failure.
        kill -KILL "${pids[@]}" 2>/dev/null || true
        sleep 1
    done
    die "these processes of worker do not stop, so its network filter stays: ${pids[*]}"
}

# For when only the account is gone: its processes may still run. The uid is in
# the name of a folder that install_egress made, which remove_egress removes.
stop_old_jobs() {
    # The uid is nobody's now, so a container of the machine's own Docker may use it.
    local file uid spare_docker=1
    for file in /etc/systemd/system/user@*.service.d/taskcrane.conf; do
        uid=${file%.service.d/taskcrane.conf}
        uid=${uid##*/user@}
        [[ $uid =~ ^[1-9][0-9]*$ ]] || continue
        if getent passwd "$uid" >/dev/null; then
            warn "the uid $uid, once worker's, is another user's now; left its processes alone"
            continue
        fi
        stop_jobs
    done
}

remove_egress() {
    local unit file
    # The watch first: it would load the rules again.
    for unit in taskcrane-egress-watch.service taskcrane-egress.service; do
        [ ! -f "/etc/systemd/system/$unit" ] || systemctl disable --now "$unit"
        rm -f "/etc/systemd/system/$unit"
    done
    # The first line makes the delete work when there is no table.
    if command -v nft >/dev/null; then
        nft -f - <<<$'table inet taskcrane\ndelete table inet taskcrane'
    fi
    # By name, as the uid is not known when the account is gone.
    for file in /etc/systemd/system/user@*.service.d/taskcrane.conf; do
        [ -f "$file" ] || continue
        rm -f "$file"
        rmdir "${file%/*}" 2>/dev/null || true
    done
    rm -f /usr/local/sbin/taskcrane-egress /run/taskcrane-egress.lock
}

remove_account() {
    local file
    if [ -n "$uid" ]; then
        # Not left to userdel -r: that fails on a very deep tree, when the account
        # is gone already. Nothing of worker's runs now, so nothing can change it.
        [ ! -L "$WORKER_HOME" ] || die "$WORKER_HOME is a link now; it and the account were left"
        rm -rf --one-file-system -- "$WORKER_HOME" ||
            die "cannot remove $WORKER_HOME; if something is mounted in it, reboot and run this again"
    fi
    # Before userdel, while the uid is known: a line may give that.
    for file in /etc/subuid /etc/subgid; do
        [ ! -f "$file" ] || sed -i -E "/^(worker${uid:+|$uid}):/d" "$file"
    done
    # userdel leaves these, and a later install would bring them back to life.
    rm -f /var/spool/cron/crontabs/worker /var/lib/systemd/linger/worker
    if [ -n "$uid" ]; then
        # For the mail spool. It says that there is no home, but does not fail.
        userdel -r worker
        if getent group worker >/dev/null; then groupdel worker; fi
        return 0
    fi
    if getent group worker >/dev/null; then
        warn "left the group \"worker\": there is no such user, so it may not be Taskcrane's"
    fi
    if [ -e "$WORKER_HOME" ] || [ -L "$WORKER_HOME" ]; then
        warn "left $WORKER_HOME: there is no user \"worker\", so it may not be Taskcrane's"
    fi
}

remove_files() {
    local profile=/etc/apparmor.d/home.worker.bin.rootlesskit
    rm -f /usr/local/bin/taskcrane-shell /usr/local/bin/taskcrane-reap \
        /etc/systemd/user/taskcrane-reap.service /etc/systemd/user/taskcrane-reap.timer \
        /etc/modules-load.d/taskcrane.conf "$RUNNING"
    if [ -f "$profile" ]; then
        if grep -qF -- "$WORKER_HOME/bin/rootlesskit " /sys/kernel/security/apparmor/profiles 2>/dev/null; then
            apparmor_parser -R "$profile"
        fi
        rm -f "$profile"
    fi
    rm -rf -- /etc/taskcrane
    systemctl daemon-reload
}

uninstall() {
    trap '[ $? -eq 0 ] || echo "install.sh: uninstall FAILED, see the messages above; it is safe to run again" >&2' EXIT
    say "removing worker's ssh access"
    remove_ssh_access
    say "stopping its jobs and Docker"
    if [ -n "$uid" ]; then stop_jobs; else stop_old_jobs; fi
    say "removing the network filter, the account and the files"
    remove_egress
    remove_account
    remove_sshd_dropin
    remove_files
    # Last: without the account, this is what tells the next run to go on.
    rm -rf -- "$STATE"
    rm -f "$LOCK_FILE"
    say "uninstalled. These apt packages were kept: ${PACKAGES[*]}"
}

# --- Main --------------------------------------------------------------------

parse_args "$@"
if [ "$mode" = uninstall ]; then
    cd /
    check_uninstall
    uninstall
    exit 0
fi
src=$(cd "$(dirname "$0")" && pwd)/worker
check_machine

# worker may not be able to read the folder this was started from.
cd /
install -d -m 755 "$STATE"
trap finish EXIT
# In /run, so a reboot in the middle clears it.
: >"$RUNNING"
rm -f "$STATE/install-done" "$STATE/install-failed" "$STATE/release"
tmp=$(mktemp -d)

install_packages
create_user
uid=$(id -u worker)
as_worker mkdir -p "$WORKER_HOME/work"
[ "$mode" != upgrade ] || swap_job_image
install_files
install_egress
[ "$mode" = upgrade ] || install_key
configure_sshd
prepare_kernel
install_docker
install_buildx
as_worker systemctl --user enable --now taskcrane-reap.timer </dev/null
pull_images

echo "$RELEASE" >"$STATE/release"
date -u +%Y-%m-%dT%H:%M:%SZ >"$STATE/install-done"
finished=1
