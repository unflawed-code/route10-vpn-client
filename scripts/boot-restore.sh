#!/bin/sh
# Restore committed VPN interfaces after a reboot or firmware update.
#
# /tmp and /etc are RAM-backed on the router, so the SQLite state and the
# generated UCI/hotplug files are gone at boot. Committed interface definitions
# are saved to .state/interfaces.state (on /cfg) by db_persist_state. This
# script waits for the system and WAN, then re-stages and commits each saved
# interface so tunnels come back without manual action.

set -u

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
PROJECT_ROOT="${VPN_BOOT_PROJECT_ROOT:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}"
# project-config.sh resolves VPN_BASE_DIR from SCRIPT_DIR when it is unset, and
# here SCRIPT_DIR is the scripts subfolder. Preset it so project.conf is loaded
# from the install root (not scripts/project.conf).
VPN_BASE_DIR="${VPN_BASE_DIR:-$PROJECT_ROOT}"

[ -f "${PROJECT_ROOT}/lib/project-config.sh" ] && . "${PROJECT_ROOT}/lib/project-config.sh"
[ -f "${PROJECT_ROOT}/lib/common.sh" ] && . "${PROJECT_ROOT}/lib/common.sh"

VPN_PREFIX="${VPN_PREFIX:-vpnx1}"
VPN_BOOT_RESTORE="${VPN_BOOT_RESTORE:-1}"
VPN_BOOT_WAN_TIMEOUT="${VPN_BOOT_WAN_TIMEOUT:-90}"
VPN_STATE_DIR="${VPN_STATE_DIR:-${VPN_BASE_DIR}/.state}"
VPN_STATE_FILE="${VPN_STATE_FILE:-${VPN_STATE_DIR}/interfaces.state}"
PBR_DB_PATH="${PBR_DB_PATH:-/tmp/${VPN_PREFIX}/pbr.db}"
WG_SCRIPT="${WG_SCRIPT:-${PROJECT_ROOT}/wg.sh}"
OVPN_SCRIPT="${OVPN_SCRIPT:-${PROJECT_ROOT}/ovpn.sh}"

# Count committed interfaces already in the runtime DB.
db_committed_count() {
    [ -f "$PBR_DB_PATH" ] || { echo 0; return 0; }
    local count
    count=$(sqlite3 "$PBR_DB_PATH" "SELECT COUNT(*) FROM interfaces WHERE committed = 1;" 2>/dev/null || true)
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    echo "$count"
}

# Re-stage one saved interface with its wrapper script.
# Args: type name conf targets domains ipv6_mode
stage_saved_interface() {
    local type="$1" name="$2" conf="$3" targets="$4" domains="$5" ipv6_mode="$6"
    local script

    case "$conf" in
        /*) ;;
        *) conf="${PROJECT_ROOT}/${conf}" ;;
    esac
    if [ ! -f "$conf" ]; then
        echo "Boot restore: config file not found for ${name}: ${conf}" >&2
        return 1
    fi

    case "$type" in
        wireguard) script="$WG_SCRIPT" ;;
        openvpn)   script="$OVPN_SCRIPT" ;;
        *)
            echo "Boot restore: unknown interface type for ${name}: ${type}" >&2
            return 1
            ;;
    esac
    if [ ! -f "$script" ]; then
        echo "Boot restore: missing wrapper script for ${name}: ${script}" >&2
        return 1
    fi

    if [ "$type" = "wireguard" ] && [ -n "$domains" ] && [ "$domains" != "none" ]; then
        echo "Boot restore: staging ${name} (${type}, split)"
        sh "$script" "$name" -c "$conf" -d "$domains" </dev/null || return 1
    elif [ "$type" = "wireguard" ] && [ -n "$ipv6_mode" ] && [ "$ipv6_mode" != "nat66" ]; then
        echo "Boot restore: staging ${name} (${type})"
        sh "$script" "$name" -c "$conf" -t "${targets:-none}" --ipv6-mode "$ipv6_mode" </dev/null || return 1
    else
        echo "Boot restore: staging ${name} (${type})"
        sh "$script" "$name" -c "$conf" -t "${targets:-none}" </dev/null || return 1
    fi
    return 0
}

restore_vpn_interfaces() {
    [ "$VPN_BOOT_RESTORE" = "1" ] || return 0
    [ -f "$VPN_STATE_FILE" ] && [ -s "$VPN_STATE_FILE" ] || return 0
    # A header-only file (all interfaces deleted) must not delay boot.
    grep -qE '^(wireguard|openvpn)\|' "$VPN_STATE_FILE" 2>/dev/null || return 0
    if [ "$(db_committed_count)" -gt 0 ]; then
        return 0
    fi

    echo "Boot restore: waiting for system and WAN..."
    if type wait_for_system_ready >/dev/null 2>&1; then
        wait_for_system_ready
    fi
    if type wait_for_wan_ready >/dev/null 2>&1; then
        wait_for_wan_ready "$VPN_BOOT_WAN_TIMEOUT" || true
    fi

    local wg_staged=0 ovpn_staged=0
    local type name conf rt targets domains dns ipv6_mode
    while IFS='|' read -r type name conf rt targets domains dns ipv6_mode; do
        case "$type" in
            ''|\#*) continue ;;
        esac
        if stage_saved_interface "$type" "$name" "$conf" "$targets" "$domains" "$ipv6_mode"; then
            case "$type" in
                wireguard) wg_staged=$((wg_staged + 1)) ;;
                openvpn)   ovpn_staged=$((ovpn_staged + 1)) ;;
            esac
        else
            echo "Warning: boot restore failed to stage ${name}" >&2
        fi
    done < "$VPN_STATE_FILE"

    if [ "$wg_staged" -gt 0 ]; then
        echo "Boot restore: committing ${wg_staged} WireGuard interface(s)..."
        sh "$WG_SCRIPT" commit </dev/null || echo "Warning: WireGuard commit failed during boot restore" >&2
    fi
    if [ "$ovpn_staged" -gt 0 ]; then
        echo "Boot restore: committing ${ovpn_staged} OpenVPN interface(s)..."
        sh "$OVPN_SCRIPT" commit </dev/null || echo "Warning: OpenVPN commit failed during boot restore" >&2
    fi
    return 0
}

if [ "${BOOT_RESTORE_NO_MAIN:-0}" != "1" ]; then
    restore_vpn_interfaces
fi
