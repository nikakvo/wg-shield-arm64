# WG Shield Arm64 - shared helpers (sourced by every script)
# Works under busybox ash (KSU module scripts) and mksh (ksu.exec / su -c).

# The root manager starts the module's scripts with umask 0000 (seen on
# KernelSU: module.prop, state/ and the log came out 666). Every entry point
# sources this file: new files are 644 / dirs 755 unless chmod says otherwise
umask 022

MODDIR="${WGS_MODDIR:-/data/adb/modules/wg-shield}"
# 1.0-r4: everything in ONE folder (up to r3: /data/adb/wg-shield.conf and
# /data/adb/wg-shield-state/ next to it - see LEGACY_* and layout_migrate):
#   /data/adb/wg-shield/
#     settings.conf   active / last tunnel, kill switch, the other settings
#     tunnels/        imported tunnels with their keys (root only)
#     favorites       favorite tunnel names (2.4+)
#     logs/           wg-shield.log (+ .1)
#     state/          runtime, cleared at boot; state/status = contract for
#                     the sibling modules
DATA="${WGS_DATA:-/data/adb/wg-shield}"
STATE="${WGS_STATE:-$DATA/state}"
CONF="${WGS_CONFFILE:-$DATA/settings.conf}"
TUNDIR="$DATA/tunnels"
FAVS="$DATA/favorites"   # favorite tunnels, one name per line (WebUI star)
# 2.6: one backup of the tunnels in shared storage (kept when the module is
# removed - that is the point): <root>/wg-shield-backup.zip, the same kind of
# zip the WireGuard app exports (+ favorites.txt, backup-info.txt inside).
# A new backup replaces the old one.
BACKUP_ROOT="${WGS_BACKUP_ROOT:-/storage/emulated/0/wg-shield}"
[ -n "$WGS_BACKUP_ROOT" ] || [ -d /storage/emulated/0 ] || BACKUP_ROOT=/sdcard/wg-shield
BKZIP="$BACKUP_ROOT/wg-shield-backup.zip"
LOGDIR="$DATA/logs"
LOG="$LOGDIR/wg-shield.log"
LOG_MAX=262144

WGS_ADB_DIR="${WGS_ADB:-/data/adb}"
LEGACY_STATE="$WGS_ADB_DIR/wg-shield-state"
LEGACY_CONF="$WGS_ADB_DIR/wg-shield.conf"
LEGACY_LOG="$DATA/wg-shield.log"

# Absolute paths on purpose: KSU runs module scripts in busybox "standalone"
# mode, where busybox applets (its own `ip` lacks wireguard/suppress_prefixlength)
# would win over the system tools.
IP="${WGS_IP:-/system/bin/ip}"
WG="${WGS_WG:-$MODDIR/system/bin/wg}"
AWG="${WGS_AWG:-$MODDIR/system/bin/awg}"
# AmneziaWG kernel module (built in or loaded): /sys/module/amneziawg/version
AWG_SYS="${WGS_AWG_SYS:-/sys/module/amneziawg}"
# busybox of the root manager: KernelSU / SukiSU, APatch, Magisk (the first
# one present). nslookup and timeout (host-name endpoints) come only from it.
if [ -n "$WGS_BB" ]; then BB=$WGS_BB
else
    BB="$WGS_ADB_DIR/ksu/bin/busybox"
    for _b in "$WGS_ADB_DIR/ksu/bin/busybox" "$WGS_ADB_DIR/ap/bin/busybox" "$WGS_ADB_DIR/magisk/busybox"; do
        [ -x "$_b" ] && { BB=$_b; break; }
    done
    unset _b
fi
GETPROP="${WGS_GETPROP:-/system/bin/getprop}"
# resetprop of the root manager: "-w NAME VALUE" sleeps until the property is
# no longer VALUE (service.sh: screen, radio). None: getprop is asked instead.
if [ -n "$WGS_RESETPROP" ]; then RESETPROP=$WGS_RESETPROP
else
    RESETPROP=""
    for _b in "$WGS_ADB_DIR/ksu/bin/resetprop" "$WGS_ADB_DIR/ap/bin/resetprop" "$(command -v resetprop 2>/dev/null)"; do
        [ -n "$_b" ] && [ -x "$_b" ] && { RESETPROP=$_b; break; }
    done
    unset _b
fi
RT_TABLES="${WGS_RT_TABLES:-/data/misc/net/rt_tables}"

