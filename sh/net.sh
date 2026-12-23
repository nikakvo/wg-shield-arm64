# WG Shield Arm64 - routing (plain Linux policy routing, invisible to Android)
#
# Our ip rules sit before netd's (prefs 5000-5021, netd starts at 10000):
#   5000  iif lo to <endpoint>/32          lookup <default net table>   tunnel's own UDP
#         (an IPv6 endpoint: the same rule in the IPv6 rules, to <endpoint>/128)
#   5001  iif lo to <resolver>/32 uidrange 0-0 dport 53 lookup <default net table>
#         only while resolve_host looks a host-name endpoint up (seconds)
#   5010  iif lo lookup local_network suppress_prefixlength 0            hotspot / local
#   5011  iif lo lookup <default>_local suppress_prefixlength 0          LAN (only while an Android VPN exists)
#   5012  iif lo lookup <default table> suppress_prefixlength 0          LAN, gateway
#   5013  iif lo fwmark <other>/0xffff lookup <its table> suppress_prefixlength 0   its LAN stays local
#   5014  iif lo fwmark <net>/0xffff uidrange <uid>-<uid> lookup <its table>      Android's own check of it, login page
#   5015  iif lo uidrange <Play services> to <address> lookup <default net table>  Google Pay's payment server (gpay_*)
#         (IPv6 while the tunnel carries IPv6 and the network has none: unreachable - Play services takes IPv4)
#   5020  iif lo fwmark 0x0/0x10000        lookup 51820                  all traffic not bound to a network
#   5021  iif lo fwmark <netId>/0xffff     lookup 51820                  traffic bound to the default network
#   5022  iif lo fwmark <other>/0xffff     lookup 51820                  traffic bound to another internet network
# IPv6: 5010-5014 the same; 5020-5022 through the tunnel or unreachable (nothing may go around it).
# Table 51820: default dev wgs0 + unreachable default metric 4096 (kill switch backstop).
#
# "Other" networks (5013/5014/5022): every network that is not the default
# one but carries internet - mobile data kept up in the background while
# Wi-Fi is the default, a Wi-Fi that is not the default yet, ... Apps and
# system parts bind sockets to such a network explicitly (Google's push
# service opens its connection on a new Wi-Fi a split second after Android
# has checked it); without 5022 that traffic would go around the tunnel.
# A new network is captured the moment netd creates it (fast_capture, from
# the watchdog's ip monitor), long before Android has checked it.
# Android's own checks (NetworkStack, uid 1073) and the hotel / airport
# login page (the captive portal login app) always stay on the network they
# are for (5014, also for the default network), so a broken Wi-Fi is never
# taken for a working one and a login page can open.
# Sockets bound to a carrier service network (IMS / VoLTE, MMS without
# internet - restricted or without INTERNET) keep netd's routing.

# tbl_num NAME -> the table's number. Rules are always written with numbers:
# netd removes an interface's name from rt_tables when the network goes, and
# a rule written with the name could then not be deleted any more (seen on
# the phone: "lookup 1028" left behind); it also adds the name a moment
# after the network's first rules.
tbl_num() {
    case "$1" in
        ""|*[!0-9]*) _tn=$(awk -v n="$1" '$2 == n { print $1; exit }' "$RT_TABLES" 2>/dev/null); echo "${_tn:-$1}"; unset _tn ;;
        *) echo "$1" ;;
    esac
}

local_table() {
    t=$(awk '$2 == "local_network" { print $1; exit }' "$RT_TABLES" 2>/dev/null)
    echo "${t:-97}"
}

detect_net() {
    rules=$("$IP" rule 2>/dev/null)
    # 31000 = netd's default-network rule; 16000 = explicit rule carrying its netId
    DEF=$(echo "$rules" | awk '$1 == "31000:" { for (i = 1; i <= NF; i++) if ($i == "lookup") { print $(i + 1); exit } }')
    NID=""; LOCALT=""
    if [ -n "$DEF" ]; then
        m=$(echo "$rules" | awk -v t="$DEF" '$1 == "16000:" && $NF == t && $0 !~ /uidrange/ { for (i = 1; i <= NF; i++) if ($i == "fwmark") { print $(i + 1); exit } }')
        [ -n "$m" ] && NID=$(printf '0x%x' $(( ${m%%/*} & 0xffff )))
        echo "$rules" | awk -v t="${DEF}_local" '$NF == t { f = 1 } END { exit !f }' && LOCALT="${DEF}_local"
    fi
    DEFN=$(tbl_num "$DEF"); LOCALTN=$(tbl_num "$LOCALT")
    # an Android VPN (WireGuard app, Proton, v2rayNG...) = netd's secure-VPN uid rule
    ANDVPN=$(echo "$rules" | awk '$1 == "13000:" && /uidrange/ { for (i = 1; i <= NF; i++) if ($i == "lookup") { print $(i + 1); exit } }')
    # every network netd knows: its explicit 16000 rule "fwmark <mark>/<mask>
    # lookup <iface>" (local_network and VPN uid rules left out). Lines
    # "<netId hex> <netId dec> <permission> <table> <table number>"; permission = bits 18-19
    # of the mark: 0 none, 1 NETWORK (a background network), 2/3 SYSTEM
    # (restricted: IMS and other carrier service networks).
    NETS_ALL=""
    _oifs=$IFS; IFS='
'
    for _p in $(echo "$rules" | awk '$1 == "16000:" && $0 !~ /uidrange/ && $NF != "local_network" { for (i = 1; i <= NF; i++) if ($i == "fwmark") { split($(i + 1), a, "/"); print a[1] " " $NF; break } }'); do
        _m=${_p%% *}; _t=${_p#* }
        _n=$(( _m & 0xffff ))
        NETS_ALL="$NETS_ALL$(printf '0x%x' "$_n") $_n $(( (_m >> 18) & 3 )) $_t $(tbl_num "$_t")
"
    done
    IFS=$_oifs
    # netd re-adds rules in another order now and then: sort by netId
    NETS_ALL=$(printf '%s' "$NETS_ALL" | sort -n -k2)
    [ -n "$NETS_ALL" ] && NETS_ALL="$NETS_ALL
"
    unset _p _m _t _n _oifs
}

# ---- other internet networks (rules 5013 / 5014 / 5022) ------------------------
NETSTACK_UID=1073   # AID_NETWORK_STACK: Android's validation / captive portal checks
DUMPSYS="${WGS_DUMPSYS:-/system/bin/dumpsys}"
NETS_RECHECK=${WGS_NETS_RECHECK:-10}     # s: how often a network that is not validated yet is looked at again

# "<netId> <capabilities>" for every network ConnectivityService has
net_caps() {
    "$DUMPSYS" connectivity 2>/dev/null | awk '
        /NetworkAgentInfo\{network\{[0-9]+\}/ {
            s = $0; sub(/.*NetworkAgentInfo\{network\{/, "", s); sub(/\}.*/, "", s)
            if (seen[s]++) next
            c = "-"; if (match($0, /Capabilities: [^ ]+/)) c = substr($0, RSTART + 14, RLENGTH - 14)
            print s, c
        }'
}

# net_suspended - 0 when Android has suspended the default network's data (no
# NOT_SUSPENDED capability): the network stays up with its address and its
# rules, but carries nothing. Usual reason: a phone call on the other SIM, or
# a call on 2G. dumpsys without an answer, or without this network: no. A
# missing word counts only on a system that has used it before
# ($STATE/susp_known): one that never prints it would look suspended forever
# and the self-healing would never start.
net_suspended() {
    _sn=${NID:-$(cut -d'|' -f2 "$STATE/rules.key" 2>/dev/null)}
    [ -n "$_sn" ] || { unset _sn; return 1; }
    _sc=$(net_caps | awk -v n="$(( _sn ))" '$1 == n { print $2; exit }')
    unset _sn
    case "&$_sc&" in
        *"&NOT_SUSPENDED&"*) unset _sc; [ -f "$STATE/susp_known" ] || : > "$STATE/susp_known"; return 1 ;;
        *"&INTERNET&"*) unset _sc; [ -f "$STATE/susp_known" ]; return $? ;;
    esac
    unset _sc; return 1
}

# nets_classify - uses NETS_ALL DEF; sets
#   EXTRA     "<netId hex>:<table> ..." other networks to send through the tunnel
#   NETS_ST   "<table>/<class>,..." for the status file; class = default |
#             tunnel | checking (not validated yet) | outside (carrier service
#             network, or no internet)
# dumpsys only runs when the set of networks changed (or one is still being
# checked by Android, at most every NETS_RECHECK s); the answer is kept in
# $STATE/nets.
nets_classify() {
    EXTRA=""; EXTRA_NAMES=""; NETS_ST=""
    [ -n "$DEF" ] || return 0
    _key=$(printf '%s' "$NETS_ALL" | tr '\n' ';')"|$NID"
    _c="$STATE/nets"
    _old=$(head -n 1 "$_c" 2>/dev/null)
    _run=1
    if [ "$_old" = "$_key" ]; then
        _run=0
        if awk '$3 == "checking" { f = 1 } END { exit !f }' "$_c" 2>/dev/null; then
            _at=$(sed -n 2p "$_c" 2>/dev/null)
            [ $(( $(mono_now) - ${_at:-0} )) -ge "$NETS_RECHECK" ] && _run=1
        fi
    fi
    if [ "$_run" = 1 ]; then
        _caps=$(net_caps)
        case "$_caps" in *NOT_SUSPENDED*) [ -f "$STATE/susp_known" ] || : > "$STATE/susp_known" ;; esac
        _body=""
        _oifs=$IFS; IFS='
'
        for _l in $NETS_ALL; do
            IFS=' '; set -- $_l; IFS='
'
            # $1 netId hex, $2 netId, $3 permission, $4 table
            if [ "$1" = "$NID" ]; then _cl=default
            elif [ "$3" -ge 2 ]; then _cl=outside
            else
                _cp=$(echo "$_caps" | awk -v n="$2" '$1 == n { print $2; exit }')
                case "&$_cp&" in
                    *"&INTERNET&"*) case "&$_cp&" in
                        *"&NOT_RESTRICTED&"*) case "&$_cp&" in *"&VALIDATED&"*) _cl=tunnel ;; *) _cl=checking ;; esac ;;
                        *) _cl=outside ;; esac ;;
                    "&&") _cl=checking ;;          # not in dumpsys (yet): captured, look again soon
                    *) _cl=outside ;;              # e.g. an MMS-only network
                esac
            fi
            _body="$_body$1 $4 $_cl $5
"
        done
        IFS=$_oifs
        { echo "$_key"; mono_now; printf '%s' "$_body"; } > "$_c.tmp.$$" && mv -f "$_c.tmp.$$" "$_c"
        [ ! -e "$_c.tmp.$$" ] || rm -f "$_c.tmp.$$"
    fi
    _oifs=$IFS; IFS='
'
    for _l in $(tail -n +3 "$_c" 2>/dev/null); do
        IFS=' '; set -- $_l; IFS='
'
        NETS_ST="$NETS_ST${NETS_ST:+,}$2/$3"
        case "$3" in tunnel|checking) EXTRA="$EXTRA${EXTRA:+ }$1:${4:-$2}"; EXTRA_NAMES="$EXTRA_NAMES${EXTRA_NAMES:+, }$2" ;; esac
    done
    IFS=$_oifs
    unset _key _c _old _run _at _caps _body _l _cl _cp _oifs
}

rules_del() {
    for p in $PREFS; do
        while "$IP" rule del pref "$p" 2>/dev/null; do :; done
        while "$IP" -6 rule del pref "$p" 2>/dev/null; do :; done
    done
}

# IPv6 through the tunnel (config with an IPv6 address and ::/0, and IPv6 on
# for the phone). Sets V6ON=1 when wgs0 carries the tunnel's IPv6 address
# and route.
#
# DNSCrypt Proxy's "ipv4" IP mode means no IPv6 for the phone. Up to its
# r21 it switched IPv6 off in the kernel; since r22 the kernel keeps IPv6
# (the carrier's VoLTE network needs it) and DNSCrypt blocks it in the
# firewall instead - so its setting is read as well. Settings file: r22
# keeps it in /data/adb/dnscrypt-proxy/, r21 and older at the top of
# /data/adb.
PROC6="${WGS_PROC6:-/proc/sys/net/ipv6/conf}"
DNSC_MOD="${WGS_MODULES:-/data/adb/modules}/dnscrypt-proxy-android"
DNSC_ADB="${WGS_ADB:-/data/adb}"
dnsc_conf() {
    if [ -f "$DNSC_ADB/dnscrypt-proxy/settings.conf" ]; then echo "$DNSC_ADB/dnscrypt-proxy/settings.conf"
    else echo "$DNSC_ADB/dnscrypt-proxy-android.conf"; fi
}
dnsc_active() { [ -d "$DNSC_MOD" ] && [ ! -f "$DNSC_MOD/disable" ] && [ ! -f "$DNSC_MOD/remove" ]; }
dnsc_ipv4_only() {
    dnsc_active || return 1
    [ "$(sed -n 's/^IP_MODE=//p' "$(dnsc_conf)" 2>/dev/null | tail -n 1)" = ipv4 ]
}
v6_kernel_on() { [ "$(cat "$PROC6/all/disable_ipv6" 2>/dev/null)" = 0 ] && ! dnsc_ipv4_only; }

