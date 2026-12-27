#!/system/bin/sh
# WG Shield Arm64 - the single CLI (the WebUI will call only this).
# Output: key=value lines. Private keys (and AmneziaWG header protection
# keys) are never printed.

MODDIR="${WGS_MODDIR:-${0%/*}}"
[ -f "$MODDIR/sh/common.sh" ] || MODDIR=/data/adb/modules/wg-shield
. "$MODDIR/sh/common.sh"
# What only reads (the open WebUI asks every 4 s) runs in the root manager's
# busybox with its built-in programs, like the watchdog: in Android's sh even
# printf is a program of its own, the same poll takes about 6 times the CPU
case "$1" in poll|status|log)
    if [ "$ASH_STANDALONE" != 1 ] && [ -x "$BB" ] && { [ -z "$WGS_BB" ] || [ "$WGS_REEXEC" = 1 ]; }; then
        export ASH_STANDALONE=1
        exec "$BB" sh "$MODDIR/ctl.sh" "$@"
    fi ;;
esac
. "$MODDIR/sh/tunnels.sh"
. "$MODDIR/sh/net.sh"

usage() {
    printf '%s\n' \
        'Usage: ctl.sh <command>' \
        '  status              current state (key=value)' \
        '  list                imported tunnels' \
        '  import <zip|conf>   import a WireGuard / AmneziaWG export zip (or one .conf)' \
        '  up [name]           turn the tunnel on (last used one when no name)' \
        '  switch <name>       switch to another tunnel (same as up <name>)' \
        '  down                turn the tunnel off - direct connection' \
        '  remove <name>       delete an imported tunnel' \
        '  removeall           delete every imported tunnel (the tunnel turns off)' \
        '  backup              save all tunnels to /storage/emulated/0/wg-shield/wg-shield-backup.zip (replaces the old one)' \
        '  restore             import the tunnels of the backup (same name = replaced)' \
        '  backupinfo          is there a backup, how many tunnels, when' \
        '  delbackup           delete the backup' \
        '  fav add|del <name>  mark / unmark a tunnel as favorite (WebUI star)' \
        '  test <box>          speed test: BG (a country code), others or favorites' \
        '  pause <minutes>     direct connection for a while (1-1440), then back on' \
        '  resume              end a pause now' \
        '  set killswitch 0|1  1 = no internet while the tunnel is down (default)' \
        '  set ks_error 0|1    1 = with the kill switch on, no internet also while the tunnel cannot be built (error); 0 = direct then (default)' \
        '  set autoswitch 0|1  1 = when restarts do not help, try other tunnels (the same country first)' \
        '  set notify 0|1      1 = a notification when the tunnel could not be fixed (default)' \
        '  set profile battery|always  checks only with the screen on (default) / day and night' \
        '  set checks 5|30|off  ping through the tunnel every 5 s / 30 s (default) / never' \
        '  set landns 0|1      1 = while the tunnel is up, DNS to a resolver on the Wi-Fi (the router) goes to the tunnel DNS too' \
        '  set gpay 0|1        1 = Google Pay: Play services reaches the Google payment server around the tunnel (default 0)' \
        '  restart             restart the watchdog and reconnect the tunnel' \
        '  notifytest          show a test notification' \
        '  log [lines|clear]   last log lines (default 40) / empty the log' \
        '  poll                everything the WebUI shows (key=value)' \
        '  files               tunnel exports found in Download (file=size|mtime|configs|name)' \
        '  delfile <name>      delete an export from Download (it holds private keys)' \
        '  exitip              public exit address (one request to an IP service, over HTTPS only)' \
        '  diag                report for troubleshooting (no keys)' \
        '  version'
}

# (printf: an error can quote a tunnel file's text; mksh's echo would read its backslashes)
fail() { lock_release 2>/dev/null; echo "ok=0"; printf '%s\n' "error=$*"; exit 1; }

