#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Creates a Taskcrane worker VM. Run it as root on a Proxmox node, from a full
# copy of the repo:
#   ./proxmox/create-worker.sh --vmid N --key <public-key-file> \
#       --ip <address/prefix> --gateway <address> --storage <name>
# It downloads an official cloud image, checks it, makes a VM from it and runs
# install.sh in that VM over ssh. It never removes a VM.
# Exit status: 0 done, 2 bad arguments (nothing changed), 1 something failed,
# 128 plus the signal number if interrupted.
set -euo pipefail

# How long to wait for the new VM to answer over ssh.
WAIT_SECONDS=${WAIT_SECONDS:-600}
# How long to wait for its first boot, which includes a package upgrade.
CLOUD_INIT_SECONDS=1800
# The node's DNS servers are given to the VM.
RESOLV_CONF=${RESOLV_CONF:-/etc/resolv.conf}
# The VM's administrator, made by cloud-init with passwordless sudo.
ADMIN=taskadmin

say() { echo "create-worker.sh: $*"; }
die() { echo "create-worker.sh: $*" >&2; exit 1; }
usage() {
    cat <<'EOT'
usage: create-worker.sh --vmid N --key FILE --ip CIDR --gateway IP --storage NAME
  --vmid       an unused VM ID
  --key        the public ssh key that may use the worker
  --ip         the VM's fixed address, such as 192.0.2.10/24
  --gateway    the VM's gateway
  --storage    the Proxmox storage for its disk
  --name       the VM's name, default taskcrane-worker
  --snippets   a storage with "Snippets" enabled, default local
  --os         ubuntu-26.04 (default) or debian-13
  --admin-key  a public key for the administrator, taskadmin. Without it the
               VM has no administrator login, and can never be upgraded
               or uninstalled.
  --bridge     default vmbr0
  --vlan       the VLAN tag on the bridge, 1 to 4094; none by default
  --cores      default 2
  --memory     MiB, default 4096
  --disk       default 32G
  --allow-lan  let jobs reach the local network
EOT
}
bad_args() {
    echo "create-worker.sh: $*" >&2
    usage >&2
    exit 2
}

vmid='' key='' admin_key='' ip='' gateway='' storage=''
vm_name=taskcrane-worker snippets=local os=ubuntu-26.04 bridge=vmbr0 cores=2 memory=4096 disk=32G vlan=''
install_args=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --allow-lan) install_args=(--allow-lan); shift; continue ;;
        --vmid|--key|--admin-key|--ip|--gateway|--storage|--name|--snippets|--os|--bridge|--vlan|--cores|--memory|--disk)
            [ -n "${2:-}" ] || bad_args "$1 needs a value" ;;
        *) bad_args "unknown argument $1" ;;
    esac
    option=${1#--}
    [ "$option" != name ] || option=vm_name
    printf -v "${option//-/_}" '%s' "$2"
    shift 2
done

# --- Checks: nothing is changed before all of these pass ---------------------

for name in vmid key ip gateway storage; do
    [ -n "${!name}" ] || bad_args "--$name is required"
done
octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
address="($octet\\.){3}$octet"
[[ $vmid =~ ^[1-9][0-9]{2,8}$ ]] || bad_args "--vmid must be a number from 100"
[[ $ip =~ ^$address/([0-9]|[12][0-9]|3[0-2])$ ]] || bad_args "--ip must be like 192.0.2.10/24"
[[ $gateway =~ ^$address$ ]] || bad_args "--gateway must be an IPv4 address"
# As Proxmox checks it, and with the length limit of DNS: the VM takes its host
# name from it.
label='[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?'
[[ $vm_name =~ ^($label\.)*$label$ ]] ||
    bad_args "--name must be a DNS name: letters, digits, hyphens and dots, such as alex-worker"
[[ $cores =~ ^[1-9][0-9]*$ ]] || bad_args "--cores must be a number"
[[ $memory =~ ^[1-9][0-9]*$ ]] || bad_args "--memory must be a number of MiB"
[[ $disk =~ ^[1-9][0-9]*G$ ]] || bad_args "--disk must be like 32G"
[[ $bridge =~ ^[A-Za-z0-9_.-]+$ ]] || bad_args "--bridge is not a bridge name"
if [ -n "$vlan" ]; then
    if ! [[ $vlan =~ ^[1-9][0-9]{0,3}$ ]] || [ "$vlan" -gt 4094 ]; then
        bad_args "--vlan must be a number from 1 to 4094"
    fi
fi

# The console is needed by Debian's generic cloud image only.
console=()
case "$os" in
    ubuntu-26.04)
        base=https://cloud-images.ubuntu.com/releases/26.04/release
        image=ubuntu-26.04-server-cloudimg-amd64.img
        sums=SHA256SUMS check=sha256sum ;;
    debian-13)
        base=https://cloud.debian.org/images/cloud/trixie/latest
        image=debian-13-genericcloud-amd64.qcow2
        sums=SHA512SUMS check=sha512sum
        console=(--serial0 socket) ;;
    *) bad_args "--os must be ubuntu-26.04 or debian-13" ;;