# ep6_usable - an IPv6 endpoint can be reached: IPv6 on for the phone (the
# kernel's switch, DNSCrypt Proxy not in ipv4 mode) and the default network
# has an IPv6 default route in its table (netd puts the router's RA route
# there). Without a default network: yes (state no_network says the rest).
# Checked at every tick, so a tunnel whose server is IPv6 is not taken up on
# a network without IPv6 (no handshake = kill switch closed for minutes until
# self-healing gives up), and comes up by itself once the network has IPv6.
ep6_usable() {
    v6_kernel_on || return 1
    [ -n "$DEF" ] || return 0
    [ -n "$("$IP" -6 route show table "$DEFN" default 2>/dev/null | head -n 1)" ]
}
v6_ensure() {
    V6ON=0
    [ "$T_V6" = 1 ] && [ -n "$T_ADDR6" ] || return 0
    v6_kernel_on || return 0
    [ "$(cat "$PROC6/$IFACE/disable_ipv6" 2>/dev/null)" = 0 ] || return 0
    # compared as `ip` lists it (FD00:0:0:0::2 is shown as fd00::2)
    a=$(ipv6_canon "${T_ADDR6%/*}") || a=${T_ADDR6%/*}
    "$IP" -6 addr show dev "$IFACE" 2>/dev/null | grep -q "inet6 $a/" ||
        "$IP" -6 addr add "$T_ADDR6" dev "$IFACE" nodad 2>/dev/null
    "$IP" -6 addr show dev "$IFACE" 2>/dev/null | grep -q "inet6 $a/" || return 0
    r=$("$IP" -6 route show table "$TABLE" 2>/dev/null)
    case "$r" in *"dev $IFACE"*) : ;; *) "$IP" -6 route replace default dev "$IFACE" table "$TABLE" 2>/dev/null ;; esac
    case "$r" in *unreachable*) : ;; *) "$IP" -6 route replace unreachable default metric 4096 table "$TABLE" 2>/dev/null ;; esac
    "$IP" -6 route show table "$TABLE" 2>/dev/null | grep -q "dev $IFACE" && V6ON=1
}

# Android's own network checks and the hotel / airport login page must go
# out on the network they are for, never through the tunnel: NetworkStack
# (validation, captive portal detection) and the captive portal login app.
# The login app's uid is looked up once (pm is slow) and kept in
# $STATE/exempt_uids.
PM="${WGS_PM:-/system/bin/pm}"
exempt_uids() {
    _f="$STATE/exempt_uids"
    # the package manager answers only once Android has started: until then
    # (early boot) NetworkStack alone, and ask again at the next tick
    if [ ! -f "$_f" ] && [ "$("$GETPROP" sys.boot_completed 2>/dev/null)" = 1 ]; then
        # system packages only (-s): any app may put "captiveportal" in its
        # name, and its uid would get rule 5014 around the tunnel
        _p=$("$PM" list packages -U -s 2>/dev/null)
        if [ -n "$_p" ]; then
            # pm lists the uid of every user the app is in ("uid:10050,1010050"):
            # the login page opens in the user in front (a second user, a
            # second space), as that user's uid
            _u=$(echo "$_p" | grep -i captiveportal | sed -n 's/.*uid:\([0-9][0-9,]*\).*/\1/p' | tr ',' '\n' | grep . | sort -un | tr '\n' ' ')
            echo "$NETSTACK_UID $_u" > "$_f.tmp.$$" && mv -f "$_f.tmp.$$" "$_f"
            [ ! -e "$_f.tmp.$$" ] || rm -f "$_f.tmp.$$"
            wlog INFO "kept on their own network: Android's network check (uid $NETSTACK_UID)${_u:+, captive portal login (uid ${_u% })}"
        fi
    fi
    if [ -f "$_f" ]; then cat "$_f"; else echo "$NETSTACK_UID"; fi
    unset _f _u _p
}

# Google Pay: Google's payment server refuses Play services' requests that
# come from the tunnel's exit (HTTP 403, "Request Failed"). So only Play
# services' traffic to the addresses of payments-pa.googleapis.com goes out
# on the default network, around the tunnel (setting GPAY=1, off by default):
#   5015  iif lo uidrange <uid>-<uid> to <address> lookup <default net table>
# Every other app's traffic to those addresses, and all other traffic of
# Play services, stays in the tunnel. Rules only while the tunnel captures
# traffic (like 5014), from the addresses kept in $STATE/gpay.
# The addresses come from Android's own resolver for the default network,
# the one Play services asks: ping resolves the name through it (netd keeps
# one answer cache per network, so this is the answer Play services gets)
# and names the address in its first line; its one echo request is bound to
# wgs0. A direct DNS query would miss that cache. Looked up while the tunnel
# is up: when a tunnel is loaded, when the default network changes, then
# every GPAY_EVERY s - with the Battery profile only while the screen is on
# (nothing is pinged with the screen off). Google answers with other
# addresses over time: every address seen in the last GPAY_KEEP s stays, at
# most GPAY_MAX per family (the newest). IPv6 (ping6, or ping -6 where
# there is no ping6) when the default network has IPv6 - then the same rule
# in the IPv6 rules - or when the tunnel carries IPv6 and the network has
# none: Play services would reach the server over IPv6 through the tunnel
# and be refused, and there is no way around it, so its IPv6 to those
# addresses is unreachable instead (5015 ... unreachable, as IPv6 that may
# not go anywhere else is): it takes IPv4 at once, which has its rule.
# Nothing else is sent around the tunnel; the rule goes when the network
# gets IPv6 (then the normal one), when the tunnel stops carrying IPv6, and
# with the setting off.
# $STATE/gpay: "<4|6> <address> <seen, s since boot>"; $STATE/gpay_at: when,
# and for which network, the last lookup ran; $STATE/gpay_uid: Play
# services' uid (empty: not installed - asked again every GPAY_UID_EVERY s),
# looked up like exempt_uids.
GPAY_HOST=payments-pa.googleapis.com
GPAY_PKG=com.google.android.gms
GPAY_EVERY=${WGS_GPAY_EVERY:-60}
GPAY_KEEP=${WGS_GPAY_KEEP:-86400}
GPAY_MAX=32
GPAY_WAIT=${WGS_GPAY_WAIT:-6}     # s for the lookups of one round (_gpay_ask)
GPAY_UID_EVERY=${WGS_GPAY_UID_EVERY:-600}    # s: "not installed" asked again (gpay_uid)
PING6="${WGS_PING6:-/system/bin/ping6}"
gpay_uid() {
    _f="$STATE/gpay_uid"
    # "not installed" (an empty file) is asked again every GPAY_UID_EVERY s:
    # Play services may be installed later. The file's time is renewed
    # first, so a package manager that does not answer is not asked at
    # every tick for it (a clock set back since then: asked now)
    _o=""
    if [ -f "$_f" ] && [ -z "$(cat "$_f" 2>/dev/null)" ]; then
        _o=$(( $(epoch_now) - $(stat -c %Y "$_f" 2>/dev/null || echo 0) ))
        if [ "$_o" -ge "$GPAY_UID_EVERY" ] || [ "$_o" -lt 0 ]; then _o=again; touch "$_f"; else _o=""; fi
    fi
    if { [ ! -f "$_f" ] || [ -n "$_o" ]; } && [ "$("$GETPROP" sys.boot_completed 2>/dev/null)" = 1 ]; then
        _p=$("$PM" list packages -U 2>/dev/null)
        if [ -n "$_p" ]; then
            # every user's uid ("uid:10123,1010123"): Play services of a second
            # user or second space asks the payment server as its own uid
            _u=$(echo "$_p" | awk -v p="package:$GPAY_PKG" '$1 == p { for (i = 2; i <= NF; i++) if ($i ~ /^uid:[0-9]/) { u = substr($i, 5); sub(/[^0-9,].*/, "", u); gsub(/,+/, " ", u); sub(/^ +/, "", u); sub(/ +$/, "", u); print u; exit } }')
            echo "$_u" > "$_f.tmp.$$" && mv -f "$_f.tmp.$$" "$_f"
            [ ! -e "$_f.tmp.$$" ] || rm -f "$_f.tmp.$$"
            if [ -n "$_u" ]; then wlog INFO "Google Pay: Play services (uid $_u) reaches $GPAY_HOST around the tunnel"
            elif [ -z "$_o" ]; then wlog INFO "Google Pay: Play services is not installed - nothing goes around the tunnel"; fi
        fi
    fi
    cat "$_f" 2>/dev/null
    unset _f _u _p _o
}
# gpay_net6 - the default network has IPv6 (and IPv6 is on for the phone)
gpay_net6() {
    v6_kernel_on && [ -n "$DEF" ] || return 1
    [ -n "$("$IP" -6 route show table "$DEFN" default 2>/dev/null | head -n 1)" ]
}
# _gpay_ask PING [OPTIONS] - sets _gr: the address ping resolved the name to
# (its first line), empty when none. IPv6 with -n: ping6 names the address
# there by its reverse DNS name otherwise.
# The lookups of one round share one deadline, _gd (1/100 s since boot, set
# by gpay_refresh), as they run under the lock (ctl waits 20 s for it):
# ping's -w bounds the echo, not the name lookup. The bound needs no tool
# (a busybox without its timeout applet, or none, bounded nothing): ping
# runs in the background into a file and is stopped at the deadline - then
# _gto=1 and the round's other lookups are not made.
_gpay_ask() {
    _gr=""
    [ "$_gto" = 0 ] || return 0
    _go="$STATE/gpay.out.tmp.$$"
    "$@" -c 1 -w 1 -I "$IFACE" "$GPAY_HOST" > "$_go" 2>/dev/null &
    _gp=$!
    while kill -0 "$_gp" 2>/dev/null; do
        [ "$(mono_cs)" -lt "$_gd" ] || { kill "$_gp" 2>/dev/null; _gto=1; break; }
        sleep 0.1 2>/dev/null || sleep 1
    done
    wait "$_gp" 2>/dev/null
    _gr=$(sed -n '1s/^[^(]*(\([^)]*\)).*/\1/p' "$_go" 2>/dev/null)
    rm -f "$_go"
    unset _go _gp
}
# gpay_refresh - look the addresses up when it is time (see above); called
# by the tick while the tunnel is up
gpay_refresh() {
    [ "$S_GPAY" = 1 ] && [ -n "$DEF" ] && [ -n "$(gpay_uid)" ] || return 0
    _gn=$(mono_now); _ga=$(cat "$STATE/gpay_at" 2>/dev/null)
    if [ "${_ga#* }" = "$DEFN|$NID" ]; then
        case "${_ga%% *}" in ""|*[!0-9]*) : ;; *) [ $(( _gn - ${_ga%% *} )) -ge "$GPAY_EVERY" ] || { unset _gn _ga; return 0; } ;; esac
    fi
    [ "$S_PROFILE" = always ] || screen_on || { unset _gn _ga; return 0; }
    # noted first: a lookup that hangs or fails is not repeated at every tick
    echo "$_gn $DEFN|$NID" > "$STATE/gpay_at"
    _gs=""; _gto=0; _gd=$(( $(mono_cs) + GPAY_WAIT * 100 ))
    # IPv4 asked for: a ping that resolves both families may name an IPv6
    # address first; an old IPv4-only ping refuses -4 - then without it
    # shellcheck disable=SC2153 # PING: sh/recover.sh
    _gpay_ask "$PING" -4; _ga=$_gr
    ipv4_ok "$_ga" || { _gpay_ask "$PING"; _ga=$_gr; }
    ipv4_ok "$_ga" && _gs="4 $_ga"
    if gpay_net6 || [ "$V6ON" = 1 ]; then
        if [ -x "$PING6" ]; then _gpay_ask "$PING6" -n; else _gpay_ask "$PING" -6 -n; fi
        _ga=$(ipv6_canon "$_gr") && _gs="$_gs${_gs:+
}6 $_ga"
    fi
    _gf="$STATE/gpay"
    # new ones logged; the seen time of every one found now renewed, the
    # ones not seen for GPAY_KEEP s dropped, the newest GPAY_MAX per family kept
    for _ga in $(printf '%s\n' "$_gs" | awk 'NF == 2 { print $1 "_" $2 }'); do
        grep -q "^${_ga%%_*} ${_ga#*_} " "$_gf" 2>/dev/null || wlog INFO "Google Pay: $GPAY_HOST is ${_ga#*_} - Play services reaches it around the tunnel"
    done
    { printf '%s\n' "$_gs" | awk -v n="$_gn" 'NF == 2 { print $1, $2, n }'; cat "$_gf" 2>/dev/null; } |
        awk -v n="$_gn" -v k="$GPAY_KEEP" -v m="$GPAY_MAX" 'NF == 3 && !s[$1 " " $2]++ && $3 >= n - k { if (++c[$1] <= m) print }' |
        sort -k1,1 -k3,3nr > "$_gf.tmp.$$" && mv -f "$_gf.tmp.$$" "$_gf"
    [ ! -e "$_gf.tmp.$$" ] || rm -f "$_gf.tmp.$$"
    unset _gn _ga _gs _gf _gr _gd _gto
}
# gpay_rules CAPTURE - sets GPAY_W: the 5015 rules (rules_want's lines)
gpay_rules() {
    GPAY_W=""
    [ "$1" = 1 ] && [ "$S_GPAY" = 1 ] && [ -n "$DEF" ] && [ -f "$STATE/gpay" ] || return 0
    _gu=$(gpay_uid); [ -n "$_gu" ] || { unset _gu; return 0; }
    # IPv6: 1 around the tunnel, 2 unreachable (see above), 0 none
    _g6=0; if gpay_net6; then _g6=1; elif [ "$V6ON" = 1 ]; then _g6=2; fi
    # only the addresses seen in the last GPAY_KEEP s: gpay_refresh drops the
    # older ones from the file only when it looks up, and nothing is looked
    # up while the tunnel is not up or the screen is off (Battery)
    # one rule per uid (gpay_uid: one per user Play services is in)
    GPAY_W=$(awk -v ul="$_gu" -v t="$DEFN" -v s="$_g6" -v n="$(mono_now)" -v k="$GPAY_KEEP" '
        BEGIN { nu = split(ul, U, " ") }
        NF != 3 || $3 < n - k { next }
        { for (i = 1; i <= nu; i++) { u = U[i]
            if ($1 == 4) print "-4 rule add pref 5015 iif lo uidrange " u "-" u " to " $2 "/32 lookup " t
            if ($1 == 6 && s == 1) print "-6 rule add pref 5015 iif lo uidrange " u "-" u " to " $2 "/128 lookup " t
            if ($1 == 6 && s == 2) print "-6 rule add pref 5015 iif lo uidrange " u "-" u " to " $2 "/128 unreachable" } }' "$STATE/gpay" 2>/dev/null)
    unset _gu _g6
}

# rules_want CAPTURE(0|1) - every rule we want, one per line, as arguments
# for `ip` ("-4 rule add pref ..."). Uses DEF NID LOCALT T_EPIP V6ON EXTRA.
#   For every captured network (the default one and EXTRA):
#     5013  its LAN stays local (only for other networks; the default's is 5012)
#     5014  Android's checks and the login page stay on it
#     5021 / 5022  everything else bound to it -> tunnel
#   5015  Play services to Google's payment server (GPAY_W, gpay_rules)
rules_want() {
    lt=$(local_table)
    for fam in -4 -6; do
        echo "$fam rule add pref 5010 iif lo lookup $lt suppress_prefixlength 0"
        if [ -n "$DEF" ]; then
            [ -n "$LOCALT" ] && echo "$fam rule add pref 5011 iif lo lookup $LOCALTN suppress_prefixlength 0"
            echo "$fam rule add pref 5012 iif lo lookup $DEFN suppress_prefixlength 0"
        fi
    done
    if [ -n "$DEF" ] && [ -n "$T_EPIP" ]; then
        case "$T_EPIP" in
            *:*) echo "-6 rule add pref 5000 iif lo to $T_EPIP/128 lookup $DEFN" ;;
            *) echo "-4 rule add pref 5000 iif lo to $T_EPIP/32 lookup $DEFN" ;;
        esac
    fi
    [ "$1" = 1 ] || return 0
    if [ "$V6ON" = 1 ]; then v6act="lookup $TABLE"; else v6act=unreachable; fi
    _ex=$(exempt_uids)
    echo "-4 rule add pref 5020 iif lo fwmark 0x0/0x10000 lookup $TABLE"
    echo "-6 rule add pref 5020 iif lo fwmark 0x0/0x10000 $v6act"
    if [ -n "$NID" ]; then
        for _u in $_ex; do for fam in -4 -6; do
            echo "$fam rule add pref 5014 iif lo fwmark $NID/0xffff uidrange $_u-$_u lookup $DEFN"
        done; done
        echo "-4 rule add pref 5021 iif lo fwmark $NID/0xffff lookup $TABLE"
        echo "-6 rule add pref 5021 iif lo fwmark $NID/0xffff $v6act"
    fi
    for _e in $EXTRA; do
        _n=${_e%%:*}; _t=${_e#*:}
        # its table by number only: a name that tbl_num could not turn into a
        # number is gone from rt_tables (netd drops it as the network goes) -
        # ip refuses such a line and its -batch stops there. The network is
        # going: no 5013/5014 for it, its traffic still goes into the tunnel (5022)
        case "$_t" in ""|*[!0-9]*) : ;; *)
        for fam in -4 -6; do
            echo "$fam rule add pref 5013 iif lo fwmark $_n/0xffff lookup $_t suppress_prefixlength 0"
            for _u in $_ex; do
                echo "$fam rule add pref 5014 iif lo fwmark $_n/0xffff uidrange $_u-$_u lookup $_t"
            done
        done ;;
        esac
        echo "-4 rule add pref 5022 iif lo fwmark $_n/0xffff lookup $TABLE"
        echo "-6 rule add pref 5022 iif lo fwmark $_n/0xffff $v6act"
    done
    [ -z "$GPAY_W" ] || printf '%s\n' "$GPAY_W"
    unset _e _n _t _u _ex
}