# Settings are changed only under the watchdog's lock: a tick can rewrite
# settings.conf itself (the auto-switch saves the tunnel it switched to),
# and a change made between its settings_load and settings_save would be
# lost (a "down" or "set killswitch" undone). fail() releases it.
ctl_lock() { lock_get 20 || fail "busy - try again"; }
# set_locked KEY VALUE - one setting, saved under the lock (kept held: the
# caller ticks and releases)
set_locked() {
    ctl_lock; settings_load
    # shellcheck disable=SC2034 # the S_* are saved by settings_save (sh/common.sh)
    case "$1" in
        KILLSWITCH) S_KILLSWITCH=$2 ;; AUTOSWITCH) S_AUTOSWITCH=$2 ;; NOTIFY) S_NOTIFY=$2 ;;
        PROFILE) S_PROFILE=$2 ;; CHECKS) S_CHECKS=$2 ;; LANDNS) S_LANDNS=$2 ;; KS_ERROR) S_KS_ERROR=$2 ;;
        GPAY) S_GPAY=$2 ;;
    esac
    settings_save || fail "cannot write $CONF"
}
tick_locked() { wgs_tick; lock_release; wake_watchdog; }
# drop_key_copies - with the lock held: the copies of a private key that an
# import, backup, restore or tunnel load stopped midway left (all written
# under this lock, so none is in use); a tunnel whose name holds
# ".conf.tmp." ends in .conf and stays
drop_key_copies() {
    rm -rf "$STATE"/import.* "$STATE"/setconf.* "$STATE"/bk.* "$STATE"/bkv.* "$STATE"/restore.*
    for f in "$TUNDIR"/*.conf.tmp.*; do
        case "$f" in *.conf) ;; *) rm -f "$f" ;; esac
    done
}

[ "$(id -u)" = 0 ] || fail "run as root: su -c '/system/bin/sh $MODDIR/ctl.sh $*'"
mkdir -p "$STATE" "$TUNDIR"; chmod 700 "$DATA" "$TUNDIR" 2>/dev/null


DL="${WGS_DL:-/storage/emulated/0/Download}"
[ -d "$DL" ] || DL=/sdcard/Download
MODULES="${WGS_MODULES:-/data/adb/modules}"
ADB="${WGS_ADB:-/data/adb}"

zip_list() {  # names inside a zip
    if [ -x "$BB" ]; then "$BB" unzip -l "$1" 2>/dev/null; else unzip -l "$1" 2>/dev/null; fi
}

# an export we can import: a zip with .conf files, or a .conf with [Interface]
is_export() {
    case "$1" in
        *.zip|*.ZIP) zip_list "$1" | grep -qiE '\.conf$' ;;
        *.conf|*.CONF) grep -qi '^[[:space:]]*\[interface\]' "$1" 2>/dev/null ;;
        *) return 1 ;;
    esac
}

sib_state() {  # installed / disabled / absent
    d="$MODULES/$1"
    if [ ! -d "$d" ] || [ -f "$d/remove" ]; then echo absent
    elif [ -f "$d/disable" ]; then echo disabled
    else echo on; fi
}

# LAN Cloak Arm64 (same set): read only, shown in the WebUI. It works on
# the Wi-Fi network itself, WG Shield on routing - neither touches the other.
lanc_rows() {
    echo "lancloak=$(sib_state lan-cloak)"
    _lf="$ADB/lan-cloak/state/status"
    _ls=""; _lr=""; _ld=""; _la=""; _lw=""; _lu=""
    if [ -f "$_lf" ]; then
        while IFS='=' read -r _lk _lv; do
            case "$_lk" in
                state) _ls=$_lv ;; reason) _lr=$_lv ;; dhcp) _ld=$_lv ;;
                announce) _la=$_lv ;; wifi) _lw=$_lv ;; updated) _lu=$_lv ;;
            esac
        done 2>/dev/null < "$_lf"
    fi
    # printf, not echo: the values are another module's text (mksh's echo reads backslashes)
    printf '%s\n' "lancloak_state=$_ls" "lancloak_reason=$_lr" "lancloak_dhcp=$_ld" "lancloak_announce=$_la" "lancloak_wifi=$_lw"
    case "$_lu" in
        ''|*[!0-9]*) echo "lancloak_age=" ;;
        # without leading zeros: bash and busybox ash read 010 as octal, 08 as an error (poll stopped)
        *) _lu=${_lu#"${_lu%%[!0]*}"}; echo "lancloak_age=$(( $(epoch_now) - ${_lu:-0} ))" ;;
    esac
    unset _lf _ls _lr _ld _la _lw _lu _lk _lv
}

watchdog_alive() {
    p=$(cat "$STATE/watchdog.pid" 2>/dev/null)
    [ -n "$p" ] && kill -0 "$p" 2>/dev/null && grep -q service.sh "/proc/$p/cmdline" 2>/dev/null
}

# exitip over HTTPS: Android's own curl (the root manager's busybox wget has
# no TLS), the certificate is checked (no -k)
CURL="${WGS_CURL:-/system/bin/curl}"
_https_get() { "$CURL" -s --max-time 8 "$1" 2>/dev/null; }   # <https url>
# _json_val JSON KEY - a string value, also from pretty-printed JSON ("key": "value")
_json_val() { printf '%s\n' "$1" | sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1; }
# _exit_https URL PROVIDER-KEY - asks one service; 0 with ip / e_country /
# e_city / e_isp set when it gave an address (only an address is taken: the
# answer is not ours)
_exit_https() {
    j=$(_https_get "$1") || return 1
    ip=$(_json_val "$j" ip)
    case "$ip" in ""|*[!0-9A-Fa-f:.]*) ip=""; return 1 ;; esac
    e_country=$(_json_val "$j" country); e_city=$(_json_val "$j" city); e_isp=$(_json_val "$j" "$2")
}

# poll's tunnel rows, "t=name|endpoint|address|valid|ipv6|type|fav". Parsing
# ~80 files on every poll (every 4 s while the WebUI is open) took seconds, so
# the rows are kept in $STATE/tunrows and made again only when a file in
# tunnels/ changed (name, inode, size, time) or the favorites changed.
# "rows 2": tun_names leaves out names tunnel_name_ok refuses since then; a
# cache made before lists them, so its key no longer matches once.
tun_rows() {
    _k=$({ echo "rows 2"; stat -c '%n %i %s %Y' "$TUNDIR"/*.conf 2>/dev/null; echo "favorites"; fav_names; } | cksum)
    _c="$STATE/tunrows"
    if [ "$(head -n 1 "$_c" 2>/dev/null)" != "$_k" ]; then
        _fl=$(fav_names)
        {
            echo "$_k"
            for n in $(tun_names); do
                _f=0; printf '%s\n' "$_fl" | grep -qxF -e "$n" && _f=1
                # deleted while the rows were made (remove, Clear all): no row, not
                # an "invalid file" one; the next poll builds the list again anyway
                [ -f "$(tun_file "$n")" ] || continue
                if tun_parse "$(tun_file "$n")"; then printf '%s\n' "t=$n|$T_EP|$T_ADDR|1|$T_V6|$T_TYPE|$_f"; else printf '%s\n' "t=$n|-|-|0|0|-|$_f"; fi
            done
        } > "$_c.tmp.$$" && mv -f "$_c.tmp.$$" "$_c"
        [ ! -e "$_c.tmp.$$" ] || rm -f "$_c.tmp.$$"
    fi
    tail -n +2 "$_c" 2>/dev/null
}

# route_dev MARK UID - where a socket with this mark and uid goes: the
# interface for 1.1.1.1, else for an IPv6 address (carrier IMS networks are
# IPv6 only), else "blocked"
route_dev() {
    _d=$("$IP" route get 1.1.1.1 mark "$1" uid "$2" 2>/dev/null | head -n1 | sed -n 's/.* dev \([^ ]*\).*/\1/p')
    [ -n "$_d" ] || { _d=$("$IP" -6 route get 2001:4860:4860::8888 mark "$1" uid "$2" 2>/dev/null | head -n1 | sed -n 's/.* dev \([^ ]*\).*/\1/p'); [ -n "$_d" ] && _d="$_d (IPv6)"; }
    echo "${_d:-blocked}"
}

