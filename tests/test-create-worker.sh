#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Checks proxmox/create-worker.sh with stubs for qm, the download and ssh, so it
# needs no Proxmox and changes nothing. Run: bash tests/test-create-worker.sh
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
bin=$tmp/bin
mkdir "$bin"
export CALLS=$tmp/calls

stub() { # NAME, body on stdin
    { echo '#!/bin/bash'; cat; } >"$bin/$1"
    chmod +x "$bin/$1"
}
stub id <<<'echo 0'
stub qm <<'EOT'
echo "qm $*" >>"$CALLS"
[ "$1" != config ] || echo 'net0: virtio=BC:24:11:AA:BB:CC,bridge=vmbr0'
# Keeps what the VM would be given when it starts.
[ "$1" != start ] || cp "$SNIPPETS"/taskcrane-900.yaml "$SNIPPETS/../seen"
[ "$1" != start ] || cp "$SNIPPETS"/taskcrane-900-net.yaml "$SNIPPETS/../seen-net"
[ "$1" != start ] || ! { true >&3; } 2>/dev/null || echo "qm start holds fd 3" >>"$CALLS"
[ "$1" != "${QM_SIGNALS:-}" ] || kill -s TERM "$PPID"
# qm is Perl: it fails with 255.
[ "$1" != "${QM_FAILS:-}" ] || exit 255
EOT
export SNIPPETS=$tmp/snippets
stub pvesm <<'EOT'
case "$*" in
    "status --content images") printf 'Name Type\nlocal-lvm lvmthin\n' ;;
    "status --content snippets") printf 'Name Type\nlocal dir\n' ;;
    "path local:snippets/"*) echo "$SNIPPETS/${2##*/}" ;;
    *) exit 1 ;;
esac
EOT
# Succeeds when the VMID is free.
stub pvesh <<<'[ "$*" != "get /cluster/nextid --vmid 100" ]'
# Makes a key pair, or (-l) accepts a file that starts like a public key. The
# test must not depend on an ssh client.
stub ssh-keygen <<'EOT'
file='' list=''
while [ $# -gt 0 ]; do
    case "$1" in
        -f) file=$2; shift 2 ;;
        -l) list=1; shift ;;
        *) shift ;;
    esac
done
if [ -n "$list" ]; then
    grep -q '^ssh-' "$file"
else
    echo '-----BEGIN KEY-----' >"$file"
    echo "ssh-ed25519 AAAA${file##*/} create-worker" >"$file.pub"
fi
EOT
# Succeeds when something answers at the address.
# shellcheck disable=SC2016
stub ping <<<'[ -n "${PING_ANSWERS:-}" ]'
# The "image" is the text "image"; the checksum lists hold its real checksum.
stub curl <<'EOT'
out='' url=''
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out=$2; shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
echo "curl $url" >>"$CALLS"
case "$url" in
    */SHA256SUMS) echo "$(echo image | sha256sum | cut -d' ' -f1) *ubuntu-26.04-server-cloudimg-amd64.img" >"$out" ;;
    */SHA512SUMS) echo "$(echo image | sha512sum | cut -d' ' -f1)  debian-13-genericcloud-amd64.qcow2" >"$out" ;;
    *) echo "${IMAGE_TEXT:-image}" >"$out" ;;
esac
EOT
stub ssh <<'EOT'
echo "ssh $*" >>"$CALLS"
[ -z "${SSH_FAILS:-}" ] || exit 255
# Interrupts the script that called, as a closed session would.
if [ -n "${SIGNAL:-}" ]; then
    kill -s "$SIGNAL" "$PPID"
    exit 255
fi
case "${*: -1}" in
    *"tar -x"*) cat >/dev/null ;;
    *install.sh*) exit "${INSTALL_RC:-0}" ;;
    *qemu-guest-agent*) exit "${AGENT_RC:-0}" ;;
esac
EOT

echo '-----BEGIN KEY-----' >"$tmp/key"
echo 'ssh-ed25519 AAAAtest t' >"$tmp/key.pub"
printf 'search test\nnameserver 127.0.0.53\nnameserver fe80::1%%vmbr0\nnameserver 192.0.2.53\nnameserver 192.0.2.54\n' >"$tmp/resolv.conf"
export RESOLV_CONF=$tmp/resolv.conf
good=(--vmid 900 --key "$tmp/key.pub" --ip 192.0.2.10/24 --gateway 192.0.2.1 --storage local-lvm)