# ip_batch FILE - run "-4 rule ..." / "-6 rule ..." lines with one ip
# process per family (-force: go on after "exists" / "not found").
# -force does not go past a table NAME ip does not know: that is a parse
# error, and ip stops at that line (measured, iproute2-ss171113) - every
# line after it is lost. Names go to numbers here (rt_tables); a name that
# is gone (netd drops it with its network): an add line is left out, a del
# line loses "lookup <name>" (it then takes the rule by its other selectors;
# rules_apply adds the wanted rules again after its deletes).
ip_batch() {
    awk -v rt="$RT_TABLES" '
        BEGIN { while ((getline l < rt) > 0) { split(l, f, /[ \t]+/); if (f[1] ~ /^[0-9]+$/ && f[2] != "") n[f[2]] = f[1] } }
        {
            for (i = 1; i < NF; i++) if ($i == "lookup") {
                t = $(i + 1)
                if (t ~ /^[0-9]+$/ || t == "main" || t == "local" || t == "default") break
                if (t in n) { $(i + 1) = n[t]; break }
                if ($3 == "add") next
                $i = ""; $(i + 1) = ""; $0 = $0; break
            }
            print
        }' "$1" > "$1.n"
    grep '^-4 ' "$1.n" | sed 's/^-4 //' > "$1.4"
    grep '^-6 ' "$1.n" | sed 's/^-6 //' > "$1.6"
    rm -f "$1.n"
    [ -s "$1.4" ] && "$IP" -force -batch "$1.4" >/dev/null 2>&1
    [ -s "$1.6" ] && "$IP" -6 -force -batch "$1.6" >/dev/null 2>&1
    rm -f "$1.4" "$1.6"
}

# rules_apply CAPTURE - make the rules what rules_want says WITHOUT a gap:
# new rules are added first (an existing one just answers "exists"), only
# then the ones no longer wanted are deleted, then the wanted ones are added
# once more (a delete takes every rule that has at least the selectors
# given). $STATE/rules.want = what we put in last time, $STATE/rules.fast =
# what fast_capture put in since.
rules_apply() {
    rm -f "$STATE/rules.dirty"
    # rule 5001 exists only while resolve_host runs, under the lock we hold
    # (its own lookup removed it again): one here was left by a lookup whose
    # processes were killed, and nothing else ever removes it while a tunnel
    # is on - root's DNS to that resolver would keep going around the tunnel
    while "$IP" rule del pref 5001 2>/dev/null; do :; done
    _b="$STATE/rules.batch.$$"
    rules_want "$1" > "$_b.new"
    [ -f "$STATE/rules.fast" ] && mv -f "$STATE/rules.fast" "$_b.fast"
    cat "$STATE/rules.want" "$_b.fast" 2>/dev/null | sort -u > "$_b.old"
    sort -u "$_b.new" > "$_b.sorted"
    ip_batch "$_b.new"
    # old lines that are not wanted any more -> delete
    grep -vxF -f "$_b.sorted" "$_b.old" | sed 's/ rule add / rule del /' > "$_b.del"
    if [ -s "$_b.del" ]; then
        ip_batch "$_b.del"
        ip_batch "$_b.new"
    fi
    mv -f "$_b.new" "$STATE/rules.want" || rm -f "$_b.new"
    rm -f "$_b.fast" "$_b.old" "$_b.sorted" "$_b.del"
    rules_check || {
        # an ip without -batch? one by one, then look again
        _oifs=$IFS; IFS='
'
        for _l in $(cat "$STATE/rules.want"); do IFS=' '; "$IP" $_l 2>/dev/null; IFS='
'; done
        IFS=$_oifs
        rules_check log
    }
    unset _b _l _oifs
}

# rules_check [log] - as many of our rules in the kernel as we want? (IPv4
# and IPv6 counted apart). With "log", a mismatch is written to the log with
# both lists, once per set of rules.
rules_check() {
    _w4=$(grep -c '^-4 ' "$STATE/rules.want" 2>/dev/null); _w6=$(grep -c '^-6 ' "$STATE/rules.want" 2>/dev/null)
    _h4=$("$IP" rule 2>/dev/null | grep -c '^50[0-9][0-9]:'); _h6=$("$IP" -6 rule 2>/dev/null | grep -c '^50[0-9][0-9]:')
    "$IP" -6 rule >/dev/null 2>&1 || _h6=$_w6   # no IPv6 at all
    _rc=0
    if [ "$_h4" != "$_w4" ] || [ "$_h6" != "$_w6" ]; then
        _rc=1
        _s=$(cksum < "$STATE/rules.want")
        if [ "$1" = log ] && [ "$_s" != "$(cat "$STATE/rules.bad" 2>/dev/null)" ]; then
            echo "$_s" > "$STATE/rules.bad"
            wlog WARN "rules check: IPv4 $_h4 of $_w4, IPv6 $_h6 of $_w6 - present: $("$IP" rule 2>/dev/null | grep -E '^50[0-9][0-9]:' | tr -s '\t ' ' ' | tr '\n' ';') wanted: $(grep '^-4 ' "$STATE/rules.want" | sed 's/^-4 rule add //' | tr '\n' ';')"
        fi
    fi
    unset _w4 _w6 _h4 _h6 _s
    return $_rc
}