esac

public_key() { # FILE
    if [ ! -f "$1" ] || [ ! -r "$1" ]; then bad_args "cannot read key file $1"; fi
    if grep -q -e '-----BEGIN' -- "$1"; then bad_args "$1 holds a private key; give the public one (.pub)"; fi
    # The same lines that install.sh accepts, so that it cannot refuse the file
    # after the VM has been made.
    local line re='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) AAAA[A-Za-z0-9+/]+=*([[:space:]].*)?$'
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#.*)?$ ]] || [[ $line =~ $re ]] || bad_args "$1 is not a public key"
    done <"$1"
    ssh-keygen -l -f "$1" >/dev/null 2>&1 || bad_args "$1 is not a public key"
}
holds() { # CONTENT STORAGE
    pvesm status --content "$1" 2>/dev/null |
        awk -v name="$2" 'NR > 1 && $1 == name { found = 1 } END { exit !found }'
}
public_key "$key"
[ -z "$admin_key" ] || public_key "$admin_key"

[ "$(id -u)" -eq 0 ] || die "run it as root on a Proxmox node"
command -v qm >/dev/null || die "no qm here; run it on a Proxmox node"
# The VM's process stays running. It must not hold the copies of the output made
# below, or a caller that pipes the output would wait until the VM stops.
qm() { command qm "$@" 3>&- 4>&-; }
holds images "$storage" || bad_args "no storage $storage on this node that holds disk images"
holds snippets "$snippets" ||
    bad_args "storage $snippets does not hold snippets; enable them in Datacenter > Storage"
pvesh get /cluster/nextid --vmid "$vmid" >/dev/null 2>&1 || bad_args "VMID $vmid is in use"
name=taskcrane-$vmid.yaml
snippet_path=$(pvesm path "$snippets:snippets/$name")
net_name=taskcrane-$vmid-net.yaml
net_path=$(pvesm path "$snippets:snippets/$net_name")
for path in "$snippet_path" "$net_path"; do
    [ ! -e "$path" ] || bad_args "$path already exists; delete it if no VM uses it"
done
# A stub resolver's address is of no use to the VM.
dns=$(awk '$1 == "nameserver" && $2 !~ /^127\./ && $2 != "::1" && $2 !~ /^[Ff][Ee]80:/ { printf "%s\"%s\"", sep, $2; sep = ", " }' "$RESOLV_CONF")
[ -n "$dns" ] || bad_args "no DNS server for the VM in $RESOLV_CONF; set RESOLV_CONF to a file that names one"
! ping -c 1 -W 1 "${ip%/*}" >/dev/null 2>&1 || bad_args "${ip%/*} already answers on the network"