IFACE=wgs0
TABLE=51820
PREFS="5000 5001 5010 5011 5012 5013 5014 5015 5020 5021 5022"
DOWN_AFTER=180          # s without a handshake = tunnel down (WireGuard rejects keys after 180 s)
TICK=10
# Tunnel types: "wireguard" (plain configs, e.g. Proton) and "amneziawg"
# (configs with AmneziaWG keys - tun_parse decides). Both use the interface
# wgs0; the link type and the tool (wg / awg) follow the active tunnel.
# WGS_LINKTYPE (test harness only) replaces both link types with a fake one
# (veth) - then no real wg/awg calls are made.
FAKE_LINK=0; [ -n "$WGS_LINKTYPE" ] && FAKE_LINK=1

# link type for a tunnel type
link_type() { if [ "$FAKE_LINK" = 1 ]; then echo "$WGS_LINKTYPE"; else echo "$1"; fi; }
# tool for a tunnel type
wg_tool() { if [ "$1" = amneziawg ]; then echo "$AWG"; else echo "$WG"; fi; }
# kernel has AmneziaWG
awg_kernel_ok() { [ -d "$AWG_SYS" ]; }
awg_kernel_ver() { cat "$AWG_SYS/version" 2>/dev/null; }

QUIET_ON_SHUTDOWN=0

# ---- small helpers -----------------------------------------------------------
# read is a builtin: no program for the time since boot
mono_now() { read -r _mn _ < /proc/uptime; echo "${_mn%%.*}"; }
epoch_now() { date +%s; }

# the watchdog's event pipe (service.sh). wake_watchdog: something was changed,
# look at everything now. Opened read+write, so it never blocks.
EVT="$STATE/events"
wake_watchdog() { [ -p "$EVT" ] && echo wake 1<>"$EVT"; return 0; } 2>/dev/null

# ---- only our own processes -------------------------------------------------------
# Android has 32768 process numbers and gives the number of an ended process to
# another program within minutes. So a noted number alone is never enough to
# stop something: it must still be ours.
cmd_of() { tr '\0' ' ' 2>/dev/null < "/proc/$1/cmdline"; }
is_watchdog() {  # PID - this module's service.sh, not the one of another module
    [ -n "$1" ] || return 1
    case "$(cmd_of "$1")" in *"$MODDIR/service.sh "*|*/wg-shield/service.sh\ *) return 0 ;; esac
    return 1
}
is_helper() {    # PID - a program the watchdog waits for (service.sh, feed)
    [ -n "$1" ] || return 1
    case "$(cmd_of "$1")" in *"$IP monitor link route rule "*|*"inotifyd - $DATA:wy "*) return 0 ;; esac
    return 1
}
stop_child() {   # PID - stop it if this shell started it and it still runs
    [ -n "$1" ] && read -r _sc 2>/dev/null < "/proc/$1/stat" || return 0
    _sc=${_sc##*) }; _sc=${_sc#* }
    [ "${_sc%% *}" = $$ ] && kill "$1" 2>/dev/null
    return 0
}

shutting_down() {
    [ -x "$GETPROP" ] || return 1
    [ -n "$("$GETPROP" sys.powerctl 2>/dev/null)" ] && return 0
    [ -n "$("$GETPROP" sys.shutdown.requested 2>/dev/null)" ] && return 0
    return 1
}

wlog() {  # wlog LEVEL message...
    [ "$QUIET_ON_SHUTDOWN" = 1 ] && shutting_down && return 0
    lvl=$1; shift
    [ -d "$DATA" ] || return 0
    [ -d "$LOGDIR" ] || mkdir -p "$LOGDIR" 2>/dev/null
    if [ -f "$LOG" ] && [ "$(wc -c 2>/dev/null < "$LOG")" -gt "$LOG_MAX" ] 2>/dev/null; then
        mv -f "$LOG" "$LOG.1" 2>/dev/null
    fi
    # printf, not echo: mksh's echo would read a backslash in the message
    # (text quoted from a tunnel file) - "\n" would start a log line of its own
    printf '%s\n' "$(log_ts) [$lvl] $*" >> "$LOG"
}

# before the clock is set (early boot) the date is 1970: show time since boot instead
clock_sane() { [ "$(date +%Y)" -ge 2024 ] 2>/dev/null; }
log_ts() { if clock_sane; then date '+%Y-%m-%d %H:%M:%S'; else echo "boot +$(mono_now)s"; fi; }

tunnel_name_ok() {
    case "$1" in ""|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
    [ "${#1}" -le 40 ]
}

# ipv4_ok ADDRESS - four dot-separated numbers 0-255 (no prefix). No leading
# zeros: "010.1.1.1" is 10.1.1.1 for one tool, 8.1.1.1 (octal) for another,
# and iptables refuses it
ipv4_ok() {
    case "$1" in ""|*[!0-9.]*|.*|*.|*..*) return 1 ;; esac
    _o=$IFS; IFS=.; set -f; set -- $1; set +f; IFS=$_o; unset _o
    [ $# = 4 ] || return 1
    for _x in "$@"; do
        case "$_x" in 0?*) unset _x; return 1 ;; esac
        [ "${#_x}" -le 3 ] && [ "$_x" -le 255 ] 2>/dev/null || { unset _x; return 1; }
    done
    unset _x
}