# fast_capture LINE - called by the watchdog the moment netd adds a network
# (a "16000: ... fwmark <mark>/<mask> ... lookup <table>" line from ip
# monitor), before any tick and without waiting for the lock: a network that
# is not a carrier service one goes through the tunnel at once, with the same
# exceptions as above. The lines go to $STATE/rules.fast and rules.dirty
# makes the next tick check the network with dumpsys and keep or remove
# them. Only while the tunnel captures traffic (rules.key field 5 = 1).
fast_capture() {
    case "$1" in Deleted*|*uidrange*|*local_network*) return 0 ;; esac
    _k=$(cat "$STATE/rules.key" 2>/dev/null)
    [ "$(echo "$_k" | cut -d'|' -f5)" = 1 ] || return 0
    _m=$(echo "$1" | sed -n 's/.* fwmark \(0x[0-9a-f]*\)\/.*/\1/p')
    _t=$(tbl_num "$(echo "$1" | awk '{ print $NF }')")
    [ -n "$_m" ] && [ -n "$_t" ] || return 0
    [ $(( (_m >> 18) & 3 )) -ge 2 ] && return 0                  # carrier service network
    _n=$(printf '0x%x' $(( _m & 0xffff )))
    [ "$_n" = "$(echo "$_k" | cut -d'|' -f2)" ] && return 0      # the default network: 5021
    if [ "$(echo "$_k" | cut -d'|' -f7)" = 1 ]; then _v6="lookup $TABLE"; else _v6=unreachable; fi
    _f="$STATE/fast.$$"
    {
        echo "-4 rule add pref 5022 iif lo fwmark $_n/0xffff lookup $TABLE"
        echo "-6 rule add pref 5022 iif lo fwmark $_n/0xffff $_v6"
        # its table by number only (see rules_want)
        case "$_t" in *[!0-9]*) : ;; *)
        for fam in -4 -6; do
            echo "$fam rule add pref 5013 iif lo fwmark $_n/0xffff lookup $_t suppress_prefixlength 0"
            for _u in $(cat "$STATE/exempt_uids" 2>/dev/null || echo "$NETSTACK_UID"); do
                echo "$fam rule add pref 5014 iif lo fwmark $_n/0xffff uidrange $_u-$_u lookup $_t"
            done
        done ;;
        esac
    } > "$_f"
    ip_batch "$_f"
    cat "$_f" >> "$STATE/rules.fast"
    rm -f "$_f"
    : > "$STATE/rules.dirty"
    unset _k _m _t _n _v6 _u _f
}

# rules_sig - our rules and routes as they are now, to notice a change made by
# someone else. Tables by number: `ip` prints a table's name only while it is
# in rt_tables, and netd drops an interface's name as its network goes - the
# same rule then read "lookup 1028" instead of "lookup wlan0" and was
# reported as changed by someone else.
rules_sig() {
    { "$IP" rule 2>/dev/null; "$IP" -6 rule 2>/dev/null; } | grep -E '^50[0-9][0-9]:' | awk -v rt="$RT_TABLES" '
        BEGIN { while ((getline l < rt) > 0) { split(l, f, /[ \t]+/); if (f[1] ~ /^[0-9]+$/ && f[2] != "") n[f[2]] = f[1] } }
        { for (i = 1; i < NF; i++) if ($i == "lookup" && ($(i + 1) in n)) $(i + 1) = n[$(i + 1)]; $1 = $1; print }'
    "$IP" route show table "$TABLE" 2>/dev/null
    "$IP" -6 route show table "$TABLE" 2>/dev/null
}

routes_ensure() {
    r=$("$IP" route show table "$TABLE" 2>/dev/null)
    case "$r" in *"dev $IFACE"*) : ;; *) "$IP" route replace default dev "$IFACE" table "$TABLE" 2>/dev/null ;; esac
    case "$r" in *unreachable*) : ;; *) "$IP" route replace unreachable default metric 4096 table "$TABLE" 2>/dev/null ;; esac
}

# resolve_host NAME -> first IPv4. Plain DNS to Cloudflare, then Google, sent
# around the tunnel for a moment (rule 5001): the tunnel is not up yet, and
# these are the resolvers DNSCrypt Proxy lets root query directly (its
# bootstrap exemption, 2.1.20-r4+). Quad9 was used up to 2.7; it stops
# serving some countries. DNSCrypt Proxy before 2.1.20-r4 (versionCode 54)
# exempts only Quad9 - with such a version installed and enabled Quad9 is
# asked first (a query to the others would go into DNSCrypt, whose upstream
# is in the tunnel that is not up yet).
RESOLVERS="1.1.1.1 1.0.0.1 8.8.8.8"
RESOLVERS_OLD="9.9.9.9 149.112.112.112"
resolvers_now() {
    _rd="${WGS_MODULES:-/data/adb/modules}/dnscrypt-proxy-android"
    _rc=""
    if [ -f "$_rd/module.prop" ] && [ ! -f "$_rd/disable" ] && [ ! -f "$_rd/remove" ]; then
        _rc=$(sed -n 's/^versionCode=//p' "$_rd/module.prop" 2>/dev/null | head -n 1)
    fi
    case "$_rc" in
        ''|*[!0-9]*) echo "$RESOLVERS" ;;
        *) if [ "$_rc" -lt 54 ]; then echo "$RESOLVERS_OLD $RESOLVERS"; else echo "$RESOLVERS"; fi ;;
    esac
    unset _rd _rc
}
# A round of lookups runs under the lock, which ctl.sh waits 20 s for: it
# gets RESOLVE_ROUND s, 6 s per resolver for three of them, shared out when
# there are more (five with an old DNSCrypt Proxy: 3 s each)
RESOLVE_ROUND=18
# resolve_bad WHY - no lookup can run at all: said once in the log
# ($STATE/resolve.bad holds the reason; teardown and boot remove it)
resolve_bad() {
    [ "$(cat "$STATE/resolve.bad" 2>/dev/null)" = "$1" ] && return 0
    printf '%s\n' "$1" > "$STATE/resolve.bad"
    wlog WARN "host names cannot be looked up: $1 - a tunnel with a host-name server cannot connect (write the server's address in its Endpoint instead)"
}
resolve_host() {
    [ -n "$DEF" ] || return 1
    [ -x "$BB" ] || { resolve_bad "no busybox of the root manager ($BB)"; return 1; }
    _rs=$(resolvers_now); _rn=0
    for srv in $_rs; do _rn=$((_rn + 1)); done
    _rt=$(( RESOLVE_ROUND / (_rn > 0 ? _rn : 1) )); [ "$_rt" -le 6 ] || _rt=6; [ "$_rt" -ge 1 ] || _rt=1
    for srv in $_rs; do
        # only root's DNS query (uid 0, port 53) goes around the tunnel: an
        # app talking to the same address (1.1.1.1 and 8.8.8.8 are DoT / DoH
        # servers too) stays in it meanwhile. An ip that does not know
        # "dport" in a rule: by uid only; none of both: every packet to the
        # resolver, as up to 2.8
        "$IP" rule add pref 5001 iif lo to "$srv/32" uidrange 0-0 dport 53 lookup "$DEFN" 2>/dev/null ||
            "$IP" rule add pref 5001 iif lo to "$srv/32" uidrange 0-0 lookup "$DEFN" 2>/dev/null ||
            "$IP" rule add pref 5001 iif lo to "$srv/32" lookup "$DEFN" 2>/dev/null
        out=$("$BB" timeout "$_rt" "$BB" nslookup "$1" "$srv" 2>/dev/null); _rr=$?
        while "$IP" rule del pref 5001 2>/dev/null; do :; done
        # 127: the busybox has no timeout or no nslookup applet (a lookup
        # that ran gives 0, 1, or 143 when timeout stopped it)
        if [ "$_rr" = 127 ]; then
            resolve_bad "the root manager's busybox ($BB) has no timeout or nslookup"
            unset _rs _rn _rt _rr; return 1
        fi
        rm -f "$STATE/resolve.bad"
        a=$(printf '%s\n' "$out" | awk '
            /^Name:/ { n = 1; next }
            n { for (i = 1; i <= NF; i++) { f = $i; sub(/:53$/, "", f)
                if (f ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) { print f; exit } } }')
        # a dotted token that is no address (a CNAME to 999.999.999.999 in an
        # A reply) would become the endpoint of rule 5000 and setconf
        ipv4_ok "$a" && { echo "$a"; unset _rs _rn _rt _rr; return 0; }
    done
    unset _rs _rn _rt _rr
    return 1
}

# Tunnel DNS. Android sends DNS to the resolvers of the network it is on.
# On mobile data those are the carrier's: rule 5021 sends the query into the
# tunnel, and a carrier's resolvers answer only their own subscribers, not
# the VPN server - every name lookup would time out while the tunnel is up.
# So app DNS (port 53) that the routing already sends INTO the tunnel (-o
# wgs0) goes to the tunnel's DNS instead: the first IPv4 server of the
# config's DNS line (the first IPv6 one while the tunnel carries IPv6).
# A DNS line with several IPv4 servers: the active one starts as the first;
# when it stops answering the next one takes over (sh/recover.sh
# dns_fo_check writes $STATE/dns_srv, dns_active reads it). The chain then
# starts with a RETURN for every listed server, so the check's question to
# one of them is not sent to the active one.
# Only -o wgs0, on purpose:
# - Android's network check and the captive portal login are routed on
#   their own network (5014), never into wgs0, so they keep the network's
#   DNS. (iptables cannot tell them apart by uid: netd sends every app's DNS
#   as uid 0 - measured on the phone. Routing sees the real uid.)
# - carrier service networks (IMS, MMS) are not captured, never wgs0.
# - a resolver on the Wi-Fi LAN (the router) stays local (5012), as before;
#   the source address of a redirected query is already the tunnel's own.
# - local resolvers (127/8, DNSCrypt Proxy) are not wgs0.
# Nothing is done while DNSCrypt Proxy takes the phone's DNS (its nat OUTPUT
# DNAT to 127.x, the same check VPN Hotspot uses): it answers DNS itself and
# its own queries already go through the tunnel. When it is paused or in
# failsafe its DNAT is gone and the tunnel's DNS takes over.
# Every read is iptables-save (no xtables lock: wg-quick and other modules
# fail while someone holds it); iptables is called only to change rules.
#
# LAN DNS through the tunnel (setting LANDNS=1, off by default; IPv4): the
# router of a Wi-Fi sees every name the phone looks up, because its resolver
# is on the LAN and stays local (5012). With the setting on, and only while
# the tunnel is up (it answers), DNS that leaves through the interface of a
# captured network (the default one and every other validated network that
# goes through the tunnel; netd names a network's table after its interface)
# goes to the tunnel's DNS too. Such a query was routed to the LAN, so it
# carries the LAN source address: after the redirect it is routed again,
# into wgs0, and nat POSTROUTING (chain wgs_dnss) gives it the tunnel's own
# address, the only source the tunnel's server accepts. The chain then is:
#   -d 127.0.0.0/8, -d <every listed tunnel DNS>   RETURN
#   mark of every network that stays outside RETURN (carrier service
#                                            networks, also when they share
#                                            an interface)
#   -o wgs0 udp/tcp 53                       DNAT (as without the setting)
#   mark of every network Android is still checking          RETURN
#   -d <resolvers of the endpoint lookup>    RETURN (resolve_host, 5001)
#   -o <interface> udp/tcp 53                DNAT, per captured network
# Not while the tunnel is connecting or down, also with the kill switch on:
# the network's resolver has to stay reachable then, or Android could not
# find a login page (hotel, airport) - its check cannot be told apart here
# (netd sends every DNS query as uid 0), so while the tunnel is up its
# lookups go to the tunnel's DNS as well. The IPv4 re-route after the
# redirect does not look at the uid, so they do arrive there. The IPv6 one
# does (measured), a redirected lookup of Android's check would leave on the
# network and be lost; and an IPv4-only tunnel has no IPv6 DNS at all. So
# IPv6 DNS to a resolver on the LAN is refused instead (dnsb_sync).
IPT="${WGS_IPT:-/system/bin/iptables}"
IPT6="${WGS_IPT6:-/system/bin/ip6tables}"
IPTS="${WGS_IPTS:-/system/bin/iptables-save}"
IPTS6="${WGS_IPTS6:-/system/bin/ip6tables-save}"
DNSCHAIN=wgs_dns
DNSSNAT=wgs_dnss    # nat POSTROUTING, only with LAN DNS through the tunnel; removed otherwise
# while the chains are rebuilt, a copy of the new rules under these names
# takes the DNS (_dns_sync); gone again once the chains are back
DNSCOPY=wgs_dns_n
DNSSCOPY=wgs_dnss_n

# _nat_dump SAVE TOOL - the nat table as "-A ..." lines (iptables-save, else -S)
_nat_dump() { "$1" -t nat 2>/dev/null || "$2" -w -t nat -S 2>/dev/null; }
# _nat_has DUMP CHAIN - the chain exists
_nat_has() { printf '%s\n' "$1" | grep -qE "^(:$2 |-N $2\$)"; }
# _nat_cnt DUMP TEXT - number of lines containing TEXT
_nat_cnt() { printf '%s\n' "$1" | grep -cF -e "$2"; }
# dnsc_dnat DUMP - DNSCrypt Proxy (or another local resolver) takes the phone's DNS
dnsc_dnat() { printf '%s\n' "$1" | grep -E '^-A OUTPUT ' | grep -F -e '--dport 53' | grep -qF -e '-j DNAT --to-destination 127.'; }
# dns_dnat_to SERVER - DNAT target (IPv6 in brackets)
dns_dnat_to() { case "$1" in *:*) echo "[$1]:53" ;; *) echo "$1:53" ;; esac; }

