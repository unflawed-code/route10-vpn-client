#!/bin/sh
# Regression: after a reboot or firmware update /tmp and /etc are RAM-backed,
# so the SQLite state is empty and VPN interfaces never come back. The boot
# hook must wait for system and WAN, then re-stage and commit the interfaces
# saved on /cfg. It must be idempotent and bounded.

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"

pass_count=0
fail_count=0

say_pass() { echo "[PASS] $1"; pass_count=$((pass_count + 1)); }
say_fail() { echo "[FAIL] $1"; fail_count=$((fail_count + 1)); }

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

call_log="$work_dir/calls.log"
export CALL_LOG="$call_log"

cat > "$work_dir/fake-wg.sh" <<'EOF'
#!/bin/sh
echo "wg:$*" >> "$CALL_LOG"
EOF
cat > "$work_dir/fake-ovpn.sh" <<'EOF'
#!/bin/sh
echo "ovpn:$*" >> "$CALL_LOG"
EOF
chmod +x "$work_dir/fake-wg.sh" "$work_dir/fake-ovpn.sh"

mkdir -p "$work_dir/conf"
: > "$work_dir/conf/wgtorla.conf"
: > "$work_dir/conf/wgsp.conf"
: > "$work_dir/conf/ovpn1.conf"

state_file="$work_dir/interfaces.state"
db_path="$work_dir/pbr.db"

BOOT_RESTORE_NO_MAIN=1 \
VPN_BOOT_PROJECT_ROOT="$PROJECT_ROOT" \
VPN_BOOT_RESTORE=1 \
VPN_STATE_FILE="$state_file" \
PBR_DB_PATH="$db_path" \
WG_SCRIPT="$work_dir/fake-wg.sh" \
OVPN_SCRIPT="$work_dir/fake-ovpn.sh" \
. "$PROJECT_ROOT/scripts/boot-restore.sh"

wait_events="$work_dir/waits.log"
wait_for_system_ready() { echo "system" >> "$CALL_LOG"; }
wait_for_wan_ready() { echo "wan:$1" >> "$CALL_LOG"; return 0; }

reset_case() {
    : > "$call_log"
    rm -f "$state_file" "$db_path"
}

write_state() {
    printf '%s\n' '# type|name|conf|routing_table|target_ips|domains|dns_servers|ipv6_mode' > "$state_file"
    cat >> "$state_file"
}

echo "=== Boot Restore ==="

# 1. No state file: nothing happens.
reset_case
restore_vpn_interfaces >/dev/null 2>&1 || true
if [ ! -s "$call_log" ]; then
    say_pass "no state file does nothing"
else
    say_fail "no state file ran commands: $(cat "$call_log")"
fi

# 2. WireGuard target interface: wait, stage, commit.
reset_case
write_state <<EOF
wireguard|wgtorla|$work_dir/conf/wgtorla.conf|1001|10.90.1.5|||nat66
EOF
restore_vpn_interfaces >/dev/null 2>&1 || true
logged="$(cat "$call_log")"
if printf '%s\n' "$logged" | grep -Fq "system"; then
    say_pass "waits for system ready before restore"
else
    say_fail "did not wait for system ready"
fi
if printf '%s\n' "$logged" | grep -Fq "wan:90"; then
    say_pass "waits for WAN ready with bounded timeout"
else
    say_fail "did not wait for WAN ready"
fi
if printf '%s\n' "$logged" | grep -Fq "wg:wgtorla -c $work_dir/conf/wgtorla.conf -t 10.90.1.5"; then
    say_pass "re-stages saved WireGuard interface"
else
    say_fail "WireGuard stage args wrong: $logged"
fi
if printf '%s\n' "$logged" | grep -Fq "wg:commit"; then
    say_pass "commits restored WireGuard interface"
else
    say_fail "WireGuard commit is missing"
fi

# 3. Split-tunnel and non-default IPv6 mode pass the right flags.
reset_case
write_state <<EOF
wireguard|wgsp|$work_dir/conf/wgsp.conf|1002|none|example.com|9.9.9.9|nat66
wireguard|wgv6|$work_dir/conf/wgtorla.conf|1003|10.0.0.0/24|||routed-prefix
EOF
restore_vpn_interfaces >/dev/null 2>&1 || true
logged="$(cat "$call_log")"
if printf '%s\n' "$logged" | grep -Fq "wg:wgsp -c $work_dir/conf/wgsp.conf -d example.com"; then
    say_pass "split interface is restored with -d"
else
    say_fail "split restore args wrong: $logged"
fi
if printf '%s\n' "$logged" | grep -Fq "wg:wgv6 -c $work_dir/conf/wgtorla.conf -t 10.0.0.0/24 --ipv6-mode routed-prefix"; then
    say_pass "routed-prefix mode is restored with --ipv6-mode"
else
    say_fail "ipv6 mode restore args wrong: $logged"
fi

