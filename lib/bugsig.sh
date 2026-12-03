#!/usr/bin/env bash
# ============================================================================
# lib/bugsig.sh - KNOWN-BUG SIGNATURE CATALOG (shared by bugz, logz, wifiz)
# ----------------------------------------------------------------------------
# The suite's answer to "the log says something is wrong but what IS it?".
#
# A generic error counter tells you there are 14 warnings. It does not tell
# you that 14 of them are the iwlwifi firmware bug, that it is fixed by
# reloading the module, and that the fix has not been applied since the last
# kernel update. This file holds the KNOWN signatures: a regular expression
# that identifies a specific, named, already-understood failure, together
# with what it means and what actually fixes it.
#
# Three tools read this one catalog, so they never disagree:
#
#   bugz    - hunts every known signature in the journal + kernel ring buffer
#   logz    - its [w] / [n] filters narrow the scan to wireless / network
#   wifiz   - its wireless section names the specific fault it found
#
# Every signature is:
#   id       stable slug, used in JSON output and by --list
#   category wifi | net | disk | mem | svc | sys
#   severity crit | warn | info
#   title    one line, human readable
#   pattern  ERE, matched case-insensitively against a log line
#   fix      the command (or the action) that actually resolves it
#
# The patterns are deliberately plain: they must behave the same in grep -E
# and in awk's ERE engine, so no backslash escapes and no lookarounds.
# ============================================================================

[[ -n "${_BUGSIG_SH_LOADED:-}" ]] && return 0
_BUGSIG_SH_LOADED=1

declare -a BUGSIG_ID=() BUGSIG_CAT=() BUGSIG_SEV=() BUGSIG_TITLE=()
declare -a BUGSIG_PATTERN=() BUGSIG_FIX=()

# bugsig_add <id> <category> <severity> <title> <pattern> <fix>
bugsig_add() {
    BUGSIG_ID+=("$1")
    BUGSIG_CAT+=("$2")
    BUGSIG_SEV+=("$3")
    BUGSIG_TITLE+=("$4")
    BUGSIG_PATTERN+=("$5")
    BUGSIG_FIX+=("$6")
}