dns_present() { [ -f "$STATE/dns.want" ] || [ -f "$STATE/dns6.want" ] || [ -f "$STATE/dns6b.want" ]; }
dns_del() {
    _dns_del "$IPT" "$IPTS" dns
    # IPv6: only when it was set up (no ip6tables-save on every teardown)
    [ -f "$STATE/dns6.want" ] && _dns_del "$IPT6" "$IPTS6" dns6
    [ -f "$STATE/dns6b.want" ] && dnsb_del
    return 0
}
_dns_del() {  # _dns_del TOOL SAVE STATENAME [DUMP [keep]] - keep: STATENAME.want stays
    _dd=${4-$(_nat_dump "$2" "$1")}
    _dj=$(_nat_cnt "$_dd" "-A OUTPUT -j $DNSCHAIN")
    while [ "${_dj:-0}" -gt 0 ]; do "$1" -w -t nat -D OUTPUT -j "$DNSCHAIN" 2>/dev/null || break; _dj=$((_dj - 1)); done
    _nat_has "$_dd" "$DNSCHAIN" && { "$1" -w -t nat -F "$DNSCHAIN" 2>/dev/null; "$1" -w -t nat -X "$DNSCHAIN" 2>/dev/null; }
    _dj=$(_nat_cnt "$_dd" "-A POSTROUTING -j $DNSSNAT")
    while [ "${_dj:-0}" -gt 0 ]; do "$1" -w -t nat -D POSTROUTING -j "$DNSSNAT" 2>/dev/null || break; _dj=$((_dj - 1)); done
    _nat_has "$_dd" "$DNSSNAT" && { "$1" -w -t nat -F "$DNSSNAT" 2>/dev/null; "$1" -w -t nat -X "$DNSSNAT" 2>/dev/null; }
    _dns_copy_del "$1" "$_dd"
    [ "$5" = keep ] || rm -f "$STATE/$3.want"
    unset _dd _dj
}
# _dns_copy_del TOOL DUMP - the rebuild's copy (DNSCOPY / DNSSCOPY), when
# DUMP lists it: also one a killed rebuild left
_dns_copy_del() {
    if _nat_has "$2" "$DNSCOPY"; then
        while "$1" -w -t nat -D OUTPUT -j "$DNSCOPY" 2>/dev/null; do :; done
        "$1" -w -t nat -F "$DNSCOPY" 2>/dev/null; "$1" -w -t nat -X "$DNSCOPY" 2>/dev/null
    fi
    if _nat_has "$2" "$DNSSCOPY"; then
        while "$1" -w -t nat -D POSTROUTING -j "$DNSSCOPY" 2>/dev/null; do :; done
        "$1" -w -t nat -F "$DNSSCOPY" 2>/dev/null; "$1" -w -t nat -X "$DNSSCOPY" 2>/dev/null
    fi
}
# _dns_to DUMP SERVER - the DNAT target of our rules as the kernel prints
# it: SERVER:53 for IPv4; for IPv6 the address in ip6tables' own short form
# ("FD00:0:0:0::53" in a config is listed as [fd00::53]:53 - compared with
# the config's text the chain would never be found right). Nothing when the
# rules do not all name one target, or an IPv4 one is not SERVER's.
_dns_to() {
    _ot=$(printf '%s\n' "$1" | sed -n "s/^-A $DNSCHAIN -o $IFACE .*--dport 53 .*--to-destination \\([^ ]*\\)\$/\\1/p" | sort -u)
    case "$2" in
        *:*) case "$_ot" in "["*"]:53") [ "$(printf '%s\n' "$_ot" | grep -c .)" = 1 ] || _ot="" ;; *) _ot="" ;; esac ;;
        *) [ "$_ot" = "$2:53" ] || _ot="" ;;
    esac
    echo "$_ot"; unset _ot
}
# dns_lan - LAN DNS through the tunnel: which interfaces and marks. Sets
#   DNS_LAN   key of the whole layout, empty = nothing to redirect
#   DNS_OIFS  interfaces of the captured networks (class default / tunnel)
#   DNS_OUT   netId marks of the networks that stay outside
#   DNS_CHK   netId marks of the networks Android is still checking
#   DNS_RES   resolvers of the endpoint lookup
# and adds the rules this needs to DNS_ND / DNS_NR (number of DNAT / RETURN
# rules of the chain, started by dns_ensure).
# From $STATE/nets (nets_classify: "<netId> <table> <class> <number>"). A
# table without its name yet (netd adds it to rt_tables a moment after the
# network's rules, see tbl_num) is left out; the name is part of the key, so
# the chain is rebuilt once it is there.
dns_lan() {
    DNS_LAN=""; DNS_OIFS=""; DNS_OUT=""; DNS_CHK=""; DNS_RES=""
    [ -n "$DEF" ] || return 0
    _nd=0; _nr=1    # RETURN: loopback
    _oifs=$IFS; IFS='
'
    for _l in $(tail -n +3 "$STATE/nets" 2>/dev/null); do
        IFS=' '; set -- $_l; IFS='
'
        case "$3" in
            default|tunnel)
                case "$2" in ""|"$IFACE"|*[!A-Za-z0-9._-]*) continue ;; *[!0-9]*) : ;; *) continue ;; esac
                case " $DNS_OIFS " in *" $2 "*) : ;; *) DNS_OIFS="$DNS_OIFS${DNS_OIFS:+ }$2"; _nd=$((_nd + 2)) ;; esac ;;
            outside) case "$1" in 0x*[!0-9a-fx]*) : ;; 0x?*) DNS_OUT="$DNS_OUT${DNS_OUT:+ }$1"; _nr=$((_nr + 1)) ;; esac ;;
            checking) case "$1" in 0x*[!0-9a-fx]*) : ;; 0x?*) DNS_CHK="$DNS_CHK${DNS_CHK:+ }$1"; _nr=$((_nr + 1)) ;; esac ;;
        esac
    done
    IFS=$_oifs
    if [ -n "$DNS_OIFS" ]; then
        DNS_RES=$(resolvers_now)
        for _l in $DNS_RES; do _nr=$((_nr + 1)); done
        DNS_ND=$((DNS_ND + _nd)); DNS_NR=$((DNS_NR + _nr))
        DNS_LAN="lan ${T_ADDR%/*}|$DNS_OIFS|$DNS_OUT|$DNS_CHK|$DNS_RES"
    fi
    unset _l _oifs _nd _nr
}
# dns_active "SERVERS" LOADED - the active one of the DNS line's IPv4
# servers: the first, or the one dns_fo_check switched to for this tunnel
# load ($STATE/dns_srv: the server, then $STATE/loaded as it was then - a
# result that arrives after another tunnel was loaded is not used)
dns_active() {
    _da=$(sed -n 1p "$STATE/dns_srv" 2>/dev/null)
    if [ -n "$_da" ] && [ "$(sed -n 2p "$STATE/dns_srv" 2>/dev/null)" = "$2" ]; then
        case " $1 " in *" $_da "*) echo "$_da"; unset _da; return 0 ;; esac
    fi
    unset _da
    echo "${1%% *}"
}
# _dns_ok DUMP TARGET [EXTRA] - our chain is exactly what it should be: one
# jump from OUTPUT, the two rules for wgs0 and nothing else, no SNAT chain.
# With EXTRA (dns_ensure's DNS_KEY: several servers and / or LAN DNS): the
# DNS_ND DNAT rules, all to TARGET, the DNS_NR RETURN rules, and with LAN
# DNS in POSTROUTING one jump to the two SNAT rules to the tunnel's own
# address. Counted as the kernel prints the rules (TARGET is read back from
# it), last words compared whole: a rule to 10.2.0.20 is not one to 10.2.0.2.
_dns_ok() {
    [ -n "$2" ] || return 1
    _ow="1 2 2 2 0 0 0 0"
    if [ -n "$3" ]; then
        _ow="1 $((DNS_ND + DNS_NR)) $DNS_ND 2 $DNS_NR"
        if [ -n "$DNS_LAN" ]; then _ow="$_ow 1 2 2"; else _ow="$_ow 0 0 0"; fi
    fi
    _oh=$(printf '%s\n' "$1" | awk -v c="$DNSCHAIN" -v s="$DNSSNAT" -v o=" -o $IFACE " -v t="$2" -v a="${T_ADDR%/*}" '
        $1 != "-A" { next }
        NF == 4 && $3 == "-j" && $2 == "OUTPUT" && $4 == c { j++ }
        NF == 4 && $3 == "-j" && $2 == "POSTROUTING" && $4 == s { pj++ }
        $2 == c {
            n++
            if ($NF == "RETURN" && $(NF - 1) == "-j") r++
            else if ($NF == t && $(NF - 1) == "--to-destination" && $(NF - 2) == "DNAT" && index($0, " --dport 53 ") && index($0, " -o ")) { d++; if (index($0, o)) w++ }
        }
        $2 == s { sn++; if ($NF == a && $(NF - 1) == "--to-source" && $(NF - 2) == "SNAT" && index($0, " --dport 53 ") && index($0, o)) ss++ }
        END { print j + 0, n + 0, d + 0, w + 0, r + 0, pj + 0, sn + 0, ss + 0 }')
    [ "$_oh" = "$_ow" ]; _or=$?
    unset _ow _oh
    return $_or
}
# _dns_apply TOOL SERVER [EXTRA] - fills the chain; with EXTRA (DNS_KEY) the
# RETURN rules for DNS_TOP first, and with LAN DNS (DNS_LAN) the layout
# described above, the SNAT chain before everything else
_dns_apply() {
    "$1" -w -t nat -N "$DNSCHAIN" 2>/dev/null || "$1" -w -t nat -F "$DNSCHAIN" 2>/dev/null
    _at=$(dns_dnat_to "$2"); _al=""
    [ -n "$3" ] && _al=$DNS_LAN
    if [ -n "$_al" ]; then
        _aa=${T_ADDR%/*}
        "$1" -w -t nat -N "$DNSSNAT" 2>/dev/null || "$1" -w -t nat -F "$DNSSNAT" 2>/dev/null
        for _p in udp tcp; do
            "$1" -w -t nat -A "$DNSSNAT" -o "$IFACE" -d "$2" -p "$_p" --dport 53 ! -s "$_aa" -j SNAT --to-source "$_aa" 2>/dev/null
        done
        "$1" -w -t nat -A POSTROUTING -j "$DNSSNAT" 2>/dev/null
        "$1" -w -t nat -A "$DNSCHAIN" -d 127.0.0.0/8 -j RETURN 2>/dev/null
    fi
    if [ -n "$3" ]; then
        for _d in $DNS_TOP; do
            "$1" -w -t nat -A "$DNSCHAIN" -d "$_d" -j RETURN 2>/dev/null
        done
    fi
    if [ -n "$_al" ]; then
        for _m in $DNS_OUT; do
            "$1" -w -t nat -A "$DNSCHAIN" -m mark --mark "$_m/0xffff" -j RETURN 2>/dev/null
        done
    fi
    for _p in udp tcp; do
        "$1" -w -t nat -A "$DNSCHAIN" -o "$IFACE" -p "$_p" --dport 53 -j DNAT --to-destination "$_at" 2>/dev/null
    done
    if [ -n "$_al" ]; then
        for _m in $DNS_CHK; do
            "$1" -w -t nat -A "$DNSCHAIN" -m mark --mark "$_m/0xffff" -j RETURN 2>/dev/null
        done
        for _d in $DNS_RES; do
            "$1" -w -t nat -A "$DNSCHAIN" -d "$_d" -j RETURN 2>/dev/null
        done
        for _d in $DNS_OIFS; do
            for _p in udp tcp; do
                "$1" -w -t nat -A "$DNSCHAIN" -o "$_d" -p "$_p" --dport 53 -j DNAT --to-destination "$_at" 2>/dev/null
            done
        done
    fi
    unset _p _at _aa _al _d _m
}

# dns_ensure CAPTURE - sets ST_DNS (tunnel | dnscrypt | network), ST_DNS_SERVER
# and ST_DNS_LAN (the interfaces whose DNS goes to the tunnel's DNS as well)
dns_ensure() {
    _d4=$(_nat_dump "$IPTS" "$IPT")
    _w4=""; _w6=""; DNS_LAN=""; DNS_TOP=""; DNS_KEY=""; DNS_ND=2; DNS_NR=0
    if dnsc_dnat "$_d4"; then ST_DNS=dnscrypt
    else
        ST_DNS=network
        [ "$1" = 1 ] && [ -n "$T_DNS" ] && _w4=$T_DNS
        [ -n "$_w4" ] && [ "$V6ON" = 1 ] && [ -n "$T_DNS6" ] && _w6=$T_DNS6
        if [ -n "$_w4" ]; then
            # several IPv4 servers: the active one, every listed one RETURN
            case "$T_DNSALL" in *" "*) _w4=$(dns_active "$T_DNSALL" "$(cat "$STATE/loaded" 2>/dev/null)"); DNS_TOP=$T_DNSALL; DNS_KEY="srv $T_DNSALL" ;; esac
            [ "$S_LANDNS" = 1 ] && [ "$ST_STATE" = up ] && dns_lan
            if [ -n "$DNS_LAN" ]; then [ -n "$DNS_TOP" ] || DNS_TOP=$_w4; DNS_KEY="${DNS_KEY:+$DNS_KEY|}$DNS_LAN"; fi
            for _s in $DNS_TOP; do DNS_NR=$((DNS_NR + 1)); done
            unset _s
        fi
    fi
    _dns_sync "$IPT" "$IPTS" dns "$_w4" "$_d4" "" "$DNS_KEY" && [ -n "$_w4" ] && { ST_DNS=tunnel; ST_DNS_SERVER=$_w4; [ -n "$DNS_LAN" ] && ST_DNS_LAN=$DNS_OIFS; }
    if [ -n "$ST_DNS_LAN" ]; then dnsb_sync "$DNS_OIFS|$DNS_OUT|$DNS_CHK"; else dnsb_sync ""; fi
    if [ -n "$_w6" ] || [ -f "$STATE/dns6.want" ]; then
        _dns_sync "$IPT6" "$IPTS6" dns6 "$_w6" "$(_nat_dump "$IPTS6" "$IPT6")" " for IPv6" &&
            [ -n "$_w6" ] && [ "$ST_DNS" = tunnel ] && ST_DNS_SERVER="$ST_DNS_SERVER $_w6"
    fi
    unset _d4 _w4 _w6
}
# _dns_sync TOOL SAVE STATENAME SERVER DUMP LABEL [EXTRA] - 0 when the state is as wanted
_dns_sync() {
    _x=$1; _s=$2; _n=$3; _t=$4; _du=$5; _w=$6; _lk=$7
    if [ -z "$_t" ]; then
        rm -f "$STATE/$_n.bad"
        if [ -f "$STATE/$_n.want" ] || _nat_has "$_du" "$DNSCHAIN" || _nat_has "$_du" "$DNSSNAT" || _nat_has "$_du" "$DNSCOPY" || _nat_has "$_du" "$DNSSCOPY"; then
            [ -f "$STATE/$_n.want" ] && wlog INFO "DNS$_w: left to $( [ "$ST_DNS" = dnscrypt ] && echo 'DNSCrypt Proxy' || echo 'the network')"
            _dns_del "$_x" "$_s" "$_n" "$_du"
        fi
        unset _x _s _n _t _du _w _lk; return 0
    fi
    # $STATE/<name>.want: the server as the config has it (with several
    # servers and / or LAN DNS through the tunnel: and "|" + DNS_KEY), then
    # the DNAT target as the kernel printed it when the chain was set up
    # a copy left by a rebuild that was killed (see below) goes first: the
    # check for "as wanted" does not see it
    if _nat_has "$_du" "$DNSCOPY" || _nat_has "$_du" "$DNSSCOPY"; then
        _dns_copy_del "$_x" "$_du"; _du=$(_nat_dump "$_s" "$_x")
    fi
    _k=$_t${_lk:+|$_lk}
    _old=$(sed -n 1p "$STATE/$_n.want" 2>/dev/null)
    if [ "$_old" = "$_k" ] && _dns_ok "$_du" "$(sed -n 2p "$STATE/$_n.want" 2>/dev/null)" "$_lk"; then unset _x _s _n _t _du _w _lk _k _old; return 0; fi
    # something is off (new server, other networks, or rules changed by
    # someone else): rebuild. While our chain is there, the new rules go in
    # first as a copy under other names, its jump after ours: from the
    # moment our chain is deleted until its new jump is in, DNS would go
    # where the routing sends it (with LAN DNS through the tunnel: to the
    # router). The copy goes once the chain is back.
    # <name>.want is there for the whole rebuild (it says that chains of ours
    # may exist: dns_present, dns_del's IPv6 half and the cleanup above look
    # only at it): a rebuild killed midway leaves no chain nothing removes.
    # Its key stays the old one (or empty): the next tick checks the chain.
    [ -f "$STATE/$_n.want" ] || : > "$STATE/$_n.want"
    _cp=0
    if _nat_has "$_du" "$DNSCHAIN"; then
        _cp=1; _oc=$DNSCHAIN; _os=$DNSSNAT; DNSCHAIN=$DNSCOPY; DNSSNAT=$DNSSCOPY
        _dns_apply "$_x" "$_t" "$_lk"
        "$_x" -w -t nat -A OUTPUT -j "$DNSCHAIN" 2>/dev/null
        DNSCHAIN=$_oc; DNSSNAT=$_os
    fi
    _dns_del "$_x" "$_s" "$_n" "$_du" keep
    _dns_apply "$_x" "$_t" "$_lk"
    "$_x" -w -t nat -A OUTPUT -j "$DNSCHAIN" 2>/dev/null
    _du=$(_nat_dump "$_s" "$_x")
    [ "$_cp" = 1 ] && { _dns_copy_del "$_x" "$_du"; _du=$(_nat_dump "$_s" "$_x"); }
    _to=$(_dns_to "$_du" "$_t")
    if _dns_ok "$_du" "$_to" "$_lk"; then
        printf '%s\n%s\n' "$_k" "$_to" > "$STATE/$_n.want"; rm -f "$STATE/$_n.bad"
        if [ "$_old" = "$_k" ]; then wlog WARN "DNS$_w: the redirect to the tunnel's DNS was changed by someone else - repaired"
        elif [ "${_old%%"|"*}" != "$_t" ]; then wlog INFO "DNS: apps use the tunnel's DNS $_t$_w"; fi
        # the LAN part of the old and the new layout ("|lan ..." of the key;
        # the "|" quoted: mksh reads a bare one in a pattern as "or")
        _ol=""; case "$_old" in *"|lan "*) _ol=${_old#*"|lan "} ;; esac
        _nl=""; case "$_k" in *"|lan "*) _nl=${_k#*"|lan "} ;; esac
        if [ -n "$_nl" ]; then
            [ "$_old" = "$_k" ] || wlog INFO "DNS: LAN DNS through the tunnel too - DNS leaving through $(echo "$DNS_OIFS" | sed 's/ /, /g') goes to $_t"
        elif [ -n "$_ol" ] && [ "${_old%%"|"*}" = "$_t" ]; then
            wlog INFO "DNS: LAN DNS left to the network again - only DNS routed into the tunnel goes to $_t"
        fi
        _r=0
    else
        _dns_del "$_x" "$_s" "$_n"
        if [ "$_k" != "$(cat "$STATE/$_n.bad" 2>/dev/null)" ]; then
            echo "$_k" > "$STATE/$_n.bad"
            wlog WARN "DNS: could not send DNS$_w to $_t (${_x##*/}) - apps keep the network's resolvers"
        fi
        _r=1
    fi
    unset _x _s _n _t _du _w _lk _k _old _to _ol _nl _cp _oc _os
    return $_r
}