fails=0
fail() {
    echo "FAIL: $*"
    fails=$((fails + 1))
}
# run ARGS...: sets rc and out, and empties the call list first.
run() {
    : >"$CALLS"
    # The network snippet of a run stays, as the VM's would.
    rm -f -- "$SNIPPETS/taskcrane-900-net.yaml"
    rc=0
    out=$(PATH="$bin:$PATH" bash "$root/proxmox/create-worker.sh" "$@" 2>&1 </dev/null) || rc=$?
}
wants() { # NAME EXIT_CODE TEXT
    if [ "$rc" -ne "$2" ] || [[ $out != *"$3"* ]]; then
        fail "$1: exit $rc, want $2 with \"$3\"; got: $out"
    fi
}
called() { grep -qF -- "$1" "$CALLS" || fail "$2: no call \"$1\" in: $(cat "$CALLS")"; }
not_called() { if grep -qF -- "$1" "$CALLS"; then fail "$2: called \"$1\""; fi; }

# --- Refused with nothing changed ---------------------------------------------

run
wants "no arguments" 2 "--vmid is required"
for missing in --vmid --key --ip --gateway --storage; do
    args=()
    for ((i = 0; i < ${#good[@]}; i += 2)); do
        [ "${good[i]}" = "$missing" ] || args+=("${good[i]}" "${good[i + 1]}")
    done
    run "${args[@]}"
    wants "without $missing" 2 "$missing is required"
    not_called "qm " "without $missing"
done
refused() { # NAME TEXT EXTRA-ARGS...; a later argument wins
    local name=$1 text=$2
    shift 2
    run "${good[@]}" "$@"
    wants "$name" 2 "$text"
    not_called "qm " "$name"
    not_called "curl " "$name"
}
refused "a VMID in use" "VMID 100 is in use" --vmid 100
refused "a VMID that is no number" "--vmid must be a number" --vmid 9x
refused "an address without a prefix" "--ip must be like" --ip 192.0.2.10
refused "an address out of range" "--ip must be like" --ip 999.1.1.1/24
refused "a bad gateway" "--gateway must be an IPv4 address" --gateway router
refused "another system" "--os must be ubuntu-26.04 or debian-13" --os debian-12
refused "an unknown storage" "no storage nope" --storage nope
for vlan in 0 4095 x "50,firewall=0"; do
    refused "VLAN $vlan" "--vlan must be a number from 1 to 4094" --vlan "$vlan"
done
for bad in -x x- a_b 'a b' .a a. a..b 'a,b' "$(printf 'a%.0s' {1..64})"; do
    refused "the name $bad" "--name must be a DNS name" --name "$bad"
done
refused "an empty value" "--vlan needs a value" --vlan ""
refused "a private key" "holds a private key" --key "$tmp/key"
echo 'no-pty ssh-ed25519 AAAAtest t' >"$tmp/options.pub"
refused "a key with options" "is not a public key" --key "$tmp/options.pub"
mkdir -p "$SNIPPETS"
echo old >"$SNIPPETS/taskcrane-900.yaml"
refused "a snippet that exists" "already exists"
[ "$(cat "$SNIPPETS/taskcrane-900.yaml")" = old ] || fail "a snippet that exists: it was changed"
rm -f -- "$SNIPPETS/taskcrane-900.yaml"
printf 'nameserver 127.0.0.53\n' >"$tmp/stub.conf"
RESOLV_CONF=$tmp/stub.conf refused "only a stub resolver" "no DNS server"
refused "a storage without snippets" "does not hold snippets" --snippets local-lvm
refused "an unknown argument" "unknown argument" --force
PING_ANSWERS=1 refused "an address in use" "already answers"

# --- A bad download -----------------------------------------------------------

IMAGE_TEXT=altered run "${good[@]}"
wants "an altered image" 1 "checksum"
not_called "qm " "an altered image"

# --- A good run ---------------------------------------------------------------

run "${good[@]}"
wants "ubuntu" 0 "192.0.2.10 ssh-ed25519 AAAAhost-key"
called "--cicustom vendor=local:snippets/taskcrane-900.yaml,network=local:snippets/taskcrane-900-net.yaml" "ubuntu"
for line in '      macaddress: "bc:24:11:aa:bb:cc"' '    addresses: ["192.0.2.10/24"]' '        via: 192.0.2.1' '      addresses: ["192.0.2.53", "192.0.2.54"]'; do
    grep -qxF -- "$line" "$tmp/seen-net" || fail "network snippet has no line \"$line\": $(cat "$tmp/seen-net")"
done
if grep -q set-name "$tmp/seen-net"; then fail "network snippet renames the card"; fi
called "StrictHostKeyChecking=yes" "ubuntu"
not_called "accept-new" "ubuntu"
called "qm set 900 --cicustom network=local:snippets/taskcrane-900-net.yaml" "ubuntu"
not_called "--delete cicustom" "ubuntu"
called "qm cloudinit update 900" "ubuntu"
for line in '#cloud-config' '  ed25519_private: |' '    -----BEGIN KEY-----' '  ed25519_public: ssh-ed25519 AAAAhost-key create-worker'; do
    grep -qxF -- "$line" "$tmp/seen" || fail "snippet has no line \"$line\": $(cat "$tmp/seen")"
done
[ "$(ls -A "$SNIPPETS")" = taskcrane-900-net.yaml ] || fail "ubuntu: snippets left: $(ls -A "$SNIPPETS")"
called "qm create 900 --name taskcrane-worker " "ubuntu"
called "--machine q35" "ubuntu"
called "--agent enabled=1" "ubuntu"
called "DPkg::Lock::Timeout=300 qemu-guest-agent && sudo systemctl start qemu-guest-agent" "ubuntu"
called "--ipconfig0 ip=192.0.2.10/24,gw=192.0.2.1" "ubuntu"
called "qm disk resize 900 scsi0 32G" "ubuntu"
called "qm start 900" "ubuntu"
not_called "holds fd 3" "ubuntu"
called "sudo ./install.sh --key worker.pub" "ubuntu"
not_called "--serial0" "ubuntu"
not_called "--allow-lan" "ubuntu"
not_called ",tag=" "ubuntu"
not_called "qm destroy" "ubuntu"
no_admin="create-worker.sh: warning: without --admin-key this VM can never be upgraded or uninstalled"
[[ $out == *"$no_admin"*"creating VM 900"* ]] || fail "no --admin-key: no warning before the VM is made: $out"
echo 'ssh-ed25519 AAAAadmin a' >"$tmp/admin.pub"
run "${good[@]}" --admin-key "$tmp/admin.pub"
wants "with --admin-key" 0 "192.0.2.10"
[[ $out != *"without --admin-key"* ]] || fail "with --admin-key: warned: $out"

run "${good[@]}" --os debian-13 --allow-lan
wants "debian" 0 "192.0.2.10"
called "debian-13-genericcloud-amd64.qcow2" "debian"
called "--serial0 socket" "debian"
called "sudo ./install.sh --key worker.pub --allow-lan" "debian"

run "${good[@]}" --bridge vmbr2 --vlan 20
wants "a VLAN" 0 "192.0.2.10"
called "--net0 virtio,bridge=vmbr2,tag=20 " "a VLAN"

for good_name in alex-worker Worker2 w.example.com "$(printf 'a%.0s' {1..63})"; do
    run "${good[@]}" --name "$good_name"
    wants "the name $good_name" 0 "192.0.2.10"
    called "qm create 900 --name $good_name --machine" "the name $good_name"
done

# --- A failure after the VM exists --------------------------------------------

INSTALL_RC=1 run "${good[@]}"
wants "the installer fails" 1 "qm destroy 900 --purge"
wants "the installer fails" 1 "rm $SNIPPETS/taskcrane-900-net.yaml"
not_called "qm destroy" "the installer fails"
[ ! -e "$SNIPPETS/taskcrane-900.yaml" ] || fail "the installer fails: the snippet with the host key was left"
AGENT_RC=100 run "${good[@]}"
wants "the guest agent fails" 0 "warning: could not install the guest agent"
called "/ create-worker" "the guest agent fails"
QM_FAILS=start run "${good[@]}"
wants "qm start fails" 1 "qm destroy 900 --purge"
[ ! -e "$SNIPPETS/taskcrane-900.yaml" ] || fail "qm start fails: the snippet with the host key was left"
SSH_FAILS=1 WAIT_SECONDS=0 run "${good[@]}"
wants "no ssh" 1 "no ssh to 192.0.2.10"
[ ! -e "$SNIPPETS/taskcrane-900.yaml" ] || fail "no ssh: the snippet with the host key was left"
for signal in HUP:129 TERM:143; do
    SIGNAL=${signal%:*} run "${good[@]}"
    wants "${signal%:*}" "${signal#*:}" "qm destroy 900 --purge"
    [ ! -e "$SNIPPETS/taskcrane-900.yaml" ] || fail "${signal%:*}: the snippet with the host key was left"
done
QM_FAILS=create run "${good[@]}"
wants "qm create fails" 1 ""
[[ $out != *"qm destroy"* ]] || fail "qm create fails: says to destroy a VM that was not made: $out"
QM_SIGNALS=create run "${good[@]}"
wants "interrupted in qm create" 143 "Check it with: qm config 900"
[[ $out != *"qm destroy"* ]] || fail "interrupted in qm create: says to destroy a VM that may not be ours: $out"

if [ "$fails" -ne 0 ]; then
    echo "$fails create-worker check(s) failed"
    exit 1
fi
echo "all create-worker checks passed"