# ipv6_ok ADDRESS [host] - an IPv6 address as `ip` and ip6tables read it
# (no prefix): hex groups of at most four digits, eight of them, or fewer
# around one "::"; no zone, no dotted IPv4 part. With "host" also not the
# unspecified (::) or the loopback (::1) address and not multicast (ff00::/8):
# `ip -6 addr add` refuses those on an interface
ipv6_ok() {
    case "$1" in ""|*[!0-9A-Fa-f:]*|*:::*|*::*::*|:[!:]*|*[!:]:) return 1 ;; esac
    [ "${#1}" -le 39 ] || return 1
    printf '%s\n' "$1" | awk -F: -v h="$2" '{
        n = 0; z = 1
        for (i = 1; i <= NF; i++) {
            if ($i == "") continue
            if (length($i) > 4) exit 1
            n++; g = $i; sub(/^0+/, "", g)
            if (g != "" && !(i == NF && g == "1")) z = 0
        }
        if (index($0, "::") ? n > 7 : n != 8) exit 1
        if (h != "" && (z || (length($1) == 4 && tolower(substr($1, 1, 2)) == "ff"))) exit 1
    }'
}

# ipv6_canon ADDRESS - prints the address the way the kernel's tools list it
# (`ip -6 rule` shows 2001:0DB8:0:0:0:0:0:1 as 2001:db8::1): lower case, no
# leading zeros, the longest run of two or more zero groups as "::" (the
# first one when two are as long). Nothing, and 1, when it is not a usable
# address: only hex groups and "::" - no zone ("%wlan0"), no dotted IPv4
# part - and not one whose first five groups are zero (::, ::1, the
# IPv4-mapped ones: no tunnel server, and the tools print them another way).
ipv6_canon() {
    case "$1" in ""|*[!0-9A-Fa-f:]*|*:::*|*::*::*) return 1 ;; esac
    [ "${#1}" -le 39 ] || return 1
    echo "$1" | awk '{
        s = tolower($0); d = index(s, "::"); k = 0
        if (d) {
            l = substr(s, 1, d - 1); r = substr(s, d + 2)
            nl = (l == "") ? 0 : split(l, L, ":"); nr = (r == "") ? 0 : split(r, R, ":")
            if (nl + nr > 7) exit 1
            for (i = 1; i <= nl; i++) g[++k] = L[i]
            for (i = nl + nr; i < 8; i++) g[++k] = "0"
            for (i = 1; i <= nr; i++) g[++k] = R[i]
        } else if (split(s, g, ":") != 8) exit 1
        for (i = 1; i <= 8; i++) {
            if (g[i] == "" || length(g[i]) > 4) exit 1
            sub(/^0+/, "", g[i]); if (g[i] == "") g[i] = "0"
        }
        if (g[1] g[2] g[3] g[4] g[5] == "00000") exit 1
        bs = 0; bl = 0; cl = 0
        for (i = 1; i <= 8; i++) {
            if (g[i] != "0") { cl = 0; continue }
            if (cl == 0) cs = i
            cl++; if (cl > bl) { bl = cl; bs = cs }
        }
        o = ""
        if (bl < 2) { for (i = 1; i <= 8; i++) o = o (i > 1 ? ":" : "") g[i] }
        else {
            for (i = 1; i < bs; i++) o = o (i > 1 ? ":" : "") g[i]
            o = o "::"
            for (i = bs + bl; i <= 8; i++) o = o (i > bs + bl ? ":" : "") g[i]
        }
        print o
    }'
}

