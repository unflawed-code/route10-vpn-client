#!/bin/sh
# Regression: target hot-reload must drop clients missing from the new list
# even when the ipset was already rewritten by the setup pass.

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"

pass_count=0
fail_count=0

say_pass() { echo "[PASS] $1"; pass_count=$((pass_count + 1)); }
say_fail() { echo "[FAIL] $1"; fail_count=$((fail_count + 1)); }

TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/pbr-hot-reload.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$TMP_DIR/bin"
REMOVED_LOG="$TMP_DIR/removed.log"
RULES_FILE="$TMP_DIR/rules.txt"
MEMBERS_FILE="$TMP_DIR/members.txt"
: > "$REMOVED_LOG"

cat > "$TMP_DIR/bin/ip" <<'EOF'
#!/bin/sh
if [ "$1" = "rule" ] && [ "$2" = "show" ]; then
    cat "$RULES_FILE"
    exit 0
fi
exit 0
EOF

cat > "$TMP_DIR/bin/ipset" <<'EOF'
#!/bin/sh
case "$1" in
    list)  cat "$MEMBERS_FILE" ;;
    test)  grep -qx "$3" "$MEMBERS_FILE" ;;
    *)     exit 0 ;;
esac
EOF

chmod +x "$TMP_DIR/bin/ip" "$TMP_DIR/bin/ipset"
export PATH="$TMP_DIR/bin:$PATH"
export RULES_FILE MEMBERS_FILE

LIB_DIR="$PROJECT_ROOT/lib"
export LIB_DIR
. "$LIB_DIR/routing/pbr.sh"

# pbr_remove_client carries the rule cleanup; record calls instead of running.
pbr_remove_client() { echo "$3" >> "$REMOVED_LOG"; }

reset_state() {
    : > "$REMOVED_LOG"
    cat > "$RULES_FILE" <<'EOF'
0:	from all lookup local
995:	from all fwmark 0x4a103e8 lookup wgtorla_rt
1000:	from 10.90.1.6 lookup wgtorla_rt
1000:	from 10.90.1.5 lookup wgtorla_rt
32766:	from all lookup main
EOF
    # Setup already flushed and repopulated the set: the dropped client is gone.
    cat > "$MEMBERS_FILE" <<'EOF'
10.90.1.5
EOF
}

echo "=== PBR Hot-Reload Stale Target ==="

reset_state
pbr_hot_reload "wgtorla" "10.90.1.5" "1000" "" >/dev/null
if grep -qx "10.90.1.6" "$REMOVED_LOG"; then
    say_pass "dropped client's source rule is removed despite missing ipset entry"
else
    say_fail "dropped client's source rule was left behind: $(tr '\n' ' ' < "$REMOVED_LOG")"
fi

reset_state
if grep -qx "10.90.1.5" "$REMOVED_LOG"; then
    say_fail "retained client was removed"
else
    say_pass "retained client is not removed"
fi

if grep -qx "all" "$REMOVED_LOG"; then
    say_fail "fwmark rules were treated as clients"
else
    say_pass "fwmark and 'from all' rules are ignored"
fi

# A subnet target must survive the reload even though the rule and the ipset
# entry carry different mask forms.
reset_state
cat > "$RULES_FILE" <<'EOF'
0:	from all lookup local
1001:	from 10.90.5.0/24 lookup wgnepsyd_rt
1001:	from 10.90.1.7 lookup wgnepsyd_rt
EOF
cat > "$MEMBERS_FILE" <<'EOF'
10.90.1.7
EOF
pbr_hot_reload "wgnepsyd" "10.90.5.0/24,10.90.1.7" "1001" "" >/dev/null
if grep -qx "10.90.5.0/24" "$REMOVED_LOG" || grep -qx "10.90.5.0" "$REMOVED_LOG"; then
    say_fail "retained subnet rule was removed"
else
    say_pass "retained subnet rule survives a masked comparison"
fi

echo "=== PBR Hot-Reload Stale Target: $pass_count passed, $fail_count failed ==="
[ "$fail_count" -eq 0 ]