# IPv6 DNS to the LAN while LAN DNS goes through the tunnel (ST_DNS_LAN):
# it cannot be sent to the tunnel's DNS (see above), so it is refused -
# filter OUTPUT, its first rule a jump to our chain: -o <interface of every
# captured network> udp/tcp 53 REJECT. The resolver gets "port unreachable"
# at once and asks the network's next server, the IPv4 one, which goes to
# the tunnel's DNS. Left alone like by the IPv4 chain: networks that stay
# outside and those Android is still checking (their marks RETURN first).
# A Wi-Fi whose only resolvers are reached over IPv6 has no plain DNS then.
# A new layout (or a chain changed by someone else): the new chain, under
# the other of the two names, and its jump go in before the old ones go -
# no lookup gets through meanwhile. $STATE/dns6b.want: the chain in use,
# then the layout; there from before the first chain is made until the
# last one is gone.
DNSB=wgs_dnsb
DNSB2=wgs_dnsb_n
_dnsb_dump() { "$IPTS6" -t filter 2>/dev/null || "$IPT6" -w -t filter -S 2>/dev/null; }
# _dnsb_rm DUMP CHAIN - the chain and its jumps, when DUMP lists it
_dnsb_rm() {
    _nat_has "$1" "$2" || return 0
    while "$IPT6" -w -t filter -D OUTPUT -j "$2" 2>/dev/null; do :; done
    "$IPT6" -w -t filter -F "$2" 2>/dev/null; "$IPT6" -w -t filter -X "$2" 2>/dev/null
}
dnsb_del() {
    _bd=$(_dnsb_dump); _dnsb_rm "$_bd" "$DNSB"; _dnsb_rm "$_bd" "$DNSB2"
    rm -f "$STATE/dns6b.want"; unset _bd
}
# _dnsb_ok DUMP CHAIN - one jump to CHAIN, none to the other name, CHAIN
# holds the RETURN rules of DNS_OUT / DNS_CHK and the REJECT rules of DNS_OIFS
_dnsb_ok() {
    [ -n "$2" ] || return 1
    _ow=0; for _m in $DNS_OUT $DNS_CHK; do _ow=$((_ow + 1)); done
    _ow="1 0 $_ow"; _oc=0
    for _d in $DNS_OIFS; do _oc=$((_oc + 2)); done
    _ow="$_ow $_oc"
    _oh=$(printf '%s\n' "$1" | awk -v c="$2" -v a="$DNSB" -v b="$DNSB2" '
        $1 != "-A" { next }
        NF == 4 && $2 == "OUTPUT" && $3 == "-j" && $4 == c { j++; next }
        NF == 4 && $2 == "OUTPUT" && $3 == "-j" && ($4 == a || $4 == b) { x++; next }
        $2 == c && $NF == "RETURN" && index($0, " --mark ") { r++; next }
        $2 == c && index($0, " -j REJECT") && index($0, " --dport 53 ") && index($0, " -o ") { d++ }
        END { print j + 0, x + 0, r + 0, d + 0 }')
    [ "$_oh" = "$_ow" ]; _or=$?
    unset _ow _oh _oc _m _d
    return $_or
}
# dnsb_sync LAYOUT - the IPv6 DNS refusal as DNS_OIFS / DNS_OUT / DNS_CHK
# say (LAYOUT: their key), or none (empty)
dnsb_sync() {
    if [ -z "$1" ]; then
        [ -f "$STATE/dns6b.want" ] && dnsb_del
        rm -f "$STATE/dns6b.bad"; return 0
    fi
    _bd=$(_dnsb_dump)
    _bo=$(sed -n 1p "$STATE/dns6b.want" 2>/dev/null)
    if [ "$(sed -n 2p "$STATE/dns6b.want" 2>/dev/null)" = "$1" ] && _dnsb_ok "$_bd" "$_bo"; then unset _bd _bo; return 0; fi
    # the new chain takes the name that is not there (with both there - a
    # rebuild killed before the old one went - the other one than the
    # file's): never the only chain left, also when a killed rebuild left
    # the file naming one that is gone
    if _nat_has "$_bd" "$DNSB" && { ! _nat_has "$_bd" "$DNSB2" || [ "$_bo" = "$DNSB" ]; }; then _bn=$DNSB2; _bx=$DNSB; else _bn=$DNSB; _bx=$DNSB2; fi
    [ -f "$STATE/dns6b.want" ] || : > "$STATE/dns6b.want"
    _dnsb_rm "$_bd" "$_bn"
    "$IPT6" -w -t filter -N "$_bn" 2>/dev/null
    for _m in $DNS_OUT $DNS_CHK; do
        "$IPT6" -w -t filter -A "$_bn" -m mark --mark "$_m/0xffff" -j RETURN 2>/dev/null
    done
    for _d in $DNS_OIFS; do
        for _p in udp tcp; do
            "$IPT6" -w -t filter -A "$_bn" -o "$_d" -p "$_p" --dport 53 -j REJECT 2>/dev/null
        done
    done
    "$IPT6" -w -t filter -I OUTPUT -j "$_bn" 2>/dev/null
    _dnsb_rm "$_bd" "$_bx"
    if _dnsb_ok "$(_dnsb_dump)" "$_bn"; then
        [ -n "$_bo" ] || wlog INFO "DNS: IPv6 DNS leaving through $(echo "$DNS_OIFS" | sed 's/ /, /g') refused - the resolvers are asked over IPv4"
        printf '%s\n%s\n' "$_bn" "$1" > "$STATE/dns6b.want"; rm -f "$STATE/dns6b.bad"
    else
        dnsb_del
        if [ "$1" != "$(cat "$STATE/dns6b.bad" 2>/dev/null)" ]; then
            echo "$1" > "$STATE/dns6b.bad"
            wlog WARN "DNS: could not refuse IPv6 DNS leaving through $(echo "$DNS_OIFS" | sed 's/ /, /g') (${IPT6##*/}) - a resolver there reached over IPv6 sees lookups"
        fi
    fi
    unset _bd _bo _bn _bx _m _d _p
}

# boot guard (post-fs-data): block everything not bound to a network until the tunnel is up
boot_guard() {
    "$IP" route replace unreachable default metric 4096 table "$TABLE" 2>/dev/null
    "$IP" rule add pref 5020 iif lo fwmark 0x0/0x10000 lookup "$TABLE" 2>/dev/null
    "$IP" -6 rule add pref 5020 iif lo fwmark 0x0/0x10000 unreachable 2>/dev/null
}

iface_exists() { "$IP" link show "$IFACE" >/dev/null 2>&1; }

# type of the existing wgs0: the kernel's DEVTYPE (wireguard | amneziawg),
# else what we created it as (fake links in the harness have no DEVTYPE)
iface_kind() {
    _k=$(sed -n 's/^DEVTYPE=//p' "${WGS_SYSNET:-/sys/class/net}/$IFACE/uevent" 2>/dev/null)
    [ -n "$_k" ] || _k=$(cat "$STATE/iftype" 2>/dev/null)
    echo "$_k"; unset _k
}

anything_present() {
    iface_exists && return 0
    dns_present && return 0
    [ -n "$(rules_sig)" ]
}

teardown() {
    rules_del
    dns_del
    "$IP" route flush table "$TABLE" 2>/dev/null
    "$IP" -6 route flush table "$TABLE" 2>/dev/null
    "$IP" link del "$IFACE" 2>/dev/null
    rm -f "$STATE/dns.bad" "$STATE/dns6.bad" "$STATE/dns6b.bad" "$STATE/resolve.bad"
    rm -f "$STATE/loaded" "$STATE/tunnel.info" "$STATE/rules.key" "$STATE/rules.sig" "$STATE/up_since" "$STATE/resolved_at" "$STATE/iftype" "$STATE/last_nets" "$STATE/rules.want" "$STATE/rules.bad" "$STATE/rules.fast" "$STATE/rules.dirty" "$STATE/dead_at" "$STATE/live_probe_at" "$STATE/alive_at" "$STATE/live_paused" "$STATE/dns_srv" "$STATE/dns_fo_fail" "$STATE/suspended" "$STATE/resumed_at"
}

# error_blocks - state error, and the user wants the kill switch to hold
# then too (settings KILLSWITCH=1 and KS_ERROR=1; KS_ERROR is 0 by default:
# a tunnel that cannot be built = direct connection)
error_blocks() { [ "$ST_STATE" = error ] && [ "$S_KILLSWITCH" = 1 ] && [ "$S_KS_ERROR" = 1 ]; }

# error_block - the tunnel cannot be built (file missing or invalid, setconf
# failed, tool or kernel support missing) and error_blocks: traffic is
# blocked the way a down tunnel blocks it with the kill switch on - the
# unreachable route in table 51820, the capture rules 5020-5022 into it
# (IPv6: unreachable), the local rules 5010-5014 (LAN, hotspot, Android's
# network check and the login page stay as they are). There is no tunnel:
# no wgs0 (one left by the previous tunnel has that tunnel's keys and peer),
# no endpoint rule 5000 (also the one tunnel_ensure may just have added), no
# DNS redirect. Returns 2 at shutdown. Left again the usual ways: the next
# tick with a tunnel that can be built loads it; off, paused, an Android VPN
# or one of the two settings off = teardown.
error_block() {
    if iface_exists || [ -f "$STATE/loaded" ] || [ -f "$STATE/tunnel.info" ]; then
        # with wgs0 its routes go; the IPv6 unreachable default stays: until
        # rules_sync below makes 5020-5022 unreachable, IPv6 they take into
        # table 51820 would otherwise find it empty and go around (netd's rules)
        "$IP" link del "$IFACE" 2>/dev/null
        rm -f "$STATE/loaded" "$STATE/tunnel.info" "$STATE/up_since" "$STATE/resolved_at" "$STATE/iftype" "$STATE/dead_at" "$STATE/live_probe_at" "$STATE/alive_at" "$STATE/live_paused" "$STATE/dns_srv" "$STATE/dns_fo_fail"
    fi
    dns_present && dns_del
    rm -f "$STATE/dns.bad" "$STATE/dns6.bad" "$STATE/dns6b.bad"
    for _p in 5000 5001; do
        while "$IP" rule del pref "$_p" 2>/dev/null; do :; done
        while "$IP" -6 rule del pref "$_p" 2>/dev/null; do :; done
    done
    unset _p
    "$IP" route replace unreachable default metric 4096 table "$TABLE" 2>/dev/null
    T_EPIP=""; V6ON=0; ST_BLOCK=1
    nets_classify; ST_NETS=$NETS_ST
    rules_sync 1
}

# rules_sync CAPTURE - our rules are the ones rules_want gives for the
# networks as they are now; applied only when something changed (the
# networks, the endpoint, CAPTURE, or the rules themselves by someone else).
# Returns 2 at shutdown.
rules_sync() {
    gpay_rules "$1"
    key="$DEFN|$NID|$LOCALTN|$T_EPIP|$1|$(local_table)|$V6ON|$EXTRA|$(exempt_uids | tr -s ' ' ',')|$(printf '%s\n' "$GPAY_W" | cksum | cut -d' ' -f1)"
    oldkey=$(cat "$STATE/rules.key" 2>/dev/null)
    sig=$(rules_sig | cksum)
    if [ "$key" != "$oldkey" ] || [ "$sig" != "$(cat "$STATE/rules.sig" 2>/dev/null)" ] || [ -f "$STATE/rules.dirty" ]; then
        _fast=0; [ -f "$STATE/rules.dirty" ] && _fast=1
        shutting_down && return 2
        rules_apply "$1"
        echo "$key" > "$STATE/rules.key"
        rules_sig | cksum > "$STATE/rules.sig"
        _also=""; [ -n "$EXTRA" ] && _also=", also through the tunnel: $EXTRA_NAMES"
        if [ -z "$oldkey" ]; then
            wlog INFO "routing on: network ${DEF:-none} (netId ${NID:-none}), kill switch $S_KILLSWITCH, IPv6 $( [ "$V6ON" = 1 ] && echo 'through the tunnel' || echo blocked)$_also"
        elif [ "$key" != "$oldkey" ]; then
            wlog INFO "routing updated: network ${DEF:-none} (netId ${NID:-none}), capture $1, IPv6 $( [ "$V6ON" = 1 ] && echo tunnel || echo blocked)$_also"
        elif [ "$_fast" = 0 ]; then
            wlog WARN "routing rules were changed by someone else - repaired"
        fi
    fi
    return 0
}

# tunnel_ensure NAME - iface exists with the tunnel's type, carries NAME's
# keys/peer/address, is up. Sets T_ADDR T_EP T_EPIP T_EPHOST T_PORT T_MTU
# T_TYPE. Returns 1 with ERR set on a hard failure, 3 when a host-name
# endpoint cannot be resolved yet (retried).
tunnel_ensure() {
    name=$1; f=$(tun_file "$name"); ERR=""
    ck="$name $(cksum < "$f" 2>/dev/null | awk '{ print $1 }')"
    fresh=0
    if [ "$(cat "$STATE/loaded" 2>/dev/null)" != "$ck" ] || ! iface_exists; then
        tun_parse "$f" || { ERR="invalid_tunnel: $T_ERR"; return 1; }
        if [ "$T_TYPE" = amneziawg ] && [ "$FAKE_LINK" = 0 ] && ! awg_kernel_ok; then
            ERR=no_kernel_amneziawg; return 1
        fi
        # an IPv6 endpoint with IPv6 off for the phone (the kernel's switch, or
        # DNSCrypt Proxy's ipv4 mode) or on a network without IPv6: the server
        # cannot be reached at all
        case "$T_EPIP" in *:*) ep6_usable || { ERR=endpoint_needs_ipv6; return 1; } ;; esac
        # a link's type cannot change: WireGuard <-> AmneziaWG = new wgs0
        # (the unreachable route in table 51820 keeps the kill switch meanwhile)
        if iface_exists && [ "$(iface_kind)" != "$T_TYPE" ]; then
            "$IP" link del "$IFACE" 2>/dev/null
            wlog INFO "interface $IFACE recreated as $T_TYPE"
        fi
        if ! iface_exists; then
            "$IP" link add "$IFACE" type "$(link_type "$T_TYPE")" 2>/dev/null || {
                if [ "$T_TYPE" = amneziawg ]; then ERR=no_kernel_amneziawg; else ERR=no_kernel_wireguard; fi
                return 1; }
            echo "$T_TYPE" > "$STATE/iftype"
            rm -f "$STATE/loaded"; fresh=1
        fi
        if [ -n "$T_EPHOST" ]; then
            # not asked when a lookup failed earlier in this tick (reresolve,
            # then a recovery restart or switch): one failed round of up to
            # RESOLVE_ROUND s under the lock per tick, the next tick asks again
            if [ "$RES_FAILED" = 1 ] || ! T_EPIP=$(resolve_host "$T_EPHOST"); then
                RES_FAILED=1; ERR=resolving; T_EPIP=""; routes_ensure; return 3
            fi
            wlog INFO "endpoint $T_EPHOST is $T_EPIP"
            mono_now > "$STATE/resolved_at"
        fi
        ep_rule "$T_EPIP"
        if [ "$FAKE_LINK" = 0 ]; then
            tool=$(wg_tool "$T_TYPE"); tn=${tool##*/}
            [ -x "$tool" ] || { ERR="${tn}_tool_missing"; return 1; }
            sc="$STATE/setconf.$$"
            tun_setconf "$f" "$sc" "$( [ -n "$T_EPHOST" ] && echo "$T_EPIP:$T_PORT")"
            "$tool" setconf "$IFACE" "$sc" 2>"$STATE/wg.err"; rc=$?
            rm -f "$sc"
            if [ "$rc" != 0 ]; then
                # wg/awg quote the offending line between ` and ' - that can be a key: cut it
                e=$(sed "s/\`[^']*'/\`…'/g" "$STATE/wg.err" 2>/dev/null | tr '\n' ' ')
                wlog ERROR "$tn setconf ($name): ${e:-no message}"
                rm -f "$STATE/wg.err"
                ERR="${tn}_setconf_failed"; return 1
            fi
            rm -f "$STATE/wg.err"
        fi
        "$IP" addr flush dev "$IFACE" 2>/dev/null
        "$IP" addr add "$T_ADDR" dev "$IFACE" 2>/dev/null
        info_save
        rm -f "$STATE/dns_srv" "$STATE/dns_fo_fail"   # DNS: the first server again
        rm -f "$STATE/gpay_at"                         # Google Pay: look the addresses up again
        echo "$ck" > "$STATE/loaded"
        mono_now > "$STATE/up_since"
        live_reset   # liveness of the previous tunnel / interface does not count
        [ "$fresh" = 1 ] && wlog INFO "tunnel $name up (endpoint $T_EP, $T_TYPE)" || wlog INFO "tunnel $name loaded (endpoint $T_EP, $T_TYPE)"
    else
        { read -r T_ADDR; read -r T_EP; read -r T_EPIP; read -r T_MTU; read -r T_EPHOST; read -r T_PORT; read -r T_ADDR6; read -r T_V6; read -r T_TYPE; read -r T_DNS; read -r T_DNS6; read -r T_DNSALL; } 2>/dev/null < "$STATE/tunnel.info"
        [ -n "$T_TYPE" ] || T_TYPE=wireguard
        # loaded earlier: the network may have changed to one without IPv6
        case "$T_EPIP" in *:*) ep6_usable || { ERR=endpoint_needs_ipv6; return 1; } ;; esac
    fi
    case "$("$IP" link show "$IFACE" 2>/dev/null | head -n1)" in
        *",UP"*|*"<UP"*) : ;;
        *) "$IP" link set "$IFACE" mtu "${T_MTU:-1420}" up 2>/dev/null ;;
    esac
    routes_ensure
    v6_ensure
    return 0
}