# run one tick now under the lock (the watchdog does the same every 10 s),
# after a change that is saved already (up, resume): a lock that stays busy
# does not undo it - the watchdog applies it at its next check
tick_now() {
    lock_get 20 || { wake_watchdog; fail "busy - the change is saved, the watchdog applies it at its next check"; }
    wgs_tick
    lock_release
}

print_status() {
    if [ -f "$STATE/status" ]; then echo "ok=1"; cat "$STATE/status"; else fail "no status yet"; fi
}

# after "up": give the first handshake a few seconds - WGS_UP_WAIT ticks, and
# no longer than WGS_UP_WAIT s in all: a tick can be slow (a host-name lookup
# that gets no answer takes up to 18 s), and the WebUI waits 30 s for "up"
wait_up() {
    n=0; _wut=$(mono_cs)
    while [ "$n" -lt "${WGS_UP_WAIT:-6}" ]; do
        tick_now
        case "$(sed -n 's/^state=//p' "$STATE/status" 2>/dev/null)" in handshaking) : ;; *) break ;; esac
        [ $(( $(mono_cs) - _wut )) -lt $(( ${WGS_UP_WAIT:-6} * 100 )) ] || break
        sleep 1; n=$((n + 1))
    done
    unset _wut
    wake_watchdog
}

# poll_fast - the status while the tunnel is up and the watchdog runs on
# events ($STATE/ev_ok): a change would have been reported to it, so the WebUI
# (every 4 s) needs only the numbers that move by themselves, not a full tick.
# Prints the status file with them; 1 = anything else, tick as usual
poll_fast() {
    [ -f "$STATE/ev_ok" ] && [ ! -f "$STATE/heal" ] && [ ! -f "$STATE/dead_at" ] && [ ! -f "$STATE/rules.dirty" ] && watchdog_alive || return 1
    _ps=""; _pr=""; T_TYPE=""
    while IFS='=' read -r _k _v; do
        case "$_k" in state) _ps=$_v ;; reason) _pr=$_v ;; type) T_TYPE=$_v ;; esac
    done 2>/dev/null < "$STATE/status"
    [ "$_ps" = up ] && [ -z "$_pr" ] || return 1        # wgs0 gone: no handshake below
    _now=$(epoch_now); _ps=$(wg_handshake)
    [ "$_ps" -gt 0 ] 2>/dev/null || return 1
    _ps=$((_now - _ps)); [ "$_ps" -ge 0 ] || _ps=0
    [ "$_ps" -le "$DOWN_AFTER" ] || return 1
    wg_transfer
    while IFS= read -r _k; do
        case "$_k" in
            handshake_age=*) _k="handshake_age=$_ps" ;; rx=*) _k="rx=$ST_RX" ;; tx=*) _k="tx=$ST_TX" ;;
            updated=*) _k="updated=$_now" ;;
        esac
        printf '%s\n' "$_k"
    done < "$STATE/status"
}