repo=$(cd "$(dirname "$0")/.." && pwd)
if [ ! -f "$repo/install.sh" ] || [ ! -d "$repo/worker" ]; then
    die "install.sh and worker/ are not in $repo; run it from a full copy of the repo"
fi

# --- The image ----------------------------------------------------------------

made=0
interrupted=0
# The cloud-init snippet, while it exists. It holds the VM's private host key.
snippet=''
drop_snippet() {
    [ -n "$snippet" ] || return 0
    rm -f -- "$snippet"
    snippet=''
    # The VM's cloud-init drive holds a copy of the key until it is made again.
    # The network snippet stays: the VM needs it to start.
    { qm set "$vmid" --cicustom "network=$snippets:snippets/$net_name" && qm cloudinit update "$vmid"; } >/dev/null ||
        say "could not take the snippet off VM $vmid"
}
tmp=$(mktemp -d /var/tmp/create-worker.XXXXXX)
finish() {
    local rc=$?
    # The clean-up runs to its end, whatever fails or arrives now.
    trap - EXIT
    trap '' INT TERM HUP
    set +e
    # A signal can arrive while a command's output is thrown away, and the trap
    # inherits that.
    exec 1>&3 2>&4
    # Any failure is 1, whatever the command that failed returned.
    [ "$rc" -eq 0 ] || [ "$interrupted" = 1 ] || rc=1
    rm -rf -- "$tmp"
    drop_snippet
    if [ "$rc" -ne 0 ] && [ "$made" = 1 ]; then
        echo "create-worker.sh: FAILED. VM $vmid is left as it is. To remove it:" >&2
        echo "  qm stop $vmid; qm destroy $vmid --purge" >&2
        [ ! -e "$net_path" ] || echo "  rm $net_path" >&2
    elif [ "$made" = maybe ] && [ "$interrupted" = 1 ]; then
        # The ID may belong to a VM that someone else made, so no command to remove it.
        echo "create-worker.sh: interrupted while VM $vmid was being made. Check it with: qm config $vmid" >&2
    fi
    exit "$rc"
}
exec 3>&1 4>&2
trap finish EXIT
# Without these, $? in finish is 0 after a signal.
trap 'interrupted=1; exit 129' HUP
trap 'interrupted=1; exit 130' INT
trap 'interrupted=1; exit 143' TERM

[ -n "$admin_key" ] || say "warning: without --admin-key this VM can never be upgraded or uninstalled"
say "downloading $image"
curl -fsSL -o "$tmp/$image" "$base/$image"
curl -fsSL -o "$tmp/$sums" "$base/$sums"
# The lists mark a binary file with "*" before its name.
awk -v file="$image" '$2 == file || $2 == "*" file' "$tmp/$sums" >"$tmp/sum"
[ -s "$tmp/sum" ] || die "$sums has no checksum for $image"
(cd "$tmp" && "$check" -c --quiet sum) || die "the checksum of $image is wrong"

# --- The VM -------------------------------------------------------------------

# A key of our own for the install. It is taken out of the VM's authorized_keys
# files afterwards.
ssh-keygen -q -t ed25519 -N '' -C create-worker -f "$tmp/install-key"
cat "$tmp/install-key.pub" >"$tmp/keys"
if [ -n "$admin_key" ]; then
    printf '\n' >>"$tmp/keys"
    cat "$admin_key" >>"$tmp/keys"
fi

# The VM's host key is made here and handed to it, so the first connection can
# already check it.
ssh-keygen -q -t ed25519 -N '' -C create-worker -f "$tmp/host-key"
echo "${ip%/*} $(cut -d' ' -f1,2 "$tmp/host-key.pub")" >"$tmp/known_hosts"

say "creating VM $vmid"
made=maybe
qm create "$vmid" --name "$vm_name" --machine q35 --ostype l26 --cpu host \
    --cores "$cores" --memory "$memory" --net0 "virtio,bridge=$bridge${vlan:+,tag=$vlan}" \
    --scsihw virtio-scsi-pci --onboot 1 --agent enabled=1 ${console[@]+"${console[@]}"}