# ---- settings (KEY=value, whitelist, never sourced) ---------------------------
settings_load() {
    S_ACTIVE=""; S_LAST=""; S_KILLSWITCH=1; S_AUTOSWITCH=0; S_NOTIFY=1; S_PROFILE=battery; S_CHECKS=30; S_LANDNS=0; S_KS_ERROR=0; S_GPAY=0
    [ -f "$CONF" ] || return 0
    # "|| [ -n ]": a last line without a line break (edited by hand) counts too
    while IFS='=' read -r k v || [ -n "$k" ]; do
        # edited on Windows: a carriage return at the end of the line
        case "$v" in *[!A-Za-z0-9._-]*) v=$(printf '%s' "$v" | tr -d '\r') ;; esac
        case "$k" in
            ACTIVE) tunnel_name_ok "$v" && S_ACTIVE=$v ;;
            LAST) tunnel_name_ok "$v" && S_LAST=$v ;;
            KILLSWITCH) case "$v" in 0|1) S_KILLSWITCH=$v ;; esac ;;
            AUTOSWITCH) case "$v" in 0|1) S_AUTOSWITCH=$v ;; esac ;;
            NOTIFY) case "$v" in 0|1) S_NOTIFY=$v ;; esac ;;
            PROFILE) case "$v" in battery|always) S_PROFILE=$v ;; esac ;;
            CHECKS) case "$v" in 5|30|off) S_CHECKS=$v ;; esac ;;
            LANDNS) case "$v" in 0|1) S_LANDNS=$v ;; esac ;;
            KS_ERROR) case "$v" in 0|1) S_KS_ERROR=$v ;; esac ;;
            GPAY) case "$v" in 0|1) S_GPAY=$v ;; esac ;;
        esac
    done 2>/dev/null < "$CONF"
}

settings_save() {
    tmp="$CONF.tmp.$$"
    {
        echo "# WG Shield Arm64 settings - edit with ctl.sh"
        echo "ACTIVE=$S_ACTIVE"
        echo "LAST=$S_LAST"
        echo "KILLSWITCH=$S_KILLSWITCH"
        echo "AUTOSWITCH=$S_AUTOSWITCH"
        echo "NOTIFY=$S_NOTIFY"
        echo "PROFILE=$S_PROFILE"
        echo "CHECKS=$S_CHECKS"
        echo "LANDNS=$S_LANDNS"
        echo "KS_ERROR=$S_KS_ERROR"
        echo "GPAY=$S_GPAY"
    } > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$CONF" && return 0
    rm -f "$tmp"; return 1
}

# ---- lock (mkdir + pid, stale takeover) ---------------------------------------
lock_try() {
    # _li _lp _lm, not plain names: callers keep values of their own across
    # the wait (ctl.sh pause keeps the minutes in m)
    # LOCK_NEW=1 between mkdir and the pid in it: a TERM right there left a
    # lock nobody owned, busy for 30 s (service.sh wd_stop removes it)
    mkdir -p "$STATE"
    LOCK_NEW=1
    if mkdir "$STATE/lock" 2>/dev/null; then echo $$ > "$STATE/lock/pid"; LOCK_NEW=0; return 0; fi
    LOCK_NEW=0
    _li=$(stat -c %i "$STATE/lock" 2>/dev/null)
    _lp=$(cat "$STATE/lock/pid" 2>/dev/null)
    if [ -n "$_lp" ]; then
        kill -0 "$_lp" 2>/dev/null && return 1
    else
        # pid not written yet (holder just created it) unless the dir is old
        _lm=$(stat -c %Y "$STATE/lock" 2>/dev/null || echo 0)
        [ $(( $(epoch_now) - _lm )) -lt 30 ] && return 1
    fi
    # the holder is gone. Only one process may take its lock over: mkdir of
    # lock/takeover is atomic. The winner checks that "lock" is still the
    # dead holder's (same directory, same pid) - another process may have
    # taken it over meanwhile and hold a fresh lock there - before it
    # replaces it. A takeover left behind by a process that died in the
    # middle is cleared after 30 s.
    if ! mkdir "$STATE/lock/takeover" 2>/dev/null; then
        _lm=$(stat -c %Y "$STATE/lock/takeover" 2>/dev/null || epoch_now)
        [ $(( $(epoch_now) - _lm )) -ge 30 ] && rmdir "$STATE/lock/takeover" 2>/dev/null
        return 1
    fi
    if [ -n "$_li" ] && [ "$(stat -c %i "$STATE/lock" 2>/dev/null)" = "$_li" ] && [ "$(cat "$STATE/lock/pid" 2>/dev/null)" = "$_lp" ]; then
        rm -rf "$STATE/lock"
        LOCK_NEW=1
        if mkdir "$STATE/lock" 2>/dev/null; then echo $$ > "$STATE/lock/pid"; LOCK_NEW=0; return 0; fi
        LOCK_NEW=0
    else
        rmdir "$STATE/lock/takeover" 2>/dev/null
    fi
    return 1
}

