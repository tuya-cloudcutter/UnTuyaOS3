#!/usr/bin/env bash
#
# connect.sh - Scan for open (unencrypted) Wi-Fi networks whose SSID ends in
#              "-XXXX" (where XXXX are four hex characters), then connect to the
#              first match.
#
# Requires: iw, ip, and root privileges (scanning/connecting need CAP_NET_ADMIN).
# If NetworkManager manages the interface, it is set unmanaged for the run; the
# caller (UnTuyaOS3.sh -> restore-network.sh) hands it back on exit.
#
# Sourcing-safe: when sourced it returns instead of exiting (so it never closes
# your shell), and it restores shell options and helper functions on the way out.
#
#     ./connect.sh [iface]        # run normally
#     source ./connect.sh [iface] # source into the current shell

# Detect sourced vs executed (must run at top level, not inside a function).
if (return 0 2>/dev/null); then __UNT_SOURCED=1; else __UNT_SOURCED=0; fi

# Snapshot caller's shell options so we can restore them afterwards.
__UNT_OPTS="$(set +o)"
set -u

SCAN_INTERVAL=1                      # seconds between scans / status dots
# Ends with '-' + 4 hex chars. Written out as explicit character classes rather
# than '-[0-9A-Fa-f]{4}$' because some awk builds don't honour {n} intervals.
SSID_REGEX='-[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]$'
__UNT_IFACE_ARG="${1:-}"             # optional: wireless interface as first arg

die() { printf '\nerror: %s\n' "$*" >&2; }

# Clear per-link DNS that a DHCP client may have registered for an interface,
# across the common resolvers (systemd-resolved and classic resolvconf).
clear_link_dns() {
    if command -v resolvectl >/dev/null 2>&1; then
        resolvectl revert "$1" >/dev/null 2>&1
        resolvectl flush-caches >/dev/null 2>&1
    fi
    if command -v resolvconf >/dev/null 2>&1; then
        resolvconf -d "$1.dhclient" >/dev/null 2>&1
        resolvconf -d "$1.udhcpc" >/dev/null 2>&1
        resolvconf -d "$1" >/dev/null 2>&1
    fi
}

# Is NetworkManager running and managing interface $1? "unmanaged" is the only
# device state meaning NM leaves it alone (unavailable/disconnected/etc. are
# all managed).
nm_manages() {
    local st
    command -v nmcli >/dev/null 2>&1 || return 1
    [ "$(nmcli -t -f RUNNING general 2>/dev/null)" = running ] || return 1
    st="$(nmcli -t -f DEVICE,STATE device status 2>/dev/null | awk -F: -v d="$1" '$1==d{print $2; exit}')"
    [ -n "$st" ] && [ "$st" != unmanaged ]
}

# Parse scan output on stdin; arg: <ssid-regex>. Prints matching open SSIDs.
parse_scan() {
    awk -v re="$1" '
        function flush() {
            if (ssid != "" && !enc && ssid ~ re) { print ssid }
        }
        /^BSS /            { flush(); ssid=""; enc=0; next }
        /capability:/      { if (index($0, "Privacy")) enc=1; next }
        /^[ \t]*RSN:/      { enc=1; next }
        /^[ \t]*WPA:/      { enc=1; next }
        /^[ \t]*SSID:/ {
            sub(/^[ \t]*SSID:[ ]?/, "")   # preserve SSIDs containing spaces
            ssid=$0
            next
        }
        END { flush() }
    '
}