# 4. OpenVPN interface uses ovpn.sh and its own commit.
reset_case
write_state <<EOF
openvpn|ovpn1|$work_dir/conf/ovpn1.conf|1004|10.0.0.0/24|||nat66
EOF
restore_vpn_interfaces >/dev/null 2>&1 || true
logged="$(cat "$call_log")"
if printf '%s\n' "$logged" | grep -Fq "ovpn:ovpn1 -c $work_dir/conf/ovpn1.conf -t 10.0.0.0/24"; then
    say_pass "re-stages saved OpenVPN interface"
else
    say_fail "OpenVPN stage args wrong: $logged"
fi
if printf '%s\n' "$logged" | grep -Fq "ovpn:commit"; then
    say_pass "commits restored OpenVPN interface"
else
    say_fail "OpenVPN commit is missing"
fi

# 5. Already-committed interface in DB: skip, so boot restore is idempotent.
reset_case
write_state <<EOF
wireguard|wgtorla|$work_dir/conf/wgtorla.conf|1001|10.90.1.5|||nat66
EOF
# Stub sqlite3 so the test is hermetic on hosts without the sqlite3 binary.
sqlite3() {
    case "$*" in
        *"SELECT COUNT(*)"*) echo 1 ;;
        *) return 0 ;;
    esac
}
: > "$db_path"
restore_vpn_interfaces >/dev/null 2>&1 || true
if [ ! -s "$call_log" ]; then
    say_pass "skips restore when a committed interface already exists"
else
    say_fail "restore ran with committed interface present: $(cat "$call_log")"
fi

# 5b. Header-only state (all interfaces deleted) does nothing and does not wait.
unset -f sqlite3
reset_case
write_state </dev/null
restore_vpn_interfaces >/dev/null 2>&1 || true
if [ ! -s "$call_log" ]; then
    say_pass "header-only state file does nothing"
else
    say_fail "header-only state file ran commands: $(cat "$call_log")"
fi

# 5c. project.conf is loaded from the install root, not from scripts/.
proj="$work_dir/proj"
mkdir -p "$proj/lib" "$proj/scripts"
cp "$PROJECT_ROOT/lib/project-config.sh" "$proj/lib/"
cp "$PROJECT_ROOT/lib/common.sh" "$proj/lib/"
cp "$PROJECT_ROOT/scripts/boot-restore.sh" "$proj/scripts/"
printf 'VPN_BOOT_RESTORE=0\n' > "$proj/project.conf"
reset_case
write_state <<EOF
wireguard|wgtorla|$work_dir/conf/wgtorla.conf|1001|10.90.1.5|||nat66
EOF
CALL_LOG="$call_log" \
VPN_BOOT_PROJECT_ROOT="$proj" \
VPN_BOOT_WAN_TIMEOUT=1 \
VPN_STATE_FILE="$state_file" \
PBR_DB_PATH="$db_path" \
WG_SCRIPT="$work_dir/fake-wg.sh" \
OVPN_SCRIPT="$work_dir/fake-ovpn.sh" \
sh "$proj/scripts/boot-restore.sh" >/dev/null 2>&1 || true
if [ ! -s "$call_log" ]; then
    say_pass "project.conf in install root is loaded"
else
    say_fail "project.conf was ignored: $(cat "$call_log")"
fi

# 6. Disabled by project setting.
unset -f sqlite3
reset_case
write_state <<EOF
wireguard|wgtorla|$work_dir/conf/wgtorla.conf|1001|10.90.1.5|||nat66
EOF
VPN_BOOT_RESTORE=0 restore_vpn_interfaces >/dev/null 2>&1 || true
if [ ! -s "$call_log" ]; then
    say_pass "VPN_BOOT_RESTORE=0 disables restore"
else
    say_fail "restore ran with VPN_BOOT_RESTORE=0: $(cat "$call_log")"
fi
VPN_BOOT_RESTORE=1

# 7. Missing config file: warn and do not stage or commit.
reset_case
write_state <<EOF
wireguard|wgtorla|$work_dir/conf/missing.conf|1001|10.90.1.5|||nat66
EOF
restore_vpn_interfaces >/dev/null 2>&1 || true
logged="$(cat "$call_log")"
if printf '%s\n' "$logged" | grep -Fq "wg:"; then
    say_fail "missing config still ran wg.sh: $logged"
else
    say_pass "missing config file is skipped"
fi

# 8. WAN wait is bounded and returns non-zero on timeout.
# Restore the real wait helpers after the stubs used by restore tests.
. "$PROJECT_ROOT/lib/common.sh"
wan_result=0
wan_is_ready() { return 1; }
sleep() { :; }
wait_for_wan_ready 3 >/dev/null 2>&1 || wan_result=$?
if [ "$wan_result" -ne 0 ]; then
    say_pass "WAN wait returns failure at timeout"
else
    say_fail "WAN wait reported ready after timeout"
fi
wan_result=0
wan_is_ready() { return 0; }
wait_for_wan_ready 3 >/dev/null 2>&1 || wan_result=$?
if [ "$wan_result" -eq 0 ]; then
    say_pass "WAN wait returns success when ready"
else
    say_fail "WAN wait failed when WAN is ready"
fi

echo "=== Boot Restore: $pass_count passed, $fail_count failed ==="
[ "$fail_count" -eq 0 ]
