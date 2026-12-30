#!/bin/bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Copyright (c) 2026 Alex Lane (modem7)

# Checks how install.sh handles its arguments. It must refuse a bad one before
# it looks at the machine, so this needs no root and changes nothing.
# Run: bash tests/test-install-args.sh
set -euo pipefail

install=$(cd "$(dirname "$0")/.." && pwd)/install.sh
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT

# install.sh always sees a normal user, so a good key stops at the root check
# even when these tests run as root.
mkdir "$tmp/bin"
printf '#!/bin/sh\necho 1000\n' >"$tmp/bin/id"
chmod +x "$tmp/bin/id"

# A throwaway public key, made for this test. Its private half was not kept.
pub="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"

: >"$tmp/empty"
printf '\n# only a comment\n' >"$tmp/comment"
printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n' >"$tmp/private"
printf '%s\n-----BEGIN OPENSSH PRIVATE KEY-----\n' "$pub" >"$tmp/mixed"
printf 'hello world\n' >"$tmp/text"
printf 'command="/bin/sh" %s\n' "$pub" >"$tmp/options"
printf '%s me@example.com\n' "$pub" >"$tmp/good"
printf '%s me@example.com\r\n' "$pub" >"$tmp/crlf"
printf '%s' "$pub" >"$tmp/no-newline"

fails=0
check() { # NAME EXIT_CODE TEXT ARGS...
    local name=$1 want=$2 text=$3 out rc=0
    shift 3
    out=$(PATH="$tmp/bin:$PATH" bash "$install" "$@" 2>&1 </dev/null) || rc=$?
    if [ "$rc" -ne "$want" ] || [[ $out != *"$text"* ]]; then
        echo "FAIL $name: exit $rc, want $want with \"$text\"; got: $out"
        fails=$((fails + 1))
    fi
}

check "no arguments" 2 "usage:"
check "unknown option" 2 "usage:" --key "$tmp/good" --nope
check "extra argument" 2 "usage:" --key "$tmp/good" more
check "--key without a value" 2 "usage:" --key
check "missing file" 2 "cannot read" --key "$tmp/missing"
check "a directory" 2 "cannot read" --key "$tmp"
check "empty file" 2 "no public key" --key "$tmp/empty"
check "comments only" 2 "no public key" --key "$tmp/comment"
check "private key" 2 "private key" --key "$tmp/private"
check "private key after a public one" 2 "private key" --key "$tmp/mixed"
check "not a key" 2 "not a public key" --key "$tmp/text"
check "key with options" 2 "not a public key" --key "$tmp/options"
check "help" 0 "usage:" --help
check "--allow-lan alone" 2 "--key is required" --allow-lan
check "--allow-lan with a value" 2 "unknown argument" --key "$tmp/good" --allow-lan=yes
check "--allow-lan after the key" 1 "run it as root" --key "$tmp/good" --allow-lan
check "--allow-lan before the key" 1 "run it as root" --allow-lan --key "$tmp/good"
check "help on --allow-lan" 0 "turns the filter back on" --help
for mode in --upgrade --uninstall; do
    check "$mode" 1 "run it as root" "$mode"
    check "help on $mode" 0 "install.sh $mode" --help
    check "$mode with a key" 2 "$mode does not go with --key" "$mode" --key "$tmp/good"
    check "$mode after a key" 2 "$mode does not go with --key" --key "$tmp/good" "$mode"
    check "$mode with an empty key" 2 "$mode does not go with --key" "$mode" --key ''
    check "$mode with --allow-lan" 2 "$mode does not go with --allow-lan" "$mode" --allow-lan
    check "$mode with a value" 2 "unknown argument" "$mode=yes"
done
check "--upgrade and --uninstall" 2 "--uninstall does not go with --upgrade" --upgrade --uninstall
check "--uninstall and --upgrade" 2 "--upgrade does not go with --uninstall" --uninstall --upgrade
for n in 1 5 10 99999; do
    check "--cache-max-gb $n" 1 "run it as root" --key "$tmp/good" --cache-max-gb "$n"
done
check "--cache-max-gb before the key" 1 "run it as root" --cache-max-gb 10 --key "$tmp/good"
check "--cache-max-gb after --upgrade" 1 "run it as root" --upgrade --cache-max-gb 10
check "--cache-max-gb before --upgrade" 1 "run it as root" --cache-max-gb 10 --upgrade
check "--cache-max-gb alone" 2 "--key is required" --cache-max-gb 10
check "--cache-max-gb without a value" 2 "--cache-max-gb needs" --key "$tmp/good" --cache-max-gb
for n in '' 0 05 -1 +5 1.5 100000 10G ten ' 5' '5 ' $'5\n6' --upgrade; do
    check "--cache-max-gb '$n'" 2 "--cache-max-gb needs" --key "$tmp/good" --cache-max-gb "$n"
done
check "--cache-max-gb=10" 2 "unknown argument" --key "$tmp/good" --cache-max-gb=10
check "--uninstall with --cache-max-gb" 2 "--uninstall does not go with --cache-max-gb" --uninstall --cache-max-gb 10
check "--cache-max-gb before --uninstall" 2 "--uninstall does not go with --cache-max-gb" --cache-max-gb 10 --uninstall
check "help on --cache-max-gb" 0 "[--cache-max-gb N]" --help
check "good key" 1 "run it as root" --key "$tmp/good"
check "good key, Windows line ending" 1 "run it as root" --key "$tmp/crlf"
check "good key, no final newline" 1 "run it as root" --key "$tmp/no-newline"

if [ "$fails" -ne 0 ]; then
    echo "$fails install argument check(s) failed"
    exit 1
fi
echo "all install argument checks passed"
