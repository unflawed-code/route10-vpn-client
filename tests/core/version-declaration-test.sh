#!/bin/sh
# Regression: every script must declare its version on a line of its own.
# v1.4.1 shipped `VERSION="v1.4.1"CRON_FILE="/etc/crontabs/root"`, which made
# VERSION swallow the next assignment, recorded that string as the installed
# version, and left CRON_FILE unset so the cron install aborted under `set -eu`.

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"

pass_count=0
fail_count=0

say_pass() { echo "[PASS] $1"; pass_count=$((pass_count + 1)); }
say_fail() { echo "[FAIL] $1"; fail_count=$((fail_count + 1)); }

# Same extraction setup.sh uses to report an installed version. `[^"]*` rather
# than `.*` so trailing text after the closing quote is not absorbed.
read_version() {
    var="$1"
    file="$2"
    sed -n "s/^$var=\"\\([^\"]*\\)\"/\\1/p" "$file" | head -n 1
}

check_declaration() {
    var="$1"
    file="$2"
    rel="${file#"$PROJECT_ROOT"/}"

    if ! grep -q "^$var=" "$file"; then
        say_fail "$rel does not declare $var"
        return
    fi

    line="$(grep -m 1 "^$var=" "$file")"
    if printf '%s\n' "$line" | grep -Eq "^$var=\"v[0-9]+\.[0-9]+\.[0-9]+\"$"; then
        say_pass "$rel declares $var alone on its line"
    else
        say_fail "$rel declares $var as: $line"
    fi
}

echo "=== Version Declarations ==="

check_declaration VERSION "$PROJECT_ROOT/setup.sh"
check_declaration WG_VERSION "$PROJECT_ROOT/wg.sh"
check_declaration OVPN_VERSION "$PROJECT_ROOT/ovpn.sh"

setup_version="$(read_version VERSION "$PROJECT_ROOT/setup.sh")"
wg_version="$(read_version WG_VERSION "$PROJECT_ROOT/wg.sh")"
ovpn_version="$(read_version OVPN_VERSION "$PROJECT_ROOT/ovpn.sh")"

for entry in "setup.sh=$setup_version" "wg.sh=$wg_version" "ovpn.sh=$ovpn_version"; do
    name="${entry%%=*}"
    value="${entry#*=}"
    if printf '%s\n' "$value" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'; then
        say_pass "$name reports a plain version ($value)"
    else
        say_fail "$name reports a malformed version: $value"
    fi
done

if [ "$setup_version" = "$wg_version" ] && [ "$setup_version" = "$ovpn_version" ]; then
    say_pass "all three scripts report $setup_version"
else
    say_fail "versions disagree: setup=$setup_version wg=$wg_version ovpn=$ovpn_version"
fi

# The updater cron install needs CRON_FILE, and the v1.4.1 merge removed it.
if grep -qx 'CRON_FILE="/etc/crontabs/root"' "$PROJECT_ROOT/setup.sh"; then
    say_pass "CRON_FILE is defined on its own line"
else
    say_fail "CRON_FILE is not defined on its own line"
fi

echo "=== Version Declarations: $pass_count passed, $fail_count failed ==="
[ "$fail_count" -eq 0 ]