# ---------------------------------------------------------------------------
# THE CATALOG
# ---------------------------------------------------------------------------
bugsig_load() {
    [[ ${#BUGSIG_ID[@]} -gt 0 ]] && return 0

    # ---- WIRELESS ------------------------------------------------------
    # The family that bites hardest: the adapter is present, the driver
    # loaded, and the link still will not come up.
    bugsig_add "wifi_iwl_microcode" wifi crit \
        "Intel Wi-Fi firmware crashed (microcode error)" \
        "Microcode SW error|iwlwifi.*Error posting|iwlwifi.*Firmware error" \
        "Reload the driver: sudo modprobe -r iwlwifi && sudo modprobe iwlwifi"

    bugsig_add "wifi_iwl_ihv" wifi crit \
        "Intel Wi-Fi could not talk to the firmware" \
        "Failed to send IHV command|Microcode SW error dead" \
        "Reload the driver: sudo modprobe -r iwlwifi && sudo modprobe iwlwifi"

    bugsig_add "wifi_iwl_no_fw" wifi crit \
        "Wi-Fi firmware file is missing from the system" \
        "Direct firmware load for .* failed|iwlwifi.*no firmware" \
        "Install the firmware: sudo apt install linux-firmware"

    bugsig_add "wifi_auth_failed" wifi crit \
        "Wi-Fi password was rejected (4-way handshake failed)" \
        "4-way handshake failed|WPA: Key negotiation failed|CTRL-EVENT-EAP-FAILURE" \
        "Re-enter the password: nmcli connection edit <ssid>"

    bugsig_add "wifi_ssid_temp_disabled" wifi crit \
        "Access point temporarily blocked this station (usually a bad password)" \
        "CTRL-EVENT-SSID-TEMP-DISABLED" \
        "The AP is refusing this device - fix the password, then: nmcli connection up <ssid>"

    bugsig_add "wifi_assoc_failed" wifi warn \
        "Adapter could not join the network" \
        "association request to the driver failed|Failed to (re)associate|CTRL-EVENT-SSID-STATUS-CHANGED.*not-connected" \
        "Forget and re-join: nmcli connection down <ssid> && nmcli connection up <ssid>"

    bugsig_add "wifi_beacon_loss" wifi warn \
        "Access point beacons were lost - the link is too weak or too congested" \
        "beacon loss|losing beacon" \
        "Move closer to the AP, or move to a cleaner channel: ./wifiz --scan"

    bugsig_add "wifi_deauth" wifi warn \
        "Access point deauthenticated this device" \
        "deauthenticated.*reason=[0-9]+|disconnected by peer" \
        "Check the AP client limit and the password: nmcli connection up <ssid>"

    bugsig_add "wifi_mac80211_watchdog" wifi crit \
        "Wi-Fi driver hung - the kernel killed the interface" \
        "mac80211.*watchdog|NETDEV WATCHDOG.*wlan" \
        "Reload the driver: sudo modprobe -r <driver> && sudo modprobe <driver>"

    bugsig_add "wifi_cfg80211_timeout" wifi warn \
        "Kernel wireless stack timed out talking to the driver" \
        "cfg80211.*Timeout|nl80211: Could not send interface" \
        "Reload the stack: sudo modprobe -r cfg80211 && sudo modprobe cfg80211"

    bugsig_add "wifi_driver_fatal" wifi crit \
        "Wi-Fi driver reported a fatal error" \
        "ath10k.*firmware crash|ath11k.*firmware crash|rtw88.*(error|failed)|mt7921.*(error|failed)|brcmfmac.*(error|failed)" \
        "Reload the driver: sudo modprobe -r <driver> && sudo modprobe <driver>"

    bugsig_add "wifi_nm_activation" wifi crit \
        "NetworkManager could not activate the wireless connection" \
        "NetworkManager.*wlan.*(activation failed|failed to activate|state change.*disconnected)" \
        "Bring it up by hand to see the error: nmcli connection up <ssid>"

    bugsig_add "wifi_rfkill" wifi crit \
        "The radio is blocked by a kill switch" \
        "rfkill.*(blocked|soft block)|Soft blocked: yes" \
        "Unblock the radio: sudo rfkill unblock wifi"

    bugsig_add "wifi_regdomain" wifi warn \
        "Regulatory domain / country code does not match - some channels are hidden" \
        "regulatory domain|ieee80211.*country|crda: Received CRDA" \
        "Set the country code: sudo iw reg set <country-code>"

    bugsig_add "wifi_no_interface" wifi crit \
        "A wireless interface was expected but the kernel has none" \
        "nl80211: No such device|interface wlan.*does not exist|wlan.*: Unknown interface" \
        "The adapter is not bound - check it: ./driverz --net"

    # ---- NETWORK -------------------------------------------------------
    bugsig_add "net_dhcp_no_offer" net crit \
        "DHCP server never answered - no address was assigned" \
        "no DHCPOFFERS received|DHCP discovery failed|DHCP: no offer" \
        "Renew the lease by hand: sudo dhclient -v <iface>"

    bugsig_add "net_dhcp_failed" net crit \
        "DHCP failed on this interface" \
        "dhcp4.*(failed|timeout)|dhclient.*failed|Address already in use" \
        "Renew the lease by hand: sudo dhclient -v <iface>"

    bugsig_add "net_dns_failed" net warn \
        "DNS resolution is failing" \
        "systemd-resolved.*(DNS|SERVFAIL|Server returned error)|Temporary failure in name resolution" \
        "Check the resolver path: ./dnsz"

    bugsig_add "net_carrier_lost" net warn \
        "The physical link dropped (cable or switch port)" \
        "carrier lost|link is down|NIC Link is Down" \
        "Check the cable and the switch port, then: ip link show <iface>"

    bugsig_add "net_activation_failed" net crit \
        "NetworkManager could not activate this connection" \
        "Connection activation failed|NetworkManager.*state change.*-> (disconnected|failed)" \
        "See why: nmcli connection up <name>"

    bugsig_add "net_ipv6_ra" net warn \
        "IPv6 autoconfiguration failed - no global IPv6 address" \
        "IPv6.*(autoconf|router advertisement).*(fail|error)" \
        "Check IPv6 support upstream, then: ./networkz"

    bugsig_add "net_conntrack_full" net crit \
        "The connection tracking table is full - new connections are dropped" \
        "nf_conntrack: table full|nf_conntrack.*max" \
        "Raise the limit: sudo sysctl -w net.netfilter.nf_conntrack_max=262144"

    bugsig_add "net_watchdog" net crit \
        "A network driver hung and the kernel reset it" \
        "NETDEV WATCHDOG" \
        "Reload the driver: sudo modprobe -r <driver> && sudo modprobe <driver>"

    bugsig_add "net_martian" net warn \
        "Packets arrived with impossible source addresses" \
        "martian source|martian destination" \
        "Usually a routing or asymmetric-path problem: ./networkz"

    bugsig_add "net_syn_flood" net warn \
        "The kernel suspected a SYN flood" \
        "Possible SYN flooding|TCP: request_sock_TCP" \
        "Leave it to the kernel, or: sudo sysctl -w net.ipv4.tcp_syncookies=1"

    # ---- DISK ----------------------------------------------------------
    bugsig_add "disk_io_error" disk crit \
        "Disk I/O error - the drive may be failing" \
        "I/O error|Buffer I/O error|blk_update_request.*error" \
        "Check the drive NOW and back up: ./diskz"

    bugsig_add "disk_fs_error" disk crit \
        "Filesystem error - the filesystem may be corrupted" \
        "EXT4-fs error|XFS.*corruption|remounting filesystem read-only" \
        "Check the drive and the filesystem: ./diskz"

    bugsig_add "disk_nvme_reset" disk crit \
        "NVMe controller reset or timed out" \
        "nvme.*(timeout|reset|I/O error)|controller is down" \
        "Check the drive: ./diskz"

    bugsig_add "disk_full" disk warn \
        "The filesystem is full" \
        "No space left on device|ENOSPC|write error.*No space" \
        "Find and clear the space: ./filez  then  ./cleanupz"

    # ---- MEMORY --------------------------------------------------------
    bugsig_add "mem_oom_kill" mem crit \
        "The OOM killer killed a process" \
        "Out of memory: Killed process|oom-kill|invoked oom-killer" \
        "See what ate the memory: ./memoryz"

    bugsig_add "mem_oom_reaper" mem warn \
        "The OOM reaper is killing processes under memory pressure" \
        "oom_reaper|Memory cgroup out of memory" \
        "See what ate the memory: ./memoryz"

    # ---- SERVICES ------------------------------------------------------
    bugsig_add "svc_restart_loop" svc warn \
        "A service is crash-looping and systemd gave up restarting it" \
        "start request repeated too quickly|Failed with result.*exit-code" \
        "See why it died: systemctl status <unit> && journalctl -u <unit> -n 50"

    bugsig_add "svc_segfault" svc warn \
        "A service crashed with a segmentation fault" \
        "segfault at|Segmentation fault|core dumped" \
        "Get the core dump: ./crashz"

    bugsig_add "svc_not_found" svc info \
        "A unit referenced something that does not exist" \
        "Failed to start .*because it was not found|No such file or directory.*systemd" \
        "Check the unit: systemctl status <unit>"

    # ---- SYSTEM --------------------------------------------------------
    bugsig_add "sys_kernel_bug" sys crit \
        "The kernel itself hit a bug" \
        "kernel BUG at|Oops:|Unable to handle kernel|BUG: unable to handle" \
        "This is a kernel fault - report it upstream: ./crashz"

    bugsig_add "sys_thermal" sys warn \
        "The CPU is thermally throttling" \
        "throttl|package temperature above threshold|clock throttling" \
        "Check the cooling: ./cpuz  and  ./sensorz"

    bugsig_add "sys_utc_drift" sys info \
        "The clock jumped - certificates and logs are affected" \
        "time has been changed|Clock is being set|Time has jumped" \
        "Check the time source: timedatectl status"
}

# ---------------------------------------------------------------------------
# bugsig_cats - the categories this catalog knows about
# ---------------------------------------------------------------------------
bugsig_cats() {
    printf '%s\n' wifi net disk mem svc sys
}

# ---------------------------------------------------------------------------
# bugsig_list [category] - print the catalog (id, category, severity, title)
# ---------------------------------------------------------------------------
bugsig_list() {
    local want="${1:-}" i
    bugsig_load
    for i in "${!BUGSIG_ID[@]}"; do
        # "all" (or an empty filter) means every category, not "no category".
        if [[ -n "$want" && "$want" != "all" && "${BUGSIG_CAT[$i]}" != "$want" ]]; then
            continue
        fi
        printf '%-28s %-5s %-5s %s\n' "${BUGSIG_ID[$i]}" "${BUGSIG_CAT[$i]}" \
            "${BUGSIG_SEV[$i]}" "${BUGSIG_TITLE[$i]}"
    done
}

# ---------------------------------------------------------------------------
# bugsig_scan <source-file> [category] - scan a file for known signatures.
#
# Prints one TSV row per signature that matched:
#     id <TAB> count <TAB> first-sample-line
#
# Two passes, on purpose. The first is a single grep with every pattern
# OR'ed together: it shrinks a 200 MB journal to the few hundred lines that
# could possibly match. The second walks only those lines and attributes
# each one to the signature it belongs to. Doing it the other way round -
# one grep per signature over the whole journal - costs a full read of the
# journal per signature and turns a two-second scan into a two-minute one.
# ---------------------------------------------------------------------------
bugsig_scan() {
    local src="$1" cat="${2:-all}"
    bugsig_load
    [[ -r "$src" ]] || return 0

    local tmpd patf comb candf
    tmpd=$(mktemp -d "${TMPDIR:-/tmp}/bugsig.XXXXXX") || return 0
    patf="$tmpd/pat"; comb="$tmpd/comb"; candf="$tmpd/cand"
    : > "$patf"

    local i
    for i in "${!BUGSIG_ID[@]}"; do
        [[ "$cat" == "all" || "${BUGSIG_CAT[$i]}" == "$cat" ]] || continue
        [[ -n "${BUGSIG_PATTERN[$i]}" ]] || continue
        printf '%s\t%s\n' "${BUGSIG_ID[$i]}" "${BUGSIG_PATTERN[$i]}" >> "$patf"
    done
    [[ -s "$patf" ]] || { rm -rf "$tmpd"; return 0; }

    # One pass over the whole source, one pattern per line. grep -f
    # treats EVERY LINE of the pattern file as a separate alternative, so
    # the file is the OR of all signatures. Printing them on one line
    # instead would make it require ALL of them in sequence - and match
    # nothing at all.
    awk -F'\t' '{ print "(" $2 ")" }' "$patf" > "$comb"
    grep -Eif "$comb" -- "$src" > "$candf" 2>/dev/null || true
    [[ -s "$candf" ]] || { rm -rf "$tmpd"; return 0; }

    # Attribute the survivors to the signature they belong to.
    # The pattern file is read in BEGIN only: passing it as an input file
    # too would feed the PATTERNS through the matcher, and every signature
    # would "match" its own pattern text.
    awk -v patf="$patf" '
        BEGIN {
            while ((getline line < patf) > 0) {
                n++
                split(line, a, "\t")
                pid[n] = a[1]
                pat[n] = a[2]
            }
        }
        {
            line = $0
            for (i = 1; i <= n; i++) {
                p = pat[i]
                if (line ~ p) {
                    cnt[p]++
                    if (!(p in samp)) {
                        s = line
                        if (length(s) > 200) s = substr(s, 1, 197) "..."
                        samp[p] = s
                    }
                }
            }
        }
        END {
            for (i = 1; i <= n; i++) {
                p = pat[i]
                if (p in cnt) printf "%s\t%d\t%s\n", pid[i], cnt[p], samp[p]
            }
        }
    ' "$candf"

    rm -rf "$tmpd"
    return 0
}

# ---------------------------------------------------------------------------
# bugsig_meta <id> - the human details of one signature
#   prints: category <TAB> severity <TAB> title <TAB> fix
# ---------------------------------------------------------------------------
bugsig_meta() {
    local want="$1" i
    bugsig_load
    for i in "${!BUGSIG_ID[@]}"; do
        if [[ "${BUGSIG_ID[$i]}" == "$want" ]]; then
            printf '%s\t%s\t%s\t%s\n' "${BUGSIG_CAT[$i]}" "${BUGSIG_SEV[$i]}" \
                "${BUGSIG_TITLE[$i]}" "${BUGSIG_FIX[$i]}"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# bugsig_fix <id> - just the fix line
# ---------------------------------------------------------------------------
bugsig_fix() {
    local want="$1" i
    bugsig_load
    for i in "${!BUGSIG_ID[@]}"; do
        [[ "${BUGSIG_ID[$i]}" == "$want" ]] || continue
        printf '%s\n' "${BUGSIG_FIX[$i]}"
        return 0
    done
    return 1
}