lock_get() {  # lock_get [seconds]
    # a counter of its own: callers count in n (wait_up ticks through here)
    _lg=${1:-20}
    while [ "$_lg" -gt 0 ]; do
        lock_try && return 0
        sleep 1; _lg=$((_lg - 1))
    done
    return 1
}

lock_release() {
    [ "$(cat "$STATE/lock/pid" 2>/dev/null)" = "$$" ] && rm -rf "$STATE/lock"
}

# ---- status file (contract for the sibling modules) ----------------------------
# /data/adb/wg-shield/state/status (r4; /data/adb/wg-shield-state/status
# before), rewritten atomically, key=value.
#
# Compatibility copy at the OLD path, only while a sibling that reads only
# the old path is installed: VPN Hotspot before 1.0-r15 (it routes hotspot
# devices through the tunnel only when it finds this file - without it they
# would be blocked) and DNSCrypt Proxy before 2.1.18-r23 (its VPN row).
# Once both are updated the old folder is removed.
_sib_code() { # <module id> -> versionCode, empty if absent or disabled
    d="${WGS_MODULES:-/data/adb/modules}/$1"
    [ -f "$d/module.prop" ] && [ ! -f "$d/disable" ] && [ ! -f "$d/remove" ] || return 0
    sed -n 's/^versionCode=//p' "$d/module.prop" 2>/dev/null | head -n 1
}
status_compat_needed() {
    c=$(_sib_code vpn-hotspot)
    [ -n "$c" ] && [ "$c" -lt 15 ] 2>/dev/null && return 0
    c=$(_sib_code dnscrypt-proxy-android)
    [ -n "$c" ] && [ "$c" -lt 48 ] 2>/dev/null && return 0
    return 1
}
status_compat() {
    [ "$LEGACY_STATE" != "$STATE" ] || return 0
    if status_compat_needed; then
        mkdir -p "$LEGACY_STATE" 2>/dev/null
        cp -f "$STATE/status" "$LEGACY_STATE/status.tmp.$$" 2>/dev/null &&
            mv -f "$LEGACY_STATE/status.tmp.$$" "$LEGACY_STATE/status"
        [ ! -e "$LEGACY_STATE/status.tmp.$$" ] || rm -f "$LEGACY_STATE/status.tmp.$$"
    elif [ -d "$LEGACY_STATE" ]; then
        rm -rf "$LEGACY_STATE"
    fi
}
status_write() {
    tmp="$STATE/status.tmp.$$"
    # printf, not echo: mksh's echo would interpret a backslash in a value
    {
        printf '%s\n' \
            "state=$ST_STATE" \
            "reason=$ST_REASON" \
            "iface=$IFACE" \
            "table=$TABLE" \
            "type=$ST_TYPE" \
            "tunnel=$ST_TUNNEL" \
            "endpoint=$ST_ENDPOINT" \
            "endpoint_host=$ST_EPHOST" \
            "ipv6=$ST_IPV6" \
            "handshake_age=$ST_HSAGE" \
            "killswitch=$S_KILLSWITCH" \
            "default_net=$ST_DEF" \
            "android_vpn=$ST_ANDVPN" \
            "pause_left=$ST_PAUSELEFT" \
            "rx=$ST_RX" \
            "tx=$ST_TX" \
            "nets=$ST_NETS" \
            "recover=$ST_RECOVER" \
            "recover_from=$ST_RECOVER_FROM" \
            "autoswitch=$S_AUTOSWITCH" \
            "notify=$S_NOTIFY" \
            "profile=$S_PROFILE" \
            "checks=$S_CHECKS" \
            "dns=$ST_DNS" \
            "dns_server=$ST_DNS_SERVER" \
            "updated=$(epoch_now)" \
            "landns=$S_LANDNS" \
            "dns_lan=$ST_DNS_LAN" \
            "ks_error=$S_KS_ERROR" \
            "gpay=$S_GPAY"
    } > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$STATE/status"
    # a write that failed: its temp file goes (no process when it did not)
    [ ! -e "$tmp" ] || rm -f "$tmp"
    status_compat
}