__connect_main() {
    local iface="$__UNT_IFACE_ARG"
    local match=""

    command -v iw >/dev/null 2>&1 || { die "'iw' not found in PATH"; return 1; }
    command -v ip >/dev/null 2>&1 || { die "'ip' not found in PATH"; return 1; }

    if [ "$(id -u)" -ne 0 ]; then
        die "must be run as root (scanning and connecting require elevated privileges)"
        return 1
    fi

    if [ -z "$iface" ]; then
        iface="$(iw dev | awk '$1=="Interface"{print $2; exit}')"
    fi
    [ -n "$iface" ] || { die "no wireless interface found (try: connect.sh <iface>)"; return 1; }
    # A mistyped interface would otherwise make the scan loop below retry forever.
    iw dev "$iface" info >/dev/null 2>&1 || { die "'$iface' is not a wireless interface"; return 1; }

    # If NetworkManager manages this interface it will fight us: re-scanning,
    # dropping the association, or running its own DHCP. Mark it unmanaged for
    # this run. UNTUYAOS3_IFACE is exported now (not only after association) so
    # the caller hands the interface back to NetworkManager on every exit path.
    if nm_manages "$iface"; then
        printf 'NetworkManager manages %s; setting it unmanaged for this run\n' "$iface"
        if nmcli dev set "$iface" managed no >/dev/null 2>&1; then
            export UNTUYAOS3_IFACE="$iface"
            sleep 1   # let NetworkManager release the interface
        else
            printf 'warning: could not set %s unmanaged; NetworkManager may interfere\n' "$iface" >&2
        fi
    fi

    # Unblock the radio (rfkill soft-block) and bring the interface up. Both an
    # rfkill block and a DOWN link make scans fail with "Network is down (-100)".
    bring_up() {
        command -v rfkill >/dev/null 2>&1 && rfkill unblock wifi 2>/dev/null
        ip link set "$1" up 2>/dev/null
    }
    bring_up "$iface"
    sleep 1

    printf 'Scanning on %s for an open SmartLife AP\n' "$iface"

    local raw rc scan_err_shown=0
    while :; do
        # Capture stdout+stderr and the exit code so a failing scan is visible
        # instead of silently looping (e.g. "Device or resource busy (-16)" when
        # another service manages the interface, or "Network is down (-100)").
        raw="$(iw dev "$iface" scan 2>&1)"
        rc=$?
        if [ "$rc" -ne 0 ]; then
            if [ "$scan_err_shown" -eq 0 ]; then
                printf '\niw scan on %s failed (exit %d): %s\n' "$iface" "$rc" \
                    "$(printf '%s' "$raw" | tr '\n' ' ' | sed 's/  */ /g')" >&2
                printf 'Bringing %s up and retrying' "$iface" >&2
                scan_err_shown=1
            else
                printf '.' >&2
            fi
            # The interface may be down or rfkill-blocked; try to recover before
            # the next scan attempt.
            bring_up "$iface"
            sleep "$SCAN_INTERVAL"
            continue
        fi
        match="$(printf '%s\n' "$raw" | parse_scan "$SSID_REGEX" | head -n 1)"
        [ -n "$match" ] && break
        printf '.'
        sleep "$SCAN_INTERVAL"
    done

    printf '\nFound open network: %s\n' "$match"

    # Ensure the interface is up but not currently associated before joining.
    bring_up "$iface"
    iw dev "$iface" disconnect 2>/dev/null

    # Record the interface and SSID we joined so the caller can scope a later
    # disconnect to exactly this link (and verify it's still the one connected).
    export UNTUYAOS3_IFACE="$iface"
    export UNTUYAOS3_SSID="$match"

    # --- Connection: try iw first, fall back to NetworkManager ---------------
    # `iw connect` works for open networks and has no dependency beyond iw.
    # However, some drivers (notably Intel iwlwifi AX200/AX210/AX211) fail to
    # maintain the association with the device AP because it omits WMM parameters
    # from AssocResp. The kernel logs "AP bug: WMM param missing from AssocResp"
    # and the driver eventually self-disconnects. NetworkManager handles this
    # more gracefully by retrying internally, so we fall back to it when iw
    # connect fails and nmcli is available.

    # Extract the BSSID for this SSID from the last scan, so the NM fallback
    # can pin the connection and avoid re-scanning with a randomised MAC.
    local bssid=""
    bssid="$(printf '%s\n' "$raw" | awk -v ssid="$match" '
        /^BSS / { gsub(/[()]/, ""); b=$2 }
        /^\t*SSID:/ { sub(/^[ \t]*SSID:[ ]?/, ""); if ($0 == ssid) { print b; exit } }
    ')"

    printf 'Connecting...\n'
    local __UNT_CONNECTED=0

    # Attempt 1: iw connect (works on RPi and minimal systems without NM).
    if iw dev "$iface" connect -w "$match" 2>/dev/null; then
        # Verify the link is actually up (iw connect can return 0 on timeout).
        sleep 1
        if iw dev "$iface" link 2>/dev/null | grep -q 'Connected'; then
            __UNT_CONNECTED=1
        fi
    fi

    # Attempt 2: NetworkManager (handles WMM-less APs and driver quirks).
    if [ "$__UNT_CONNECTED" -eq 0 ] && command -v nmcli >/dev/null 2>&1; then
        printf 'iw connect failed; trying NetworkManager...\n'

        # Re-enable NM management for this interface so it can connect.
        nmcli dev set "$iface" managed yes 2>/dev/null
        sleep 2

        # Create a temporary connection profile. Pin the BSSID to avoid
        # re-scanning with a randomised MAC (which loses the target AP).
        # Use the real hardware MAC to match what the AP already saw.
        local __UNT_NM_CON="untuyaos3-${match}"
        nmcli connection delete "$__UNT_NM_CON" 2>/dev/null
        local nm_add_args="type wifi con-name $__UNT_NM_CON ifname $iface ssid $match"
        nm_add_args="$nm_add_args wifi.cloned-mac-address permanent"
        nm_add_args="$nm_add_args connection.autoconnect no"
        [ -n "$bssid" ] && nm_add_args="$nm_add_args wifi.bssid $bssid"
        # shellcheck disable=SC2086
        nmcli connection add $nm_add_args 2>/dev/null

        if nmcli connection up "$__UNT_NM_CON" 2>/dev/null; then
            sleep 3
            if iw dev "$iface" link 2>/dev/null | grep -q 'Connected'; then
                __UNT_CONNECTED=1
                # NM handles DHCP itself; mark that we used the NM path so the
                # cleanup function knows to delete the temporary profile.
                export UNTUYAOS3_NM_CON="$__UNT_NM_CON"
            fi
        fi

        if [ "$__UNT_CONNECTED" -eq 0 ]; then
            # NM also failed; clean up and restore unmanaged state.
            nmcli connection delete "$__UNT_NM_CON" 2>/dev/null
            nmcli dev set "$iface" managed no 2>/dev/null
        fi
    fi

    [ "$__UNT_CONNECTED" -eq 1 ] || { die "failed to associate with '$match'"; return 1; }

    # --- Obtain an IP address ------------------------------------------------
    # Snapshot resolv.conf before DHCP. The device AP's lease advertises a bogus
    # DNS server that the DHCP client would write into /etc/resolv.conf, breaking
    # name resolution on every interface. We restore it afterwards.
    local __UNT_RESOLV_WAS=""
    if [ -L /etc/resolv.conf ]; then
        __UNT_RESOLV_WAS="link:$(readlink /etc/resolv.conf)"
    elif [ -f /etc/resolv.conf ]; then
        __UNT_RESOLV_WAS="file:$(mktemp)"
        cat /etc/resolv.conf > "${__UNT_RESOLV_WAS#file:}" 2>/dev/null
    fi

    # If NM connected us it also ran DHCP; skip manual DHCP in that case.
    if [ -z "${UNTUYAOS3_NM_CON:-}" ]; then
        if command -v dhclient >/dev/null 2>&1; then
            dhclient -1 "$iface" >/dev/null 2>&1
            dhclient -x "$iface" >/dev/null 2>&1
        elif command -v dhcpcd >/dev/null 2>&1; then
            dhcpcd -1 -p --nohook resolv.conf "$iface" >/dev/null 2>&1
        elif command -v udhcpc >/dev/null 2>&1; then
            udhcpc -i "$iface" -q -n >/dev/null 2>&1
        fi
    fi

    # Restore resolv.conf to its exact pre-DHCP state.
    case "$__UNT_RESOLV_WAS" in
        link:*) ln -sf "${__UNT_RESOLV_WAS#link:}" /etc/resolv.conf 2>/dev/null ;;
        file:*) cat "${__UNT_RESOLV_WAS#file:}" > /etc/resolv.conf 2>/dev/null
                rm -f "${__UNT_RESOLV_WAS#file:}" ;;
    esac

    clear_link_dns "$iface"

    # Without an address the OTA upload can't reach the device.
    local addr
    addr="$(ip -4 -o addr show dev "$iface" | awk '{print $4; exit}')"
    [ -n "$addr" ] || { die "DHCP did not assign an address on '$iface'"; return 1; }

    printf 'Connected to %s (address %s)\n' "$match" "$addr"
}

__connect_main
__UNT_RC=$?

# Restore caller's shell options and clean up helpers (sourcing-safe).
eval "$__UNT_OPTS"
unset __UNT_OPTS __UNT_IFACE_ARG
unset -f die parse_scan bring_up clear_link_dns nm_manages 2>/dev/null
if [ "$__UNT_SOURCED" = 1 ]; then
    unset __UNT_SOURCED
    return "$__UNT_RC"
fi
unset __UNT_SOURCED
exit "$__UNT_RC"