cmd=$1; [ $# -gt 0 ] && shift
case "$cmd" in
    status)
        if lock_try; then wgs_tick; lock_release; fi
        print_status
        ;;
    list)
        settings_load
        c=0
        for n in $(tun_names); do
            c=$((c + 1))
            a=0; [ "$n" = "$S_ACTIVE" ] && a=1
            f=0; fav_has "$n" && f=1
            if tun_parse "$(tun_file "$n")"; then
                printf '%s\n' "tunnel=$n endpoint=$T_EP address=$T_ADDR ipv6=$T_V6 type=$T_TYPE active=$a fav=$f"
            else
                printf '%s\n' "tunnel=$n invalid=1 active=$a fav=$f error=$(printf '%s' "$T_ERR" | tr ' ' '_')"
            fi
        done
        echo "ok=1"; echo "count=$c"; echo "active=$S_ACTIVE"; echo "last=$S_LAST"
        ;;
    import)
        [ -n "$1" ] || fail "usage: import <zip|conf>"
        src=$1; case "$src" in */*) : ;; *) src="$DL/$src" ;; esac
        lock_get 20 || fail "busy - try again"
        tun_import "$src"; rc=$?
        lock_release
        [ "$rc" = 0 ] && echo "note=delete the export from shared storage - it contains private keys"
        exit "$rc"
        ;;
    up|switch)
        ctl_lock
        settings_load
        n=$1
        if [ -z "$n" ]; then
            n=$S_LAST
            [ -n "$n" ] && tun_exists "$n" || { set -- $(tun_names); [ $# -eq 1 ] && n=$1; }
            [ -n "$n" ] || fail "no tunnel given and no last used tunnel - see: ctl.sh list"
        fi
        tun_exists "$n" || fail "no such tunnel: $n"
        tun_parse "$(tun_file "$n")" || fail "tunnel $n is invalid: $T_ERR"
        if [ "$T_TYPE" = amneziawg ] && [ "$FAKE_LINK" = 0 ] && ! awg_kernel_ok; then
            fail "$n is an AmneziaWG tunnel and this kernel has no AmneziaWG (CONFIG_AMNEZIAWG) - WireGuard tunnels still work"
        fi
        S_ACTIVE=$n; S_LAST=$n; settings_save || fail "cannot write $CONF"
        rm -f "$STATE/pause_until" "$STATE/heal"
        wlog INFO "ctl: up $n"
        lock_release
        wait_up
        print_status
        ;;
    down)
        ctl_lock
        settings_load; S_ACTIVE=""; settings_save || fail "cannot write $CONF"
        rm -f "$STATE/pause_until" "$STATE/heal"
        wlog INFO "ctl: down"
        tick_locked; print_status
        ;;
    remove)
        tun_exists "$1" || fail "no such tunnel: $1"
        test_running && fail "a speed test is running - wait until it ends"
        ctl_lock
        settings_load
        if [ "$S_ACTIVE" = "$1" ]; then S_ACTIVE=""; fi
        [ "$S_LAST" = "$1" ] && S_LAST=""
        settings_save || fail "cannot write $CONF"
        # a recovery that switched away from this tunnel would go back to it
        # when nothing else helps (sh/recover.sh heal_next): it starts over
        grep -qxF -e "orig=$1" "$STATE/heal" 2>/dev/null && rm -f "$STATE/heal"
        rm -f "$(tun_file "$1")"
        drop_key_copies
        fav_has "$1" && fav_del "$1"
        wlog INFO "ctl: tunnel $1 removed"
        tick_locked; echo "removed=$1"; print_status
        ;;
    removeall)
        test_running && fail "a speed test is running - wait until it ends"
        ra_n=0
        for f in "$TUNDIR"/*.conf; do [ -f "$f" ] && ra_n=$((ra_n + 1)); done
        ctl_lock
        settings_load; S_ACTIVE=""; S_LAST=""; settings_save || fail "cannot write $CONF"
        rm -f "$STATE/pause_until" "$STATE/heal"
        for f in "$TUNDIR"/*.conf; do [ -f "$f" ] && rm -f "$f"; done
        rm -f "$FAVS"
        drop_key_copies
        ra_left=0
        for f in "$TUNDIR"/*.conf; do [ -f "$f" ] && ra_left=$((ra_left + 1)); done
        [ "$ra_left" = 0 ] || fail "$ra_left tunnel(s) could not be deleted"
        wlog INFO "ctl: all tunnels removed ($ra_n)"
        tick_locked; echo "removed=$ra_n"; print_status
        ;;
    backup)
        lock_get 20 || fail "busy - try again"
        out=$(bk_make); rc=$?
        lock_release
        [ "$rc" = 0 ] || fail "$(echo "$out" | sed -n 's/^error=//p')"
        wlog INFO "ctl: backup of $(echo "$out" | sed -n 's/^backed_up=//p') tunnels to $BKZIP"
        echo "ok=1"; echo "$out"; echo "file=$BKZIP"; echo "favorites=$(fav_names | grep -c .)"
        echo "note=the backup holds your private keys - shared storage is readable by apps with file access"
        ;;
    restore)
        lock_get 20 || fail "busy - try again"
        out=$(bk_restore); rc=$?
        lock_release
        err=$(printf '%s\n' "$out" | sed -n 's/^error=//p')
        [ -z "$err" ] || fail "$err"
        # the counts only: the output also holds a line per file (imported=<name> ..., skipped=<file> reason=...)
        wlog INFO "ctl: restore from $BKZIP - $(printf '%s\n' "$out" | sed -n 's/^imported=\([0-9][0-9]*\)$/\1/p') imported, $(printf '%s\n' "$out" | sed -n 's/^skipped=\([0-9][0-9]*\)$/\1/p') skipped"
        if [ "$rc" = 0 ]; then echo "ok=1"; else echo "ok=0"; echo "error=nothing imported (see Log)"; fi
        printf '%s\n' "$out"
        exit "$rc"
        ;;
    backupinfo)
        bk_fix
        n=$(bk_count)
        echo "ok=1"; echo "file=$BKZIP"
        if [ "$n" -gt 0 ]; then
            echo "exists=1"; echo "tunnels=$n"; echo "created=$(bk_created)"; echo "favorites=$(bk_favs)"
            echo "size=$(stat -c %s "$BKZIP" 2>/dev/null)"
        else
            echo "exists=0"
        fi
        ;;
    delbackup)
        bk_fix
        [ -f "$BKZIP" ] || fail "no backup"
        rm -f "$BKZIP" || fail "cannot delete $BKZIP"
        rm -rf "$BACKUP_ROOT/backup"
        rmdir "$BACKUP_ROOT" 2>/dev/null
        wlog INFO "ctl: backup deleted"
        echo "ok=1"; echo "deleted=1"
        ;;
    fav)
        case "$1" in add|del) : ;; *) fail "usage: fav add|del <name>" ;; esac
        tunnel_name_ok "$2" || fail "not a valid tunnel name: $2"
        # under the lock: a restore (also under it) rewrites the favorites too
        ctl_lock
        if [ "$1" = add ]; then
            tun_exists "$2" || fail "no such tunnel: $2"
            fav_has "$2" || fav_add "$2" || fail "cannot write $FAVS"
            f=1
        else
            ! fav_has "$2" || fav_del "$2" || fail "cannot write $FAVS"
            f=0
        fi
        lock_release
        echo "ok=1"; echo "tunnel=$2"; echo "fav=$f"
        ;;
    test)
        case "$1" in
            [A-Z][A-Z]|others|favorites) : ;;
            *) fail "usage: test <country code like BG | others | favorites>" ;;
        esac
        test_lock_get || fail "a speed test is already running"
        wake_watchdog       # it looks after the test's leftovers should this be killed
        trap 'test_cleanup; test_lock_release' EXIT
        trap 'exit 1' INT TERM HUP
        test_run "$1"; rc=$?
        exit "$rc"
        ;;
    pause)
        case "$1" in ""|*[!0-9]*) fail "usage: pause <minutes 1-1440>" ;; esac
        # without leading zeros: bash and busybox ash read 010 as octal, 08 as an error
        m=${1#"${1%%[!0]*}"}; m=${m:-0}
        [ "$m" -ge 1 ] && [ "$m" -le 1440 ] || fail "minutes must be 1-1440"
        # under the lock, as every change: "busy" then means nothing changed
        ctl_lock
        settings_load; [ -n "$S_ACTIVE" ] || fail "tunnel is off - nothing to pause"
        echo $(( $(mono_now) + m * 60 )) > "$STATE/pause_until"
        wlog INFO "ctl: pause $m min"
        tick_locked; print_status
        ;;
    resume)
        ctl_lock
        rm -f "$STATE/pause_until" "$STATE/heal"
        wlog INFO "ctl: resume"
        lock_release
        wait_up; print_status
        ;;
    set)
        case "$1" in
            killswitch|KILLSWITCH)
                case "$2" in 0|1) : ;; *) fail "usage: set killswitch 0|1" ;; esac
                set_locked KILLSWITCH "$2"
                wlog INFO "ctl: kill switch $2"
                tick_locked; print_status ;;
            autoswitch|AUTOSWITCH)
                case "$2" in 0|1) : ;; *) fail "usage: set autoswitch 0|1" ;; esac
                set_locked AUTOSWITCH "$2"
                wlog INFO "ctl: auto-switch $2"
                tick_locked; print_status ;;
            profile|PROFILE)
                case "$2" in battery|always) : ;; *) fail "usage: set profile battery|always" ;; esac
                set_locked PROFILE "$2"
                wlog INFO "ctl: profile $2"
                tick_locked; print_status ;;
            checks|CHECKS)
                case "$2" in 5|30|off) : ;; *) fail "usage: set checks 5|30|off" ;; esac
                set_locked CHECKS "$2"
                if [ "$2" = off ]; then wlog INFO "ctl: checks off - only the handshake rule (180 s)"
                else wlog INFO "ctl: checks every $2 s"; fi
                rm -f "$STATE/live_probe_at"    # a new interval starts with a check
                # off: an old "no answer" must not start a recovery now
                [ "$2" = off ] && rm -f "$STATE/dead_at" "$STATE/alive_at"
                tick_locked; print_status ;;
            notify|NOTIFY)
                case "$2" in 0|1) : ;; *) fail "usage: set notify 0|1" ;; esac
                set_locked NOTIFY "$2"
                wlog INFO "ctl: notifications $2"
                tick_locked; print_status ;;
            ks_error|KS_ERROR)
                case "$2" in 0|1) : ;; *) fail "usage: set ks_error 0|1" ;; esac
                set_locked KS_ERROR "$2"
                wlog INFO "ctl: kill switch on error $2"
                tick_locked; print_status ;;
            landns|LANDNS)
                case "$2" in 0|1) : ;; *) fail "usage: set landns 0|1" ;; esac
                set_locked LANDNS "$2"
                wlog INFO "ctl: LAN DNS through the tunnel $2"
                tick_locked; print_status ;;
            gpay|GPAY)
                case "$2" in 0|1) : ;; *) fail "usage: set gpay 0|1" ;; esac
                set_locked GPAY "$2"
                wlog INFO "ctl: Google Pay around the tunnel $2"
                tick_locked; print_status ;;
            *) fail "unknown setting: $1" ;;
        esac
        ;;
    restart)
        # 1. stop the watchdog (its TERM trap also stops its ip monitor)
        p=$(cat "$STATE/watchdog.pid" 2>/dev/null)
        if watchdog_alive; then
            kill "$p" 2>/dev/null
            n=0; while kill -0 "$p" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
            kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null
        fi
        m=$(cat "$STATE/monitor.pid" 2>/dev/null)
        [ -n "$m" ] && grep -q monitor "/proc/$m/cmdline" 2>/dev/null && kill "$m" 2>/dev/null
        rm -f "$STATE/watchdog.pid" "$STATE/monitor.pid" "$STATE/events"
        # 2. a fresh tunnel interface (new port, new handshake) and a fresh
        #    recovery; the kill switch holds meanwhile (table 51820's
        #    unreachable route), a pause or "off" is kept
        #    A lock that stays busy: nothing is rebuilt, but the watchdog is
        #    started again all the same (it is stopped already) - without it
        #    nothing would look after the tunnel until the next boot
        rs_busy=0
        if lock_get 20; then
            wlog INFO "ctl: restart"
            "$IP" link del "$IFACE" 2>/dev/null
            rm -f "$STATE/loaded" "$STATE/heal" "$STATE/rules.key" "$STATE/resolved_at" \
                  "$STATE/dead_at" "$STATE/live_probe_at" "$STATE/alive_at" "$STATE/live_paused" \
                  "$STATE/suspended" "$STATE/resumed_at"
            lock_release
        else
            rs_busy=1
            wlog WARN "ctl: restart - the lock stayed busy for 20 s: the tunnel is not rebuilt, the watchdog is started again"
        fi
        # 3. a new watchdog, in its own session: it keeps running after the
        #    WebUI / terminal that started it is gone
        if command -v setsid >/dev/null 2>&1; then SS=setsid; elif [ -x "$BB" ]; then SS="$BB setsid"; else SS=""; fi
        #    In the shell the root manager uses at boot (busybox, built-in
        #    programs): in Android's sh every pass costs several times the CPU
        if [ -n "$WGS_SH" ]; then WD_SH=$WGS_SH; elif [ -x "$BB" ]; then WD_SH="$BB sh"; export ASH_STANDALONE=1; else WD_SH=/system/bin/sh; fi
        # shellcheck disable=SC2086 # WD_SH: a program and its applet name
        $SS $WD_SH "$MODDIR/service.sh" </dev/null >/dev/null 2>&1 &
        n=0; while ! watchdog_alive && [ "$n" -lt 30 ]; do sleep 0.1 2>/dev/null || sleep 1; n=$((n + 1)); done
        watchdog_alive || fail "the watchdog did not start - reboot the phone"
        [ "$rs_busy" = 0 ] || fail "busy - the watchdog runs again, the tunnel was not rebuilt - try again"
        settings_load
        [ -n "$S_ACTIVE" ] && [ ! -f "$STATE/pause_until" ] && wait_up
        echo "restarted=1"
        print_status
        ;;
    poll)
        if p_st=$(poll_fast); then settings_load; echo "ok=1"; printf '%s\n' "$p_st"
        else
            if lock_try; then wgs_tick; lock_release; fi
            settings_load
            echo "ok=1"
            cat "$STATE/status" 2>/dev/null
        fi
        # events: the watchdog waits for changes; no: it checks every 10 s
        if [ -f "$STATE/ev_ok" ]; then echo "watch=events"; else echo "watch=timer"; fi
        echo "active=$S_ACTIVE"
        echo "last=$S_LAST"
        echo "version=$(sed -n 's/^version=//p' "$MODDIR/module.prop")"
        if watchdog_alive; then echo "watchdog=running"; else echo "watchdog=stopped"; fi
        t=$(cat "$STATE/tick" 2>/dev/null); [ -n "$t" ] && echo "tick_age=$(( $(epoch_now) - t ))"
        tun_rows
        # the backup zip's time and size: the WebUI reloads its Backup card when they change
        printf '%s\n' "backup_sig=$(stat -c '%Y %s' "$BKZIP" 2>/dev/null)"
        echo "awg_kernel=$(awg_kernel_ver)"
        echo "dnscrypt=$(sib_state dnscrypt-proxy-android)"
        # DNSCrypt Proxy r22+ keeps everything in /data/adb/dnscrypt-proxy/, older versions at the top of /data/adb
        h="$ADB/dnscrypt-proxy/state/health"; [ -f "$h" ] || h="$ADB/dnscrypt-proxy-state/health"
        # the other modules' values with printf (mksh's echo reads backslashes)
        printf '%s\n' "dnscrypt_state=$(sed -n 's/^state=//p' "$h" 2>/dev/null | head -n1)"
        printf '%s\n' "dnscrypt_ipmode=$(sed -n 's/^IP_MODE=//p' "$(dnsc_conf)" 2>/dev/null | tail -n1)"
        echo "ipset=$(sib_state ipset_arm64)"
        echo "vhs=$(sib_state vpn-hotspot)"
        # VPN Hotspot r15+ keeps its status in /data/adb/vpn-hotspot/state/
        vs="$ADB/vpn-hotspot/state/status"; [ -f "$vs" ] || vs="$ADB/vpn-hotspot-state/status"
        printf '%s\n' "vhs_state=$(sed -n 's/^state=//p' "$vs" 2>/dev/null | head -n1)"
        printf '%s\n' "vhs_code=$(sed -n 's/^versionCode=//p' "$MODULES/vpn-hotspot/module.prop" 2>/dev/null | head -n1)"
        printf '%s\n' "vhs_source=$(sed -n 's/^vpn_source=//p' "$vs" 2>/dev/null | head -n1)"
        lanc_rows
        test_rows
        if test_running; then echo "test_run=$(cat "$TEST_PROG" 2>/dev/null)"; fi
        ;;
    notifytest)
        settings_load; S_NOTIFY=1
        if notify "Test notification - this is how WG Shield tells you when a tunnel could not be fixed."; then echo "ok=1"; else fail "the notification could not be posted (see Log)"; fi
        ;;
    files)
        echo "ok=1"
        echo "dir=$DL"
        for f in "$DL"/*.zip "$DL"/*.ZIP "$DL"/*.conf "$DL"/*.CONF; do
            [ -f "$f" ] || continue
            # a line break in the name would add lines of its own to this
            # key=value output (another app can put such a file there)
            case "$f" in *"
"*) continue ;; esac
            is_export "$f" || continue
            set -- $(stat -c '%s %Y' "$f" 2>/dev/null)
            n=0; case "$f" in *.zip|*.ZIP) n=$(zip_list "$f" | grep -ciE '\.conf$') ;; *) n=1 ;; esac
            # the name last: it may contain "|" (not echo: mksh's echo reads a backslash in it)
            printf '%s\n' "$2|file=$1|$2|$n|${f##*/}"
        done | sort -rn | cut -d'|' -f2-
        ;;
    delfile)
        case "$1" in ""|*/*|.*) fail "usage: delfile <file name in Download>" ;; esac
        f="$DL/$1"
        [ -f "$f" ] || fail "not found: $1"
        is_export "$f" || fail "not a tunnel export: $1"
        rm -f "$f" || fail "cannot delete $1"
        wlog INFO "ctl: export $1 deleted from Download"
        echo "ok=1"; printf '%s\n' "deleted=$1"
        ;;
    exitip)
        via=""; [ "$(sed -n 's/^state=//p' "$STATE/status" 2>/dev/null)" = up ] && via=$IFACE
        # HTTPS only, certificate checked: ipinfo.io (ip, country, city, org),
        # then ipwho.is (isp), then ifconfig.co (asn_org). Never plain HTTP:
        # anyone on the way could read and change the answer (and busybox
        # wget checks no certificate). proto= stays, always https (via= is
        # taken: the tunnel's interface).
        # The answer's values are printed with printf, not echo: mksh's echo
        # would read a backslash in them ("\n" = a line of its own)
        ip=""; proto=https
        [ -x "$CURL" ] || fail "no curl for HTTPS ($CURL)"
        _exit_https https://ipinfo.io/json org || _exit_https https://ipwho.is/ isp ||
            _exit_https https://ifconfig.co/json asn_org ||
            fail "no answer from ipinfo.io, ipwho.is or ifconfig.co"
        printf '%s\n' "ip=$ip" "country=$e_country" "city=$e_city" "isp=$e_isp"
        echo "via=$via"; echo "proto=$proto"; echo "ok=1"
        ;;
    diag)
        if lock_try; then wgs_tick; lock_release; fi
        echo "== WG Shield report $(date '+%Y-%m-%d %H:%M:%S')"
        sed -n 's/^version=/version /p' "$MODDIR/module.prop"
        echo "kernel $(uname -r)"; echo "wg $("$WG" --version 2>/dev/null | awk '{ print $2; exit }')"
        echo "awg $("$AWG" --version 2>/dev/null | awk '{ print $2; exit }')"
        if awg_kernel_ok; then echo "amneziawg kernel $(awg_kernel_ver)"; else echo "amneziawg kernel: no"; fi
        if watchdog_alive; then echo "watchdog running"; else echo "watchdog STOPPED"; fi
        echo; echo "== status"; cat "$STATE/status" 2>/dev/null
        echo; echo "== settings"; grep -v '^#' "$CONF" 2>/dev/null
        [ -f "$STATE/heal" ] && { echo; echo "== recovery"; cat "$STATE/heal"; }
        echo; echo "== favorites"; fav_names
        echo; echo "== backup"; if [ "$(bk_count)" -gt 0 ]; then echo "$BKZIP: $(bk_count) tunnels, created $(bk_created)"; else echo "none ($BKZIP)"; fi
        echo; echo "== speed test (address|handshake ms|ping ms|result|epoch|tunnels)"; cat "$TEST_FILE" 2>/dev/null
        echo; echo "== tunnels"; for n in $(tun_names); do if tun_parse "$(tun_file "$n")"; then printf '%s\n' "$n $T_EP $T_ADDR $T_TYPE"; else printf '%s\n' "$n INVALID: $T_ERR"; fi; done
        k=$(iface_kind)
        if [ "$k" = amneziawg ]; then
            echo; echo "== awg (keys hidden)"; "$AWG" show "$IFACE" 2>&1 | grep -viE 'private key|preshared|protection key'
        else
            echo; echo "== wg (keys hidden)"; "$WG" show "$IFACE" 2>&1 | grep -viE 'private key|preshared'
        fi
        echo; echo "== our rules"; "$IP" rule 2>/dev/null | grep -E '^50[0-9][0-9]:'; "$IP" -6 rule 2>/dev/null | grep -E '^50[0-9][0-9]:' | sed 's/^/v6 /'
        echo; echo "== table $TABLE"; "$IP" route show table "$TABLE" 2>/dev/null
        echo; echo "== DNS (nat OUTPUT port 53 and our chains)"; _nat_dump "$IPTS" "$IPT" | grep -E 'wgs_dns|--dport 53'
        [ -f "$STATE/dns6.want" ] && _nat_dump "$IPTS6" "$IPT6" | grep -E 'wgs_dns|--dport 53' | sed 's/^/v6 /'
        echo; echo "== rules wanted ($(grep -c . "$STATE/rules.want" 2>/dev/null))"; sed 's/ rule add pref / /' "$STATE/rules.want" 2>/dev/null
        echo "key $(cat "$STATE/rules.key" 2>/dev/null)"
        echo "kept on their own network (uids): $(cat "$STATE/exempt_uids" 2>/dev/null || echo "$NETSTACK_UID (package manager not asked yet)")"
        echo; echo "== networks (netId interface class table)"; tail -n +3 "$STATE/nets" 2>/dev/null
        if mon_pid=$(cat "$STATE/monitor.pid" 2>/dev/null) && [ -n "$mon_pid" ] && kill -0 "$mon_pid" 2>/dev/null; then
            echo "network change watch: running (pid $mon_pid)"; else echo "network change watch: not running"; fi
        echo; echo "== netd default / VPN rules"; "$IP" rule 2>/dev/null | grep -E '^(13000|31000):'
        echo; echo "== route checks (1.1.1.1)"; "$IP" route get 1.1.1.1 2>&1 | head -n1
        # a socket bound to each network (its explicit mark), from an app and
        # from Android's own network check (NetworkStack, uid 1073)
        detect_net
        _oifs=$IFS; IFS='
'
        for l in $NETS_ALL; do
            IFS=' '; set -- $l; IFS='
'
            mk=$(printf '0x%x' $(( 0x10000 | $2 | ($3 << 18) )))
            ra=$(route_dev "$mk" 10000); rn=$(route_dev "$mk" "$NETSTACK_UID")
            # a carrier network without any route (e.g. an emergency / IMS one
            # that is not in use) is not blocked by us: nothing can go there
            if [ "$3" -ge 2 ]; then
                [ "$ra" = blocked ] && ra="no route (carrier network, not used now)"
                [ "$rn" = blocked ] && rn="no route"
            fi
            echo "bound to $4 (netId $2): app -> $ra, android check -> $rn"
        done
        IFS=$_oifs
        echo; echo "== siblings"; for m in dnscrypt-proxy-android ipset_arm64 vpn-hotspot lan-cloak; do echo "$m $(sib_state "$m")"; done
        echo; echo "== log (last 40)"; tail -n 40 "$LOG" 2>/dev/null
        ;;
    log)
        if [ "$1" = clear ]; then
            : > "$LOG" 2>/dev/null || fail "cannot write $LOG"
            rm -f "$LOG.1"; wlog INFO "log cleared"; echo "ok=1"; exit 0
        fi
        n=${1:-40}; case "$n" in *[!0-9]*) n=40 ;; esac
        tail -n "$n" "$LOG" 2>/dev/null
        ;;
    version)
        echo "ok=1"
        sed -n 's/^version=/version=/p; s/^versionCode=/versionCode=/p' "$MODDIR/module.prop"
        echo "wg=$("$WG" --version 2>/dev/null | awk '{ print $2; exit }')"
        echo "awg=$("$AWG" --version 2>/dev/null | awk '{ print $2; exit }')"
        echo "awg_kernel=$(awg_kernel_ver)"
        ;;
    ""|help|-h|--help) usage ;;
    *) usage; exit 1 ;;
esac