made=1
qm set "$vmid" --scsi0 "$storage:0,import-from=$tmp/$image"
qm set "$vmid" --ide2 "$storage:cloudinit" --boot order=scsi0 \
    --ciuser "$ADMIN" --sshkeys "$tmp/keys" --ipconfig0 "ip=$ip,gw=$gateway"
qm disk resize "$vmid" scsi0 "$disk"
# Proxmox's own network config renames the card to eth0. That fails on Ubuntu
# 26.04, whose initramfs has already brought the card up, and the VM then has no
# fixed address (cloud-init, Launchpad bug 2136392). This one renames nothing.
mac=$(qm config "$vmid" | sed -n 's/^net0:[^=]*=\([0-9A-Fa-f:]\{17\}\),.*/\1/p' | tr 'A-F' 'a-f')
[ -n "$mac" ] || die "no MAC address in the config of VM $vmid"
mkdir -p "${net_path%/*}"
cat >"$net_path" <<EOT
version: 2
ethernets:
  lan:
    match:
      macaddress: "$mac"
    addresses: ["$ip"]
    routes:
      - to: default
        via: $gateway
    nameservers:
      addresses: [$dns]
EOT
snippet=$snippet_path
mkdir -p "${snippet%/*}"
(
    umask 077
    {
        echo '#cloud-config'
        echo 'ssh_keys:'
        echo '  ed25519_private: |'
        sed 's/^/    /' "$tmp/host-key"
        echo "  ed25519_public: $(cat "$tmp/host-key.pub")"
    } >"$snippet"
)
qm set "$vmid" --cicustom "vendor=$snippets:snippets/$name,network=$snippets:snippets/$net_name"
qm start "$vmid"

# --- The install --------------------------------------------------------------

vm() {
    # No ssh config or known_hosts of the node's is read.
    ssh -F none -i "$tmp/install-key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=5 \
        -o ServerAliveInterval=15 -o ServerAliveCountMax=4 -o GlobalKnownHostsFile=/dev/null \
        -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 -o "UserKnownHostsFile=$tmp/known_hosts" \
        "$ADMIN@${ip%/*}" "$1"
}

say "waiting for ${ip%/*}"
deadline=$((SECONDS + WAIT_SECONDS))
until vm true >/dev/null 2>&1; do
    [ "$SECONDS" -lt "$deadline" ] || die "no ssh to ${ip%/*} with the VM's host key after $WAIT_SECONDS s"
    sleep 5
done
# Exit status 2 is "done, with warnings".
vm "sudo timeout $CLOUD_INIT_SECONDS cloud-init status --wait >/dev/null || [ \$? -eq 2 ]" ||
    die "cloud-init failed in the VM, or took more than $CLOUD_INIT_SECONDS s"
drop_snippet

say "installing"
tar -C "$repo" -cf - install.sh worker | vm 'mkdir -p taskcrane && tar -xf - -C taskcrane'
vm 'cat >taskcrane/worker.pub' <"$key"
vm "cd taskcrane && sudo ./install.sh --key worker.pub ${install_args[*]-}" || die "install.sh failed"
# Lets Proxmox see the VM's addresses and shut it down cleanly.
# The worker is complete without it, so a failure is only a warning. apt may be
# busy with an update of the VM's own.
vm "sudo DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 apt-get install -y -q -o DPkg::Lock::Timeout=300 qemu-guest-agent && sudo systemctl start qemu-guest-agent" ||
    say "warning: could not install the guest agent; Proxmox will not show the VM's addresses"

vm "sudo sed -i '/ create-worker\$/d' /root/.ssh/authorized_keys && sed -i '/ create-worker\$/d' .ssh/authorized_keys" ||
    die "could not remove the install key"

say "done. The worker is worker@${ip%/*}. Add this line to known_hosts on your PC:"
cat "$tmp/known_hosts"
