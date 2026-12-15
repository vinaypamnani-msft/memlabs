#!/bin/bash
# Execute the shipped interface script with isolated files and network commands.
set -euo pipefail

SCRIPT_ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TEST_ROOT=$(mktemp -d)
trap 'rm -rf -- "$TEST_ROOT"' EXIT
export TEST_ROOT
mkdir -p "$TEST_ROOT/sys/class/net/eth3" "$TEST_ROOT/etc/netplan"
printf '00:15:5d:05:00:19\n' > "$TEST_ROOT/sys/class/net/eth3/address"
sed -e 's/\r$//' \
    -e "s|/sys/class/net|$TEST_ROOT/sys/class/net|g" \
    -e "s|/etc/netplan|$TEST_ROOT/etc/netplan|g" \
    "$SCRIPT_ROOT/../scripts/linux/relay/configure-client-interface.sh" > "$TEST_ROOT/interface.sh"

export CLIENT_MAC=00155D050019 CLIENT_IP=192.168.5.19 CLIENT_NETWORK=192.168.5.0
TARGET="$TEST_ROOT/etc/netplan/70-memlabs-relay-192-168-5-0.yaml"

netplan() {
    printf '%s\n' "$*" >> "$TEST_ROOT/netplan-calls"
    if [ "$1" = apply ]; then
        if [ "$APPLY_FAILURE" -ne 0 ]; then
            echo 'simulated netplan apply failure' >&2
            return "$APPLY_FAILURE"
        fi
        touch "$TEST_ROOT/applied"
    fi
}
ip() {
    case "$*" in
        '-4 -o address show dev eth3')
            local elapsed=0
            if [ -f "$TEST_ROOT/sleeps" ]; then read -r elapsed < "$TEST_ROOT/sleeps"; fi
            if [ "$elapsed" -ge "$READY_AFTER" ] &&
                { [ "$REQUIRES_APPLY" -eq 0 ] || [ -f "$TEST_ROOT/applied" ]; }; then
                echo '4: eth3 inet 192.168.5.19/24 brd 192.168.5.255 scope global eth3'
            else
                echo '4: eth3 inet 192.168.5.88/24 brd 192.168.5.255 scope global eth3'
            fi
            ;;
        '-4 route show default'|'-4 route show')
            if [ "$ROUTE_MODE" = client ]; then
                echo 'default via 192.168.5.200 dev eth3'
            else
                echo 'default via 172.16.1.200 dev eth0'
                if [ "$ROUTE_MODE" = extra ]; then echo 'default via 192.168.4.200 dev eth2'; fi
            fi
            ;;
        *)
            echo "unexpected ip command: $*" >&2
            return 90
            ;;
    esac
}
networkctl() {
    echo "networkctl $*: State: configuring"
}
sleep() {
    if [ "$1" != 1 ]; then echo "unexpected sleep: $*" >&2; return 90; fi
    local elapsed=0
    if [ -f "$TEST_ROOT/sleeps" ]; then read -r elapsed < "$TEST_ROOT/sleeps"; fi
    printf '%s\n' "$((elapsed + 1))" > "$TEST_ROOT/sleeps"
}
export -f netplan ip networkctl sleep

assert_equal() {
    if [ "$1" != "$2" ]; then
        printf 'FAIL: %s -- expected %s, got %s\n' "$3" "$1" "$2" >&2
        cat "$TEST_ROOT/output" >&2
        exit 1
    fi
}
run_case() {
    local name=$1 expected_exit=$4 expected_changed=$5 actual_exit
    export READY_AFTER=$2 REQUIRES_APPLY=$3 ROUTE_MODE=${6:-management} APPLY_FAILURE=${7:-0}
    rm -f -- "$TEST_ROOT/applied" "$TEST_ROOT/sleeps" "$TEST_ROOT/netplan-calls"
    if bash --noprofile --norc "$TEST_ROOT/interface.sh" > "$TEST_ROOT/output" 2>&1; then
        actual_exit=0
    else
        actual_exit=$?
    fi
    assert_equal "$expected_exit" "$actual_exit" "$name exit status"
    if [ "$expected_exit" -eq 0 ]; then
        assert_equal "RELAY_INTERFACE_READY=eth3|192.168.5.19|00:15:5d:05:00:19|changed=$expected_changed" \
            "$(tail -n 1 "$TEST_ROOT/output")" "$name readiness marker"
    elif grep -q 'RELAY_INTERFACE_READY' "$TEST_ROOT/output"; then
        echo "FAIL: $name emitted a success marker" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "$name"
}
assert_sleeps() {
    local elapsed=0
    if [ -f "$TEST_ROOT/sleeps" ]; then read -r elapsed < "$TEST_ROOT/sleeps"; fi
    assert_equal "$1" "$elapsed" 'one-second convergence waits'
}

run_case 'new interface already ready' 0 1 0 1
assert_sleeps 0

rm -f -- "$TARGET"
run_case 'hot-added interface converges asynchronously' 2 1 0 1
assert_sleeps 2

rm -f -- "$TARGET"
run_case 'address arriving at the deadline is accepted' 30 1 0 1
assert_sleeps 30

run_case 'unchanged healthy interface remains a no-op' 0 0 0 0
assert_equal 0 "$(grep -c '^apply$' "$TEST_ROOT/netplan-calls" || true)" 'healthy profile apply count'
assert_sleeps 0

run_case 'unchanged profile repairs missing runtime address' 2 1 0 0
assert_equal 1 "$(grep -c '^apply$' "$TEST_ROOT/netplan-calls" || true)" 'drifted profile apply count'
assert_sleeps 2

run_case 'address absent beyond the deadline fails with diagnostics' 31 1 4 -
assert_sleeps 30
grep -q '192.168.5.88/24' "$TEST_ROOT/output"
grep -q 'networkctl.*eth3' "$TEST_ROOT/output"

run_case 'client default route remains forbidden' 0 0 4 - client
grep -q 'relay-facing interface eth3 owns a default route' "$TEST_ROOT/output"

run_case 'multiple default routes remain forbidden' 0 0 4 - extra
grep -q 'expected exactly one default route' "$TEST_ROOT/output"

run_case 'netplan failure is not hidden by polling' 0 1 17 - management 17
assert_sleeps 0
grep -q 'simulated netplan apply failure' "$TEST_ROOT/output"

echo 'All Linux DHCP interface configuration checks passed.'