# ---- r4 layout migration -----------------------------------------------------
# First thing post-fs-data does. The installer only COPIED the settings into
# the new place - the old version keeps running with the old paths until the
# reboot - so the newer copy wins, then the old files go. Idempotent.
_lm_take() { # <old> <new> -> 0 if the old one was taken
    [ -e "$1" ] || return 1
    if [ ! -e "$2" ] || [ "$(stat -c %Y "$1" 2>/dev/null || echo 0)" -gt "$(stat -c %Y "$2" 2>/dev/null || echo 0)" ]; then
        # the rename replaces a file; only a folder or a link is removed
        # first. A rename that fails keeps both (the next boot tries again)
        if [ -d "$2" ] || [ -L "$2" ]; then rm -rf "$2" 2>/dev/null; fi
        mv -f "$1" "$2" 2>/dev/null && return 0
        return 1
    fi
    rm -rf "$1" 2>/dev/null
    return 1
}
layout_migrate() {
    [ -e "$LEGACY_CONF" ] || [ -e "$LEGACY_STATE" ] || [ -e "$LEGACY_LOG" ] || return 0
    mkdir -p "$DATA" "$LOGDIR" "$STATE" 2>/dev/null
    took=""
    _lm_take "$LEGACY_CONF" "$CONF" && took="$took settings"
    _lm_none=" nothing newer"
    # a rename that failed keeps the old file for the next boot (_lm_take)
    if [ -e "$LEGACY_CONF" ]; then
        _lm_none=" nothing"
        wlog WARN "settings: $LEGACY_CONF could not be moved to $CONF - kept there, the next boot tries again"
    fi
    chmod 600 "$CONF" 2>/dev/null
    rm -f "$LEGACY_CONF".tmp.* 2>/dev/null
    if [ -f "$LEGACY_LOG" ]; then   # the old log is the history: keep it first
        [ -f "$LEGACY_LOG.1" ] && mv -f "$LEGACY_LOG.1" "$LOG.1" 2>/dev/null
        [ -f "$LOG" ] && cat "$LOG" >> "$LEGACY_LOG" 2>/dev/null
        mv -f "$LEGACY_LOG" "$LOG" 2>/dev/null && took="$took log"
    fi
    [ "$LEGACY_STATE" != "$STATE" ] && rm -rf "$LEGACY_STATE" 2>/dev/null   # runtime only
    wlog INFO "files moved into one folder, $DATA. Taken from the old places:${took:-$_lm_none}"
    unset _lm_none
}

module_desc() {  # keep the manager's description line in sync with the state
    prop="$MODDIR/module.prop"
    [ -w "$prop" ] || return 0
    if [ "$ST_REASON" = suspended ]; then d="🟡 Mobile data suspended (phone call?) · $ST_TUNNEL"
    else case "$ST_STATE" in
        up) d="🟢 Protected · $ST_TUNNEL$( [ "$ST_TYPE" = amneziawg ] && echo ' (AmneziaWG)')" ;;
        handshaking) if [ "$ST_REASON" = recovering ]; then d="🟡 Recovering ($ST_RECOVER) · $ST_TUNNEL"; else d="🟡 Connecting · $ST_TUNNEL$( [ "$ST_TYPE" = amneziawg ] && echo ' (AmneziaWG)')"; fi ;;
        down) if [ "$S_KILLSWITCH" = 1 ]; then d="🔴 Tunnel down · internet blocked (kill switch)"; else d="🔴 Tunnel down · direct connection"; fi ;;
        paused) if [ "$ST_REASON" = user ]; then d="⏸️ Paused · direct connection"; else d="⏸️ Paused · another VPN is active"; fi ;;
        error) if [ "$ST_BLOCK" = 1 ]; then d="⚠️ Error: $ST_REASON · internet blocked (kill switch)"; else d="⚠️ Error: $ST_REASON · direct connection"; fi ;;
        *) d="⚪ Off · direct connection" ;;
    esac; fi
    line="description=Always-on kernel WireGuard / AmneziaWG tunnel without an app, with kill switch. Status: $d"
    grep -qxF "$line" "$prop" 2>/dev/null && return 0
    tmp="$prop.tmp.$$"
    { grep -v '^description=' "$prop"; printf '%s\n' "$line"; } > "$tmp" 2>/dev/null && mv -f "$tmp" "$prop"
    [ ! -e "$tmp" ] || rm -f "$tmp"
}