# ep_rule ADDRESS - rule 5000 (the tunnel's own UDP around the tunnel) for
# the endpoint ADDRESS, set BEFORE wgs0 gets that endpoint: the first
# handshake leaves at setconf / link up / wg set, and without the rule it
# would be routed into wgs0 itself and dropped (retry after ~5 s). The rule
# of a previous endpoint goes at the same moment, so that address does not
# keep a way around the tunnel. rules_apply finds the result as it wants it.
# An IPv6 endpoint (ADDRESS as ipv6_canon gives it = as `ip -6 rule` lists
# it) has its rule in the IPv6 rules, before 5020-5022 there (unreachable,
# or the tunnel): the tunnel's own packets get out, nothing else does. The
# rules of the other family go too (the previous endpoint may have been of
# the other kind). Should the listing ever show our address in another form,
# the loop would remove the rule just added: it is added once more after it.
ep_rule() {
    [ -n "$DEF" ] && [ -n "$1" ] || return 0
    case "$1" in *:*) _ef=-6; _eo=-4; _eb=128 ;; *) _ef=-4; _eo=-6; _eb=32 ;; esac
    "$IP" "$_ef" rule add pref 5000 iif lo to "$1/$_eb" lookup "$DEFN" 2>/dev/null
    for _e in $("$IP" "$_ef" rule 2>/dev/null | awk '$1 == "5000:" { for (i = 1; i < NF; i++) if ($i == "to") print $(i + 1) }'); do
        [ "${_e%/$_eb}" = "$1" ] || "$IP" "$_ef" rule del pref 5000 to "${_e%/$_eb}/$_eb" 2>/dev/null
    done
    while "$IP" "$_eo" rule del pref 5000 2>/dev/null; do :; done
    [ "$_ef" = -6 ] && "$IP" -6 rule add pref 5000 iif lo to "$1/128" lookup "$DEFN" 2>/dev/null
    unset _e _ef _eo _eb
}

