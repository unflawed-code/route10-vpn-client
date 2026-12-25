#!/bin/sh
# Regression: the router keeps /etc in RAM, so the updater cron entry and the
# uci version values are lost on reboot. setup.sh must add its call into
# /cfg/post-cfg.sh once, and leave the file alone when the line is already there.

set -eu

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)"

pass_count=0
fail_count=0

say_pass() { echo "[PASS] $1"; pass_count=$((pass_count + 1)); }
say_fail() { echo "[FAIL] $1"; fail_count=$((fail_count + 1)); }

work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

# Pull just the function out of setup.sh so the test never runs the rest of it.
sed -n '/^configure_boot_hook() {/,/^}/p' "$PROJECT_ROOT/setup.sh" > "$work_dir/configure_boot_hook.sh"

if [ -s "$work_dir/configure_boot_hook.sh" ]; then
    say_pass "setup.sh defines configure_boot_hook"
else
    say_fail "setup.sh has no configure_boot_hook function"
fi

run_hook() {
    env POST_CFG_FILE="$1" SCRIPT_DIR="/cfg/vpn-custom" \
        sh -c '. "$1"; configure_boot_hook' _ "$work_dir/configure_boot_hook.sh"
}

hook_line="/bin/ash /cfg/vpn-custom/setup.sh --non-interactive"

echo "=== Boot Hook ==="

# 1. Missing hook file: nothing is created.
run_hook "$work_dir/missing.sh" >/dev/null 2>&1 || true
if [ -e "$work_dir/missing.sh" ]; then
    say_fail "a missing post-cfg.sh is left alone"
else
    say_pass "a missing post-cfg.sh is left alone"
fi

# 2. Existing post-cfg.sh: the line is added after the shebang, once.
post_cfg="$work_dir/post-cfg.sh"
printf '%s\n' '#!/bin/ash' '/etc/init.d/foo start' 'exit 0' > "$post_cfg"
run_hook "$post_cfg" >/dev/null 2>&1 || true

if grep -Fqx "$hook_line" "$post_cfg"; then
    say_pass "hook line is added to post-cfg.sh"
else
    say_fail "hook line is missing from post-cfg.sh"
fi

if [ "$(head -n 1 "$post_cfg")" = "#!/bin/ash" ]; then
    say_pass "shebang stays on the first line"
else
    say_fail "shebang is no longer line one: $(head -n 1 "$post_cfg")"
fi

if [ "$(wc -l < "$post_cfg" | tr -d '[:space:]')" = "4" ]; then
    say_pass "post-cfg.sh keeps its original three lines"
else
    say_fail "post-cfg.sh line count changed unexpectedly"
fi

# 3. Running setup.sh again must not add a second copy.
run_hook "$post_cfg" >/dev/null 2>&1 || true
if [ "$(grep -Fxc "$hook_line" "$post_cfg")" = "1" ]; then
    say_pass "second run leaves one hook line"
else
    say_fail "second run changed the hook line count"
fi

# 4. A post-cfg.sh that already calls a setup.sh from the same directory with
#    the same arguments is not touched.
custom="$work_dir/custom.sh"
printf '%s\n' '#!/bin/ash' "$hook_line" 'exit 0' > "$custom"
before="$(cksum < "$custom")"
run_hook "$custom" >/dev/null 2>&1 || true
after="$(cksum < "$custom")"
if [ "$before" = "$after" ]; then
    say_pass "an existing hook line is left untouched"
else
    say_fail "an existing hook line was rewritten"
fi

echo "=== Boot Hook: $pass_count passed, $fail_count failed ==="
[ "$fail_count" -eq 0 ]
