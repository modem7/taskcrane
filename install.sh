#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Turns a fresh Ubuntu or Debian machine into a Taskcrane worker. Run it as root:
#   sudo ./install.sh --key <public-key-file> [--allow-lan]
# It is meant for a machine or VM used for nothing else. It creates the user
# "worker", limits that user's ssh login to taskcrane-shell, installs rootless
# Docker for it, keeps its jobs off the local network (unless --allow-lan is
# given), starts the hourly clean-up and pulls the job images. Other
# users' ssh login and a rootful Docker are left alone. Safe to run again.
# Exit status: 0 done, 2 bad arguments (nothing changed), any other
# status: something failed.
# The last thing it does is write /var/lib/taskcrane/install-done, which the
# "status" verb reports as firstboot=done.
set -euo pipefail
umask 022
# "su" without "-" on Debian keeps a PATH without the sbin folders.
PATH=$PATH:/usr/local/sbin:/usr/sbin:/sbin

# The job image is modem7/tooling's linux-worker, at tag linux-worker-v0.3.0.
JOB_IMAGE=ghcr.io/modem7/tooling-linux-worker:0.3.0
BASE_IMAGE=ubuntu:24.04
BUILDX_VERSION=v0.39.1
# linux-amd64, from the release's checksums.txt. Change it with the version.
BUILDX_SHA256=903090816da68f8bc1a2ff5346dd163a5adacfce4548d003c75df42cd47a9bf4

PACKAGES=(uidmap iptables nftables dbus-user-session slirp4netns ca-certificates curl
    tar xz-utils rsync openssh-server procps iproute2 kmod)
KEY_OPTIONS=no-pty,no-port-forwarding,no-agent-forwarding,no-X11-forwarding
# Marks the account as ours, so that somebody else's "worker" is not taken over.
ACCOUNT_COMMENT="taskcrane worker"

STATE=/var/lib/taskcrane
RUNNING=/run/taskcrane-install.running
IMAGE_LIST=/etc/taskcrane/images
KEY_FILE=/etc/ssh/authorized_keys.d/worker
DROP_IN=/etc/ssh/sshd_config.d/99-taskcrane.conf
WORKER_HOME=/home/worker
LOCK_FILE=/run/taskcrane-install.lock
# How long to wait for another apt or dpkg.
LOCK_SECONDS=300

say() { echo "install.sh: $*"; }
warn() { echo "install.sh: warning: $*" >&2; }
die() { echo "install.sh: $*" >&2; exit 1; }
usage() {
    cat <<'EOT'
usage: sudo ./install.sh --key <public-key-file> [--allow-lan]
  --key        the public ssh key that may use the worker
  --allow-lan  let jobs reach the local network. Without it they cannot; a
               later run without it turns the filter back on.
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
parse_args() {
    local key_file=
    while [ $# -gt 0 ]; do
        case "$1" in
            --key)
                [ $# -ge 2 ] || bad_args "--key needs a file"
                key_file=$2
                shift 2 ;;
            --allow-lan)
                egress=open
                shift ;;
            -h|--help)
                usage
                exit 0 ;;
            *) bad_args "unknown argument $1" ;;
        esac
    done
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
    [ "$(uname -m)" = x86_64 ] || die "needs an amd64 machine, this is: $(uname -m)"
    [ -d /run/systemd/system ] || die "needs a machine that runs systemd"
    check_account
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
}

install_files() {
    install -m 755 "$src/taskcrane-shell" "$src/taskcrane-reap" /usr/local/bin/
    install -d -m 755 /etc/systemd/user /etc/modules-load.d /etc/taskcrane
    install -m 644 "$src/taskcrane-reap.service" "$src/taskcrane-reap.timer" /etc/systemd/user/
    install -m 644 "$src/nf_tables.conf" /etc/modules-load.d/taskcrane.conf
    # Images the worker keeps pulled, also read by the shell and the reaper. A
    # list that is there already may have been edited, so it stays.
    [ -f "$IMAGE_LIST" ] || printf '%s\n' "$JOB_IMAGE" "$BASE_IMAGE" >"$IMAGE_LIST"
    grep -qxF -- "$JOB_IMAGE" "$IMAGE_LIST" ||
        warn "$IMAGE_LIST was kept and does not list $JOB_IMAGE, this version's job image"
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
as_worker() {
    runuser -u worker -- env -i \
        HOME="$WORKER_HOME" USER=worker LOGNAME=worker \
        XDG_RUNTIME_DIR="/run/user/$uid" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
        DOCKER_HOST="unix:///run/user/$uid/docker.sock" \
        PATH="$WORKER_HOME/bin:/usr/local/bin:/usr/bin:/bin" \
        ${http_proxy:+"http_proxy=$http_proxy"} \
        ${https_proxy:+"https_proxy=$https_proxy"} \
        ${no_proxy:+"no_proxy=$no_proxy"} \
        "$@" 9>&-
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
    if [ "$(as_worker cat "$conf" 2>/dev/null || true)" != "$want" ]; then
        as_worker mkdir -p "${conf%/*}"
        as_worker tee "$conf" >/dev/null <<<"$want"
        changed=1
    fi

    # Docker's own installer (binaries go to ~/bin). It writes the unit last, so
    # without a unit an earlier run stopped half way: start over.
    if [ ! -f "$units/docker.service" ] || [ ! -x "$WORKER_HOME/bin/dockerd" ]; then
        as_worker rm -f "$WORKER_HOME/bin/dockerd"
        as_worker bash -c 'set -o pipefail; curl -fsSL https://get.docker.com/rootless | sh'
    fi
    as_worker systemctl --user daemon-reload
    if [ "$changed" -eq 1 ]; then as_worker systemctl --user restart docker.service; fi
    as_worker systemctl --user enable --now docker.service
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
    local asset=buildx-$BUILDX_VERSION.linux-amd64
    if as_worker sha256sum "$plugin" 2>/dev/null | grep "^$BUILDX_SHA256 " >/dev/null &&
        [ -x "$plugin" ]; then
        return 0
    fi
    say "installing buildx $BUILDX_VERSION"
    if ! {
        curl -fsSL -o "$tmp/buildx" \
            "https://github.com/docker/buildx/releases/download/$BUILDX_VERSION/$asset" &&
            echo "$BUILDX_SHA256  $tmp/buildx" | sha256sum -c --quiet - &&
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
    local img
    while read -r img; do
        [ -n "$img" ] || continue
        say "pulling $img"
        as_worker timeout 600 docker pull --quiet "$img" >/dev/null </dev/null ||
            warn "could not pull $img"
    done <"$IMAGE_LIST"
}

# --- Main --------------------------------------------------------------------

parse_args "$@"
src=$(cd "$(dirname "$0")" && pwd)/worker
check_machine

# worker may not be able to read the folder this was started from.
cd /
install -d -m 755 "$STATE"
trap finish EXIT
# In /run, so a reboot in the middle clears it.
: >"$RUNNING"
rm -f "$STATE/install-done" "$STATE/install-failed"
tmp=$(mktemp -d)

install_packages
create_user
uid=$(id -u worker)
as_worker mkdir -p "$WORKER_HOME/work"
install_files
install_egress
install_key
configure_sshd
prepare_kernel
install_docker
install_buildx
as_worker systemctl --user enable --now taskcrane-reap.timer
pull_images

date -u +%Y-%m-%dT%H:%M:%SZ >"$STATE/install-done"
finished=1
