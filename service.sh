#!/system/bin/sh
# WG Shield Arm64 - watchdog: keeps the tunnel, its routing rules and its DNS
# in the wanted state, follows network changes, starts the self-healing.
#
# It sleeps until something happens. A full pass (wgs_tick, sh/net.sh) starts
# more than a hundred small programs; up to 2.10.2 it ran every 10 s and
# nearly always found that nothing had changed. Now the kernel and Android
# say when something changed. All of them write a line into one FIFO, and the
# loop waits in a single "read" on it (a shell builtin, no program runs):
#   ip monitor     netd's rules: default network (31000), networks (16000),
#                  Android VPN (13000) -> pass at once; our own rules, wgs0 or
#                  table 51820 changed -> compared with what we set up
#   inotifyd       settings.conf, the active tunnel's file, DNSCrypt Proxy's
#                  settings and pause, and the lock file every iptables
#                  command opens (our DNS redirect may have been changed)
#   resetprop -w   screen on / off; the radio type (a phone call on the other
#                  SIM suspends mobile data)
#   ctl.sh         "wake" after a command changed something
#   our own ping   the check through the tunnel runs beside the loop, so a
#                  network change never waits for it
# Timers only for what has no event: WireGuard's 180 s handshake limit (looked
# at when it could run out), the ping (CHECKS, as set), the end of a pause, a
# network Android is still checking, a tunnel that is not up yet, and one
# full pass every FULL s to be safe.
# A source that does not work on this phone: the pass every 10 s, as before.
MODDIR=${0%/*}
. "$MODDIR/sh/common.sh"
. "$MODDIR/sh/tunnels.sh"
. "$MODDIR/sh/net.sh"

mkdir -p "$STATE"
old=$(cat "$STATE/watchdog.pid" 2>/dev/null)
if [ -n "$old" ] && [ "$old" != $$ ] && is_watchdog "$old"; then
    exit 0
fi
echo $$ > "$STATE/watchdog.pid"
QUIET_ON_SHUTDOWN=1
wlog INFO "watchdog started (pid $$)"

TICK=${WGS_TICK:-$TICK}         # s: the quick pace (not up yet, a source missing)
FULL=${WGS_FULL:-900}           # s: a full pass although nothing was reported
FAST=${WGS_FAST:-30}            # passes 2 s apart after the start, until the tunnel is up
NEVER=2000000000                # mksh counts in 32 bits
XTLOCK="${WGS_XTLOCK:-/system/etc/xtables.lock}"

set_now() { read -r NOW _ < /proc/uptime; NOW=${NOW%%.*}; }
at_most() { eval "[ \"\$$1\" -le \"$2\" ] || $1=$2"; }      # bring a deadline forward
alive() { [ -n "$1" ] && kill -0 "$1" 2>/dev/null; }

# ---- event sources ---------------------------------------------------------------
FEEDS="$STATE/watchdog.feeds"   # pids of the helpers below, for the next watchdog
FIFO_OK=0
MON_N=0; INO_N=0
MON_PID=""; INO_PID=""          # subshells that run ip monitor / inotifyd and report their end
SCR_PID=""; RAD_PID=""          # the same for resetprop; "-": does not work here
FEED_TRIES=0; FEED_AT=0; FEED_NEW=0
SCR=""                          # on | off, empty = no screen events (asked instead)
RADIO_EV=0                      # 1 = radio events work

# helpers left by a watchdog that was killed, not stopped
feeds_clean() {
    for p in $(sed 's/.* //' "$FEEDS" 2>/dev/null); do
        [ "$p" != $$ ] && { is_watchdog "$p" || is_helper "$p"; } && kill "$p" 2>/dev/null
    done
    rm -f "$FEEDS" "$STATE/monitor.pid" "$STATE/ev_ok"
}
# feeds_forget TAG - before a new helper of this kind starts: the list holds
# only what runs now
feeds_forget() {
    [ -f "$FEEDS" ] || return 0
    _fl=""
    while read -r _ft _fp; do [ "$_ft" = "$1" ] || _fl="$_fl$_ft $_fp
"; done < "$FEEDS"
    printf '%s' "$_fl" > "$FEEDS"
}
feeds_stop() {
    stop_child "$!"             # started just now, its pid not noted yet
    for p in "$MON_PID" "$INO_PID" "$SCR_PID" "$RAD_PID" "$PROBE_PID"; do [ "${p:--}" = - ] || stop_child "$p"; done
    feeds_clean
}
# feed TAG COMMAND... - runs COMMAND with its output into the FIFO, in a
# subshell that writes "EXIT TAG NUMBER" when it ends. Sets FEED_PID, FEED_N.
FEED_N=0
feed() {
    FEED_N=$((FEED_N + 1))
    feeds_forget "$1"
    (
        # stopped just while the program starts (_c not known yet): noted in _q
        _c=""; _q=""
        trap '_q=1; [ -z "$_c" ] || { kill "$_c" 2>/dev/null; exit 0; }' TERM INT
        trap - EXIT
        _tag=$1; shift
        "$@" >&3 2>/dev/null </dev/null &
        _c=$!
        [ -z "$_q" ] || { kill "$_c" 2>/dev/null; exit 0; }
        echo "$_tag $_c" >> "$FEEDS"
        [ "$_tag" = monitor ] && echo "$_c" > "$STATE/monitor.pid"
        wait "$_c"
        echo "EXIT $_tag $FEED_N #E" >&3
    ) &
    FEED_PID=$!
    echo "$1 $FEED_PID" >> "$FEEDS"
}
# prop_feed TAG PROPERTY - "TAG <value>" at every change of an Android property
prop_feed() {
    feeds_forget "$1"
    (
        _c=""; _q=""; _same=0
        trap '_q=1; [ -z "$_c" ] || { kill "$_c" 2>/dev/null; exit 0; }' TERM INT
        trap - EXIT
        _v=$("$GETPROP" "$2" 2>/dev/null)
        while [ "$_same" -lt 5 ] && [ -z "$_q" ]; do
            "$RESETPROP" -w "$2" ${_v:+"$_v"} >/dev/null 2>&1 </dev/null 3>&- &
            _c=$!
            [ -z "$_q" ] || { kill "$_c" 2>/dev/null; exit 0; }
            wait "$_c"
            _c=""
            _o=$_v; _v=$("$GETPROP" "$2" 2>/dev/null)
            # the same value again: changed twice in a moment, or a resetprop
            # without -w that returns at once - then give up after five
            if [ "$_v" = "$_o" ]; then _same=$((_same + 1)); sleep 1; else _same=0; fi
            echo "$1 $_v #$1" >&3
        done
        echo "EXIT $1 #E" >&3
    ) &
    FEED_PID=$!
    echo "$1 $FEED_PID" >> "$FEEDS"
}

# props_start - at boot the screen property is still empty (it comes with the
# first change of the screen), so this is asked again: at every pass, and with
# the first 100 checks that are due
SCR_TRIES=100
props_start() {
    [ "$FIFO_OK" = 1 ] && [ -x "$RESETPROP" ] || return
    if [ -z "$RAD_PID" ]; then prop_feed radio gsm.network.type; RAD_PID=$FEED_PID; RADIO_EV=1; fi
    [ -z "$SCR_PID" ] && [ "$SCR_TRIES" -gt 0 ] || return
    SCR_TRIES=$((SCR_TRIES - 1))
    _v=$("$GETPROP" debug.tracing.screen_state 2>/dev/null)
    [ -n "$_v" ] || return
    prop_feed screen debug.tracing.screen_state; SCR_PID=$FEED_PID; screen_set "$_v"
}

mon_start() {
    rm -f "$STATE/monitor.pid"
    feed monitor "$IP" monitor link route rule
    MON_PID=$FEED_PID; MON_N=$FEED_N
    _w=0
    while [ ! -s "$STATE/monitor.pid" ] && [ "$_w" -lt 10 ]; do sleep 0.1 2>/dev/null || sleep 1; _w=$((_w + 1)); done
    sleep 0.1 2>/dev/null
    alive "$(cat "$STATE/monitor.pid" 2>/dev/null)"
}

INO_BIN=""
if [ -n "$WGS_INOTIFYD" ]; then INO_BIN=$WGS_INOTIFYD
elif [ -x "$BB" ] && "$BB" --list 2>/dev/null | grep -qx inotifyd; then INO_BIN="$BB inotifyd"
elif [ -x /system/bin/inotifyd ]; then INO_BIN=/system/bin/inotifyd; fi
[ -f "$XTLOCK" ] || XTLOCK=""
LOCK_OK=0       # 1 = the iptables lock file is known to report
ino_start() {
    set -- "$DATA:wy" "$TUNDIR:wyd"
    [ -d "$DNSC_ADB/dnscrypt-proxy" ] && set -- "$@" "$DNSC_ADB/dnscrypt-proxy:wy"
    [ -d "$DNSC_ADB/dnscrypt-proxy/state" ] && set -- "$@" "$DNSC_ADB/dnscrypt-proxy/state:wyd"
    [ -n "$XTLOCK" ] && set -- "$@" "$XTLOCK:0w"
    # shellcheck disable=SC2086 # INO_BIN: a program and its applet name
    feed inotify $INO_BIN - "$@"
    INO_PID=$FEED_PID; INO_N=$FEED_N
    sleep 0.3 2>/dev/null || sleep 1
    LOCK_OK=0
    # does the lock file report? A question that changes nothing
    [ -n "$XTLOCK" ] && "$IPT" -w -t nat -C OUTPUT -j WGS_NONE >/dev/null 2>&1
}

# a helper is gone: its "EXIT" line said so (the number: not one that was
# replaced already), or its process is no longer there (the line got lost)
mon_gone() { [ -n "$MON_PID" ] || return 0; MON_PID=""; TICK_AT=0; wlog WARN "network change watch stopped - starting it again"; }
ino_gone() { [ -n "$INO_PID" ] || return 0; INO_PID=""; TICK_AT=0; }
feeds_alive() {
    [ -z "$MON_PID" ] || alive "$MON_PID" || mon_gone
    [ -z "$INO_PID" ] || alive "$INO_PID" || ino_gone
    [ "${SCR_PID:--}" = - ] || alive "$SCR_PID" || { SCR=""; SCR_PID=-; PINGED=0; live_next; }
    [ "${RAD_PID:--}" = - ] || alive "$RAD_PID" || { RADIO_EV=0; RAD_PID=-; }
}
# (re)start what is not running (feeds_alive, on_event cleared the pid): three times,
# then again after FULL s. EV_OK=0: a source is missing, keep the old pace
EV_OK=0
feeds_check() {
    if [ "$FIFO_OK" = 1 ] && { [ -z "$MON_PID" ] || { [ -z "$INO_PID" ] && [ -n "$INO_BIN" ]; }; }; then
        [ $((NOW - FEED_AT)) -ge "$FULL" ] && FEED_TRIES=0
        if [ "$FEED_TRIES" -lt 3 ]; then
            FEED_TRIES=$((FEED_TRIES + 1)); FEED_AT=$NOW; FEED_NEW=1
            if [ -z "$MON_PID" ]; then
                if mon_start; then wlog INFO "watching network changes (ip monitor, pid $(cat "$STATE/monitor.pid" 2>/dev/null))"
                elif [ "$FEED_TRIES" = 3 ]; then wlog WARN "cannot watch network changes - checking every $TICK s only"; fi
            fi
            [ -n "$INO_PID" ] || [ -z "$INO_BIN" ] || ino_start
            set_now
        fi
    fi
    EV_OK=0
    [ -n "$MON_PID" ] && [ -n "$INO_PID" ] && EV_OK=1
    if [ "$EV_OK" = 1 ]; then [ -f "$STATE/ev_ok" ] || : > "$STATE/ev_ok"
    elif [ -f "$STATE/ev_ok" ]; then rm -f "$STATE/ev_ok"; fi
}

# ---- what a line means -------------------------------------------------------------
# a network netd just created goes through the tunnel at once (fast_capture
# in sh/net.sh), not only at the next pass - no lock: it only adds rules
capture_new() {
    case "$1" in 16000:*) fast_capture "$1" ;; esac
}
# our rules, wgs0 or table 51820 changed (often by ourselves): compare soon.
# Each comparison doubles the wait before the next one (up to 10 s), 30 quiet
# seconds reset it - someone who fights over the rules cannot keep us busy
look_rules() {
    [ $((NOW - R_EV)) -ge 30 ] && R_GAP=0
    R_EV=$NOW
    _x=$((R_LAST + R_GAP)); [ "$_x" -ge "$NOW" ] || _x=$NOW
    at_most R_AT "$_x"
}
# someone used iptables (often only a question): the same for the DNS redirect
look_nat() {
    nat_matters || return 0
    [ $((NOW - N_EV)) -ge 30 ] && N_GAP=1
    N_EV=$NOW
    _x=$((N_LAST + N_GAP)); [ "$_x" -ge "$NOW" ] || _x=$NOW
    at_most N_AT "$_x"
}
# busybox "read" drops what it had when its time runs out in the middle of a
# line (measured on the phone): a line can lack its beginning, seldom all of
# it. So every line is known by its END (#screen, #E, a file name), pieces of a
# rule's number count too, and an empty line means "something": look at all
NETEV=0
on_event() {
    case "$1" in
        "") TICK_AT=0; PINGED=0; [ -z "$SCR" ] || screen_set "" ;;
        wake|ake|ke|e) TICK_AT=0; PINGED=0 ;;
        *"#probe") : ;;                                   # the result is in live.res
        *[!0-9]"1 #screen") screen_set 1 ;;
        *[!0-9]"2 #screen") screen_set 2 ;;
        *"#screen") [ -z "$SCR" ] || screen_set "" ;;     # another value, or cut: ask
        *"#radio") radio_changed ;;
        "EXIT monitor $MON_N #E") mon_gone ;;
        "EXIT inotify $INO_N #E") ino_gone ;;
        *"#E") : ;;                                       # feeds_alive sees it
        13000:*|16000:*|31000:*|"Deleted 13000:"*|"Deleted 16000:"*|"Deleted 31000:"*)
            NETEV=1; capture_new "$1" ;;
        50[0-9][0-9]:*from*|"Deleted 50"[0-9][0-9]:*from*) look_rules ;;
        3000:*|6000:*|1000:*|0*:*) NETEV=1 ;;             # cut
        20:*|21:*|22:*) look_rules ;;
        [0-9]*:*from*|"Deleted "[0-9]*:*from*) : ;;       # other rules
        *" $IFACE: "*|*" $IFACE@"*|*"dev $IFACE "*|*"table $TABLE"*) look_rules ;;
        *paused_until|*failsafe_fired) nat_matters && { N_GAP=1; at_most N_AT $((NOW + 1)); } ;;
        *xtables.lock*|*s.lock) LOCK_OK=1; look_nat ;;
        *"	$S_ACTIVE.conf") [ -z "$S_ACTIVE" ] || TICK_AT=0 ;;
        *s.conf) TICK_AT=0 ;;                             # settings.conf
        *lookup*) NETEV=1 ;;                              # the end of some rule
    esac
}
# wait_event SECONDS - until a line comes or the time is over. After a line
# whatever follows within 0.2 s is taken too: netd changes many rules in a row
wait_event() {
    _t0=$NOW
    if [ "$FIFO_OK" = 0 ]; then sleep "$1"; set_now; return; fi
    _l=""; _r=1
    # (mksh: the end of a helper interrupts "read", with a message)
    read -r -t "$1" _l <&3 2>/dev/null && _r=0
    set_now
    if [ "$_r" != 0 ] && [ -z "$_l" ]; then
        # a read that comes back at once without a line must not become a busy loop
        [ "$NOW" -gt "$_t0" ] || sleep 1
        return
    fi
    on_event "$_l"
    case "$_l" in *"#probe"|wake|*"#screen") return ;; esac
    _i=0
    while [ "$_i" -lt 50 ] && read -r -t 0.2 _l <&3 2>/dev/null; do on_event "$_l"; _i=$((_i + 1)); done
    set_now
}

# ---- screen and radio ----------------------------------------------------------------
screen_set() {
    _was=$SCR
    case "$1" in 1) SCR=off ;; 2) SCR=on ;; *) SCR=""; if screen_on; then SCR=on; else SCR=off; fi ;; esac
    [ "$SCR" = "$_was" ] && return
    [ "$SCR" = on ] && { PINGED=0; [ "$S_GPAY" = 1 ] && at_most TICK_AT $((TICKED + GPAY_EVERY)); }
    live_next      # on: check now; off: the Battery profile pauses the checks
}
# the type of the mobile radio changed: maybe a call on the other SIM took the
# data away. Look now and once more after 5 s; suspended already: is it back?
radio_changed() {
    if [ -f "$STATE/suspended" ]; then PING_AT=0; return; fi
    case "$DEF" in ""|wlan*) return ;; esac
    [ "$ST_STATE" = up ] && [ "$S_CHECKS" != off ] && [ -f "$STATE/susp_known" ] || return
    [ "$S_PROFILE" = always ] || screen_on || return
    SUSP_AT=$NOW; SUSP_LOOKS=2
}

# ---- the check through the tunnel, beside the loop -------------------------------------
# live_due / live_probe / live_result: sh/recover.sh
RES="$STATE/live.res"
PROBE_ID=0; PROBE_PID=""
LIVE_NOW=1          # the times are kept here, not by live_due
probe_start() {
    PROBE_ID=$((PROBE_ID + 1)); PINGED=$NOW
    rm -f "$RES"
    (
        trap - EXIT TERM INT
        live_probe; _r=$?
        echo "$PROBE_ID $_r" > "$RES"
        [ "$FIFO_OK" = 0 ] || echo "probe $PROBE_ID #probe" >&3
    ) &
    PROBE_PID=$!
}
probe_cancel() {    # the network changed: an answer, or none, says nothing now
    [ -n "$PROBE_PID" ] || return 0
    stop_child "$PROBE_PID"; PROBE_PID=""
    rm -f "$RES"
}
probe_done() {      # 0 = the result is there, in PROBE_RC
    [ -n "$PROBE_PID" ] || return 1
    if [ -s "$RES" ]; then
        _id=""; PROBE_RC=""
        read -r _id PROBE_RC < "$RES"
        PROBE_PID=""
        [ "$_id" = "$PROBE_ID" ] && [ -n "$PROBE_RC" ] && return 0
        live_next; return 1
    fi
    # gone without a result (killed by the system): the next check asks again
    [ $((NOW - PINGED)) -lt 40 ] || { probe_cancel; live_next; }
    return 1
}
# when the next check is due
live_next() {
    PING_AT=$NEVER
    if [ -f "$STATE/suspended" ]; then
        if [ "$S_PROFILE" = always ] || screen_on; then PING_AT=$((NOW + LIVE_EVERY)); else PING_AT=$((NOW + 30)); fi
        return
    fi
    if [ "$S_CHECKS" = off ]; then
        { [ -f "$STATE/dead_at" ] || [ -f "$STATE/alive_at" ] || [ -f "$STATE/live_paused" ]; } && PING_AT=$NOW
        return
    fi
    [ -n "$DEF" ] || return
    case "$ST_STATE" in
        up) if [ "$S_CHECKS" = 30 ]; then _iv=30; else _iv=$LIVE_EVERY; fi ;;
        down|handshaking)
            [ "$S_KILLSWITCH" = 1 ] || return
            if [ "$S_CHECKS" = 30 ]; then _iv=30; else _iv=15; fi ;;
        *) return ;;
    esac
    if heal_active; then
        _iv=2       # each step has only HEAL_WAIT s: an answer must not be missed
    elif [ "$S_PROFILE" != always ] && ! screen_on; then
        # paused until the screen comes on: an event, else ask every 5 s
        if [ ! -f "$STATE/live_paused" ]; then PING_AT=$NOW
        elif [ -z "$SCR" ]; then PING_AT=$((NOW + LIVE_EVERY)); fi
        return
    fi
    PING_AT=$((PINGED + _iv))
    [ "$PINGED" = 0 ] && PING_AT=$NOW
    # a tunnel loaded since the last ping: the first one soon, but with a
    # moment for its first handshake (no answer in its first second is no
    # failure); in a recovery earlier, its steps last only HEAL_WAIT s
    _us=""; read -r _us 2>/dev/null < "$STATE/up_since"
    case "$_us" in ""|*[!0-9]*) return ;; esac
    if heal_active; then _iv=2; else _iv=$LIVE_EVERY; fi
    if [ "$PINGED" -le "$_us" ]; then PING_AT=$((_us + _iv)); [ "$PING_AT" -ge "$NOW" ] || PING_AT=$NOW
    elif [ "$PING_AT" -lt $((_us + _iv)) ]; then PING_AT=$((_us + _iv)); fi
}

# ---- looks: small questions between the passes --------------------------------------------
# does the DNS redirect matter now? (the tunnel captures and its config has a
# DNS server, or a chain of ours is there)
nat_matters() {
    case "$ST_STATE" in up|handshaking|down) [ -n "$T_DNS" ] || [ -f "$STATE/dns.want" ] ;; *) return 1 ;; esac
}
# the part of the firewall dns_ensure (sh/net.sh) decides on
nat_now() {
    {
        _nat_dump "$IPTS" "$IPT"
        [ -f "$STATE/dns6.want" ] && _nat_dump "$IPTS6" "$IPT6"
        [ -f "$STATE/dns6b.want" ] && _dnsb_dump
    } | grep -E '^-A (OUTPUT .*--dport 53 |.*wgs_dns)'
}
nat_look() {
    N_LAST=$NOW; N_AT=$NEVER
    nat_matters || return
    if [ "$(nat_now)" != "$NAT_SEEN" ]; then N_GAP=1; TICK_AT=0; return; fi
    # DNSCrypt Proxy has the DNS: it repairs its own rules, and its pause is an
    # event of its own - other programs' use of iptables concerns us less
    N_MAX=10; [ "$ST_DNS" = dnscrypt ] && N_MAX=30
    N_GAP=$((N_GAP * 2)); [ "$N_GAP" -le "$N_MAX" ] || N_GAP=$N_MAX
    [ "$LOCK_OK" = 1 ] || N_AT=$((NOW + TICK))
}
rules_look() {
    R_LAST=$NOW; R_AT=$NEVER
    R_GAP=$((R_GAP * 2)); [ "$R_GAP" -ge 1 ] || R_GAP=1; [ "$R_GAP" -le 10 ] || R_GAP=10
    [ -f "$STATE/rules.sig" ] || return
    _s=$(rules_sig)
    [ "$(printf '%s\n' "$_s" | cksum)" = "$(cat "$STATE/rules.sig" 2>/dev/null)" ] || TICK_AT=0
    # wgs0 deleted while a pass ran: the pass noted the state without it as ours
    [ -f "$STATE/loaded" ] || return
    case "$_s" in *"dev $IFACE"*) : ;; *) TICK_AT=0 ;; esac
    case "$_s" in *unreachable*) : ;; *) TICK_AT=0 ;; esac
}
# WireGuard's handshake: up lasts until 180 s after the last one
hs_look() {
    _hs=$(wg_handshake); _age=$(( $(epoch_now) - _hs )); [ "$_age" -ge 0 ] || _age=0
    if [ "$ST_STATE" = up ]; then
        if [ "$_hs" -gt 0 ] && [ "$_age" -le "$DOWN_AFTER" ]; then HS_AT=$((NOW + DOWN_AFTER + 1 - _age))
        else HS_AT=$NEVER; TICK_AT=0; fi
    else
        # down, nothing helped: a new handshake = the server is back
        HS_AT=$((NOW + TICK))
        [ "$_hs" -gt 0 ] && [ "$_age" -le "$DOWN_AFTER" ] && [ "$_hs" != "$HS_SEEN" ] && TICK_AT=0
        HS_SEEN=$_hs
    fi
}

# ---- the full pass --------------------------------------------------------------------------
n=0
do_tick() {
    if ! lock_try; then TICK_AT=$((NOW + 2)); return; fi    # ctl.sh is at work
    if shutting_down; then lock_release; wlog INFO "watchdog: shutdown"; exit 0; fi
    # the firewall as it is BEFORE the pass: when the pass changes it, the next
    # look sees a difference and there is one more pass, but nothing is missed
    if nat_matters; then NAT_SEEN=$(nat_now); else NAT_SEEN=-; fi
    _odns=$ST_DNS
    wgs_tick
    rc=$?
    lock_release
    epoch_now > "$STATE/tick"
    [ "$rc" = 2 ] && exit 0
    n=$((n + 1))
    set_now; TICKED=$NOW
    [ "$_odns" = "$ST_DNS" ] || N_GAP=1
    feeds_check
    props_start
    plan
    # a helper was (re)started after this pass: what changed before it listened
    # was not reported, so look once more
    [ "$FEED_NEW" = 0 ] || { FEED_NEW=0; at_most TICK_AT $((NOW + 2)); }
    [ "$LOCK_OK" = 1 ] || { nat_matters && at_most N_AT $((NOW + TICK)); }
}
# when is the next one needed, if nothing is reported until then?
plan() {
    TICK_AT=$((NOW + FULL)); HS_AT=$NEVER
    if heal_active || [ -f "$STATE/resumed_at" ]; then
        TICK_AT=$((NOW + 2))        # a recovery's steps follow quickly
    else
        case "$ST_STATE" in
            paused) [ -n "$ST_PAUSELEFT" ] && at_most TICK_AT $((NOW + ST_PAUSELEFT + 1)) ;;
            error) if [ "$ST_REASON" = endpoint_needs_ipv6 ]; then TICK_AT=$((NOW + TICK)); else TICK_AT=$((NOW + 60)); fi ;;
            up) # a network Android has not finished checking; Google Pay's addresses
                case "$ST_NETS" in *checking*) TICK_AT=$((NOW + TICK)) ;; esac
                if [ "$S_GPAY" = 1 ] && { [ "$S_PROFILE" = always ] || screen_on; }; then at_most TICK_AT $((NOW + GPAY_EVERY)); fi ;;
            handshaking|down)
                if [ -z "$DEF" ]; then :            # its return is an event
                elif [ "$ST_REASON" = suspended ]; then TICK_AT=$((NOW + 60))
                elif [ "$ST_RECOVER" = failed ]; then TICK_AT=$((NOW + 60)); HS_AT=$((NOW + TICK))
                elif [ "$n" -lt "$FAST" ]; then TICK_AT=$((NOW + 2))
                else TICK_AT=$((NOW + TICK)); fi ;;
        esac
    fi
    if [ "$ST_STATE" = up ] && [ "${ST_HSAGE:--}" != - ]; then HS_AT=$((NOW + DOWN_AFTER + 1 - ST_HSAGE)); fi
    case "$ST_STATE" in off|paused) : ;; *)
        # the package manager has not answered yet (early boot)
        [ -f "$STATE/exempt_uids" ] || at_most TICK_AT $((NOW + TICK)) ;;
    esac
    [ -d "$TEST_LOCK" ] && at_most TICK_AT $((NOW + 30))    # cleans up after a killed speed test
    # netd and Android go on for some seconds after a network change (table
    # names, routes, IPv6): one more pass
    [ "$FOLLOW_AT" -gt "$NOW" ] && at_most TICK_AT "$FOLLOW_AT"
    [ "$EV_OK" = 1 ] || at_most TICK_AT $((NOW + TICK))
    live_next
}

# stopped with TERM (ctl.sh restart) in the middle of a tick: what this
# process has under way goes with it - the Google Pay lookup's ping (_gp,
# sh/net.sh _gpay_ask), the temp files it writes as <name>.tmp.<pid>,
# rules.batch.<pid>.*, fast.<pid>* and setconf.<pid> (a copy of the private
# key), and the lock. Globbing back on first: the tick may be in tun_parse
_gp=""
wd_stop() {
    set +f
    stop_child "$_gp"
    rm -rf "$STATE"/*.tmp."$$" "$STATE"/rules.batch."$$".* "$STATE"/fast."$$" "$STATE"/fast."$$".* \
           "$STATE"/setconf."$$" "$CONF".tmp."$$" "$MODDIR"/module.prop.tmp."$$" "$LEGACY_STATE"/status.tmp."$$" 2>/dev/null
    lock_release
    # stopped between taking the lock and writing its pid (lock_try)
    [ "$LOCK_NEW" = 1 ] && [ ! -s "$STATE/lock/pid" ] && rm -rf "$STATE/lock"
}
trap 'feeds_stop' EXIT
trap 'wd_stop; exit 0' TERM INT

feeds_clean
rm -f "$EVT" "$RES"
if mkfifo -m 600 "$EVT" 2>/dev/null; then exec 3<>"$EVT"; FIFO_OK=1      # read+write: never blocks, never ends
else wlog WARN "no event pipe - checking every $TICK s only"; fi

set_now
TICK_AT=0; PING_AT=$NEVER; HS_AT=$NEVER; R_AT=$NEVER; N_AT=$NEVER; SUSP_AT=$NEVER; FOLLOW_AT=0
TICKED=0; PINGED=0; SUSP_LOOKS=0; HS_SEEN=0
R_EV=0; R_LAST=0; R_GAP=0; N_EV=0; N_LAST=0; N_GAP=1; NAT_SEEN=-
props_start

while :; do
    set_now
    feeds_alive
    if [ "$NETEV" = 1 ]; then
        NETEV=0; probe_cancel
        TICK_AT=0; PINGED=0; FOLLOW_AT=$((NOW + 10))
    fi
    if probe_done; then
        if live_result "$PROBE_RC"; then
            live_next
            # an answer in a recovery: finish it now, not at its next step
            [ "$PROBE_RC" = 0 ] && heal_active && TICK_AT=0
        else TICK_AT=0; fi
    fi
    if [ "$NOW" -ge "$TICK_AT" ]; then
        do_tick
    elif [ "$NOW" -ge "$R_AT" ]; then
        rules_look
    elif [ "$NOW" -ge "$SUSP_AT" ]; then
        SUSP_LOOKS=$((SUSP_LOOKS - 1))
        if [ "$SUSP_LOOKS" -gt 0 ]; then SUSP_AT=$((NOW + 5)); else SUSP_AT=$NEVER; fi
        if [ "$ST_STATE" = up ] && net_suspended; then SUSP_AT=$NEVER; probe_cancel; susp_begin; TICK_AT=0; fi
    elif [ -z "$PROBE_PID" ] && [ "$NOW" -ge "$PING_AT" ]; then
        props_start
        live_due
        case $? in
            2) probe_start; PING_AT=$NEVER ;;       # live_next again with the result
            1) TICK_AT=0; PING_AT=$NEVER ;;
            *) PINGED=$NOW; live_next
               [ "$PING_AT" -gt "$NOW" ] || PING_AT=$((NOW + LIVE_EVERY)) ;;
        esac
    elif [ "$NOW" -ge "$HS_AT" ]; then
        hs_look
    elif [ "$NOW" -ge "$N_AT" ]; then
        nat_look
    else
        _next=$TICK_AT
        for _x in "$R_AT" "$SUSP_AT" "$HS_AT" "$N_AT"; do [ "$_x" -lt "$_next" ] && _next=$_x; done
        if [ -z "$PROBE_PID" ]; then [ "$PING_AT" -lt "$_next" ] && _next=$PING_AT
        elif [ $((NOW + 15)) -lt "$_next" ]; then _next=$((NOW + 15)); fi
        _next=$((_next - NOW))
        [ "$FIFO_OK" = 0 ] && [ "$_next" -gt 2 ] && _next=2
        wait_event "$_next"
    fi
done