# st_endpoint - the status key endpoint: address:port, an IPv6 address in brackets
st_endpoint() {
    case "$T_EPIP" in
        "") ST_ENDPOINT="" ;;
        *:*) ST_ENDPOINT="[$T_EPIP]:$T_PORT" ;;
        *) ST_ENDPOINT="$T_EPIP:$T_PORT" ;;
    esac
}

# tunnel.info: one value per line, read in this order by tunnel_ensure (and
# line 3 by the speed test, line 12 by dns_fo_check) - new values go at the end
info_save() { printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$T_ADDR" "$T_EP" "$T_EPIP" "$T_MTU" "$T_EPHOST" "$T_PORT" "$T_ADDR6" "$T_V6" "$T_TYPE" "$T_DNS" "$T_DNS6" "$T_DNSALL" > "$STATE/tunnel.info"; }

# a host-name endpoint whose tunnel stopped answering: its address may have
# changed (dynamic DNS) - look it up again, at most once a minute
reresolve() {
    [ -n "$T_EPHOST" ] || return 0
    last=$(cat "$STATE/resolved_at" 2>/dev/null || echo 0)
    [ $(( $(mono_now) - last )) -ge 60 ] || return 0
    mono_now > "$STATE/resolved_at"
    new=$(resolve_host "$T_EPHOST") || { RES_FAILED=1; return 0; }
    [ "$new" != "$T_EPIP" ] || return 0
    ep_rule "$new"
    if [ "$FAKE_LINK" = 0 ]; then
        tool=$(wg_tool "$T_TYPE")
        pk=$("$tool" show "$IFACE" peers 2>/dev/null | head -n1)
        [ -n "$pk" ] && "$tool" set "$IFACE" peer "$pk" endpoint "$new:$T_PORT" 2>/dev/null
    fi
    wlog INFO "endpoint $T_EPHOST moved: $T_EPIP -> $new"
    T_EPIP=$new; info_save
}

wg_handshake() {  # epoch of the latest handshake, 0 = never
    [ "$FAKE_LINK" = 0 ] || { cat "$STATE/fake_hs" 2>/dev/null || echo 0; return; }
    h=$("$(wg_tool "$T_TYPE")" show "$IFACE" latest-handshakes 2>/dev/null | awk '{ print $2; exit }')
    echo "${h:-0}"
}

wg_transfer() {
    ST_RX=""; ST_TX=""
    [ "$FAKE_LINK" = 0 ] || return 0
    set -- $("$(wg_tool "$T_TYPE")" show "$IFACE" transfer 2>/dev/null | awk '{ print $2, $3; exit }')
    ST_RX=$1; ST_TX=$2
}

pause_left() {  # seconds left, 0 = not paused
    u=$(cat "$STATE/pause_until" 2>/dev/null)
    [ -n "$u" ] || { echo 0; return; }
    l=$(( u - $(mono_now) ))
    if [ "$l" -gt 0 ]; then echo "$l"; else rm -f "$STATE/pause_until"; echo 0; fi
}

# ---- one watchdog tick (caller holds the lock) ---------------------------------
wgs_tick() {
    settings_load
    test_stale
    detect_net
    prev=$(cat "$STATE/last_state" 2>/dev/null)
    ST_TUNNEL=$S_ACTIVE; ST_ENDPOINT=""; ST_HSAGE="-"; ST_DEF=$DEF; ST_ANDVPN=$ANDVPN
    ST_REASON=""; ST_RX=""; ST_TX=""; ST_EPHOST=""; ST_IPV6=""; V6ON=0; ST_PAUSELEFT=$(pause_left)
    ST_TYPE=""; T_TYPE=""; T_DNS=""; T_DNS6=""; T_DNSALL=""; ST_DNS=""; ST_DNS_SERVER=""; ST_DNS_LAN=""; ST_BLOCK=0; ST_NETS=""; EXTRA=""; EXTRA_NAMES=""; ST_RECOVER=""; ST_RECOVER_FROM=""
    RES_FAILED=0    # 1: a host-name lookup failed in this tick (tunnel_ensure)

    if [ -z "$S_ACTIVE" ]; then
        ST_STATE=off
    elif [ "$ST_PAUSELEFT" -gt 0 ]; then
        ST_STATE=paused; ST_REASON=user
    elif [ -n "$ANDVPN" ]; then
        ST_STATE=paused; ST_REASON="android_vpn"
    elif ! tun_exists "$S_ACTIVE"; then
        ST_STATE=error; ST_REASON=tunnel_missing
    else
        ST_STATE=on
    fi

    if [ "$ST_STATE" != on ]; then
        if error_blocks; then
            # the tunnel's file is gone and the kill switch holds on errors too
            shutting_down && return 2
            error_block || return 2
        elif anything_present; then
            shutting_down && return 2
            teardown
        fi
        [ "$ST_PAUSELEFT" = 0 ] && ST_PAUSELEFT=""
        rm -f "$STATE/heal"   # off / paused / error: no recovery attempt
    else
        ST_PAUSELEFT=""
        shutting_down && return 2
        tunnel_ensure "$S_ACTIVE"; rc=$?
        ST_TYPE=$T_TYPE
        if [ "$rc" = 1 ]; then
            # at shutdown netd and the links go away - not a tunnel error
            shutting_down && return 2
            ST_STATE=error; ST_REASON=$ERR
            # teardown only when something is left (not at every tick in error)
            if error_blocks; then error_block || return 2; elif anything_present; then teardown; fi
        else
            st_endpoint
            [ -n "$T_EPHOST" ] && ST_EPHOST=$T_EP
            if [ "$rc" = 3 ]; then
                ST_STATE=handshaking; ST_REASON=resolving
                [ -n "$DEF" ] || ST_REASON=no_network
            else
                hs=$(wg_handshake); now=$(epoch_now)
                if [ "$hs" -gt 0 ] 2>/dev/null; then
                    age=$(( now - hs )); [ "$age" -lt 0 ] && age=0
                    ST_HSAGE=$age
                    if [ "$age" -le "$DOWN_AFTER" ]; then ST_STATE=up; else ST_STATE=down; ST_REASON=no_handshake; fi
                    # handshakes, but nothing answers through the tunnel (sh/recover.sh live_check)
                    if [ "$ST_STATE" = up ] && live_dead "$hs"; then ST_STATE=down; ST_REASON=no_answer; fi
                else
                    since=$(( $(mono_now) - $(cat "$STATE/up_since" 2>/dev/null || mono_now) ))
                    if [ "$since" -lt "$DOWN_AFTER" ]; then ST_STATE=handshaking; else ST_STATE=down; ST_REASON=no_handshake; fi
                fi
                [ -n "$DEF" ] || { [ "$ST_STATE" = up ] || ST_REASON=no_network; }
                if [ -n "$T_EPHOST" ] && [ -n "$DEF" ]; then
                    case "$ST_STATE" in down) [ -f "$STATE/suspended" ] || reresolve ;; esac   # the endpoint key follows below (st_endpoint)
                fi
            fi
            # self-healing (sh/recover.sh): restarts, maybe another tunnel
            heal_tick
            heal_status
            ST_TYPE=$T_TYPE
            st_endpoint
            ST_EPHOST=""; [ -n "$T_EPHOST" ] && ST_EPHOST=$T_EP
            capture=1
            # (mobile data suspended: nothing gets out either way - the tunnel
            # keeps the traffic, so none goes around it when data is back)
            [ "$S_KILLSWITCH" = 0 ] && [ "$ST_STATE" != up ] && [ "$ST_REASON" != suspended ] && capture=0
            nets_classify; ST_NETS=$NETS_ST
            [ "$capture" = 1 ] || EXTRA=""
            rules_sync "$capture" || return 2
            # Google Pay's lookups (up to GPAY_WAIT s) only after the routing
            # follows the new network: before, the tunnel's endpoint rule
            # still pointed at the old network, the lookups hung for the whole
            # deadline and the tunnel stayed dead that long after Wi-Fi went
            # (Android's Private DNS check of mobile data failed in that gap).
            # Their rules (5015) follow in a second, cheap rules_sync - only
            # with Google Pay on (off: nothing to look up, no second pass)
            if [ "$ST_STATE" = up ] && [ "$S_GPAY" = 1 ] && [ "$ST_REASON" != suspended ]; then
                gpay_refresh
                rules_sync "$capture" || return 2
            fi
            shutting_down && return 2
            dns_ensure "$capture"
            wg_transfer
            if [ "$V6ON" = 1 ]; then ST_IPV6=tunnel; elif v6_kernel_on; then ST_IPV6=blocked; else ST_IPV6=off; fi
        fi
    fi

    if [ -n "$ST_NETS" ] && [ "$ST_NETS" != "$(cat "$STATE/last_nets" 2>/dev/null)" ]; then
        echo "$ST_NETS" > "$STATE/last_nets"
        wlog INFO "networks: $(echo "$ST_NETS" | sed 's#/default# (default)#g; s#/tunnel# (through the tunnel)#g; s#/checking# (Android is checking it - through the tunnel meanwhile)#g; s#/outside# (stays outside: carrier service or no internet)#g; s#,#, #g')"
    fi
    cur="$ST_STATE $ST_REASON $ST_TUNNEL"
    [ "$ST_BLOCK" = 1 ] && cur="$cur (blocked)"
    if [ "$cur" != "$prev" ]; then
        echo "$cur" > "$STATE/last_state"
        case "$ST_STATE" in
            error) if [ "$ST_BLOCK" = 1 ]; then wlog ERROR "state: error ($ST_REASON) - kill switch blocks traffic"; else wlog ERROR "state: error ($ST_REASON) - direct connection"; fi ;;
            down) if [ "$ST_REASON" = suspended ]; then wlog INFO "state: down (suspended) - $ST_TUNNEL"; else wlog WARN "state: down ($ST_REASON)$( [ "$S_KILLSWITCH" = 1 ] && echo ' - kill switch blocks traffic')"; fi ;;
            *) wlog INFO "state: $ST_STATE${ST_REASON:+ ($ST_REASON)}${ST_TUNNEL:+ - $ST_TUNNEL}" ;;
        esac
    fi
    status_write
    module_desc
    return 0
}

# self-healing: restarts, auto-switch, notification
. "$MODDIR/sh/recover.sh"
# speed test (ctl.sh test), its results order the auto-switch
. "$MODDIR/sh/speed.sh"
