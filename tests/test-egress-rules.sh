#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Checks the rules that taskcrane-egress writes. A stub stands in for ip and
# nothing is loaded, so this needs no root and no nftables.
# Run: bash tests/test-egress-rules.sh
set -euo pipefail

src=$(cd "$(dirname "$0")/../worker" && pwd)/taskcrane-egress
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
# A copy that reads its settings from here and finds the stub first.
script=$tmp/egress
sed -e "s#^CONF=.*#CONF=$tmp/conf#" \
    -e "s#^SUBUID=.*#SUBUID=$tmp/subuid#" \
    -e "s#^RESOLV=.*#RESOLV=($tmp/upstream $tmp/resolv)#" \
    -e "s#^export PATH=.*#export PATH=$tmp/bin:\$PATH#" "$src" >"$script"
mkdir "$tmp/bin" "$tmp/conf"

cat >"$tmp/bin/ip" <<'STUB'
#!/bin/sh
[ "$*" = "-4 route show scope link" ] || { echo "unexpected: ip $*" >&2; exit 1; }
[ -z "$STUB_IP_FAILS" ] || exit 1
cat <<'ROUTES'
default dev ppp0
0.0.0.0/1 dev tun0
128.0.0.0/1 dev tun0
203.0.113.0/24 dev eth0 proto kernel src 203.0.113.5
198.51.100.7 dev eth0 proto dhcp src 203.0.113.5 metric 100
11.0.0.0/8 dev eth1 proto kernel src 11.0.0.1
ROUTES
STUB
printf '#!/bin/sh\n[ "$*" = "-u worker" ] && echo 1500\n' >"$tmp/bin/id"
chmod +x "$tmp/bin/ip" "$tmp/bin/id"

printf 'other:100000:65536\nworker:165536:65536\n1500:300000:1000\n15001:400000:1000\n' >"$tmp/subuid"
printf 'nameserver 10.1.2.3\nnameserver 2001:db8::53\nnameserver fe80::1%%eth0\nsearch lan\n' >"$tmp/upstream"
printf 'nameserver 127.0.0.53\nnameserver 10.1.2.3\nnameserver ::1\nnameserver bogus\n' >"$tmp/resolv"
cat >"$tmp/conf/egress-allow" <<'EOL'
# a comment
192.168.7.7   # a printer
192.168.0.1 bogus
192.168.8.0/24
2001:db8:1::/48
300.1.1.1
010.0.0.1
10.0.0.0/33
1:2
::1::2
host.example
192.168.9.9 } accept
EOL
printf '192.168.10.10\r\n192.168.11.11' >>"$tmp/conf/egress-allow"

fails=0
fail() {
    echo "FAIL: $*"
    fails=$((fails + 1))
}
out='' err=''
show() {
    out=$(bash "$script" show 2>"$tmp/err") || fail "show: exit $?"
    err=$(<"$tmp/err")
}
has() { grep -xE -e " *$1" <<<"$out" >/dev/null || fail "no rule: $1"; }
lacks() { if grep -E -e "$1" <<<"$out" >/dev/null; then fail "must not appear: $1"; fi; }
# Each pattern must match a line below the one that the last pattern matched.
in_order() {
    local pattern line last=0
    for pattern in "$@"; do
        line=$(awk -v from="$last" 'NR > from' <<<"$out" | grep -nE -m1 -e "$pattern" | cut -d: -f1) || true
        [ -n "$line" ] || { fail "missing or out of order: $pattern"; return 0; }
        last=$((last + line))
    done
}

show
in_order '^table inet taskcrane$' '^delete table inet taskcrane$' '^table inet taskcrane \{' \
    'chain worker \{' \
    'ct direction reply ct state established,related accept' \
    'ip daddr 127\.255\.255\.254 udp dport 9 drop' \
    'ip daddr 127\.0\.0\.0/8 accept' \
    'ip6 daddr ::1 accept' \
    'ip daddr 10\.1\.2\.3 .*dport 53 accept' \
    'ip6 daddr 2001:db8::53 .*dport 53 accept' \
    'ip daddr 192\.168\.7\.7 accept' \
    'ip6 daddr 2001:db8:1::/48 accept' \
    'meta nfproto ipv6 drop' \
    'fib daddr type \{ local, broadcast, multicast \} drop' \
    'ip daddr 10\.0\.0\.0/8 drop' \
    'ip daddr 203\.0\.113\.0/24 drop' \
    'chain output \{' \
    'type filter hook output priority 0; policy accept;' \
    'meta skuid worker jump worker' \
    'meta skuid 165536-231071 jump worker'
# A subordinate range may be listed under the numeric uid, but only worker's.
has 'meta skuid 300000-300999 jump worker'
lacks 'skuid (100000|400000)-'
# Packets with no socket must not reach the drops.
lacks 'skuid !='
lacks 'oif'
for net in 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 \
    203.0.113.0/24 198.51.100.7 11.0.0.0/8; do
    has "ip daddr ${net//./\\.} drop"
done
# A default route or a VPN's halves of the internet are not a local subnet.
lacks '(0\.0\.0\.0|128\.0\.0\.0)/[01]'
lacks 'default'
# Name servers: port 53 only, once each, and not the ones on loopback.
has 'ip6 daddr fe80::1 meta l4proto \{ tcp, udp \} th dport 53 accept'
lacks '127\.0\.0\.53'
[ "$(grep -c '10\.1\.2\.3' <<<"$out")" -eq 1 ] || fail "name server listed twice"
[ "$(grep -c 'dport 53' <<<"$out")" -eq 3 ] || fail "want 3 name server rules"
# The allow list: a bad line is ignored with a message, the good ones stay.
has 'ip daddr 192\.168\.8\.0/24 accept'
has 'ip daddr 192\.168\.10\.10 accept'
has 'ip daddr 192\.168\.11\.11 accept'
for bad in '192.168.0.1 bogus' 300.1.1.1 010.0.0.1 10.0.0.0/33 1:2 ::1::2 host.example '192.168.9.9 } accept'; do
    [[ $err == *"ignoring bad allow entry: $bad"* ]] || fail "no message about: $bad"
    ! grep -F -e "daddr ${bad%% *} " <<<"$out" >/dev/null || fail "bad entry used: $bad"
done

# Only the word "open" turns the filter off.
echo open >"$tmp/conf/egress"
show
[ "$out" = $'table inet taskcrane\ndelete table inet taskcrane' ] || fail "open: got $out"
for mode in blocked '' opened 'not open'; do
    echo "$mode" >"$tmp/conf/egress"
    show
    has 'meta skuid worker jump worker'
done

# No settings at all still means blocked.
rm "$tmp/conf/egress" "$tmp/conf/egress-allow" "$tmp/subuid" "$tmp/upstream" "$tmp/resolv"
show
has 'meta skuid worker jump worker'
has 'meta nfproto ipv6 drop'

# Without the routes the rules would have a gap, so there are none.
if out=$(STUB_IP_FAILS=1 bash "$script" show 2>/dev/null); then fail "show worked without routes"; fi
[ -z "$out" ] || fail "rules printed without routes"

if [ "$fails" -ne 0 ]; then
    echo "$fails egress rule check(s) failed"
    exit 1
fi
echo "all egress rule checks passed"
