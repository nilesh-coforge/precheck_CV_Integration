#!/bin/bash
# =============================================================================
#  install_cv_agent.sh - In-guest Commvault (CV) File System agent installer (Linux)
#  bash 3.2+ : RHEL/CentOS/OL 6-9, SLES 11-15, Debian/Ubuntu
#
#  Usage: bash install_cv_agent.sh --mode precheck|install|postcheck
#              [--param-file <file>] [--secret-file <file>]
#  Output: <toolkit dir>/cv_result.txt (CHECK|name|status|detail + SUMMARY|status|text)
#          <toolkit dir>/cv_install.log
# =============================================================================
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH
export PATH

TOOLKIT_DIR="$(cd "$(dirname "$0")" && pwd)"
MODE="precheck"
PARAM_FILE="$TOOLKIT_DIR/cv_params.txt"
SECRET_FILE="$TOOLKIT_DIR/cv_secrets.txt"

while [ $# -gt 0 ]; do
    case "$1" in
        --mode)        MODE="$(echo "$2" | tr 'A-Z' 'a-z')"; shift 2 ;;
        --param-file)  PARAM_FILE="$2"; shift 2 ;;
        --secret-file) SECRET_FILE="$2"; shift 2 ;;
        -h|--help)     sed -n '2,10p' "$0"; exit 0 ;;
        *) echo "Unknown argument: $1"; exit 2 ;;
    esac
done

RESULT_FILE="$TOOLKIT_DIR/cv_result.txt"
LOG_FILE="$TOOLKIT_DIR/cv_install.log"
HOST_NAME="$(uname -n)"
: > "$RESULT_FILE"
chmod 644 "$RESULT_FILE" 2>/dev/null
echo "=== Commvault agent toolkit  Mode=$MODE  Host=$HOST_NAME  $(date) ===" > "$LOG_FILE"
chmod 644 "$LOG_FILE" 2>/dev/null

case "$MODE" in precheck|install|postcheck|routefix) ;; *)
    echo "SUMMARY|FAIL|Invalid --mode '$MODE'" | tee -a "$RESULT_FILE"; exit 2 ;;
esac

# ----------------------------------------------------------------- helpers
log() { echo "$(date '+%Y-%m-%d %H:%M:%S')  $*" >> "$LOG_FILE"; }

check() {
    local detail
    detail="$(printf '%s' "$3" | tr '\n|' '  ')"
    echo "CHECK|$1|$2|$detail" | tee -a "$RESULT_FILE"
    log "CHECK|$1|$2|$detail"
}

kv_get() {
    local v=""
    if [ -f "$1" ]; then
        v="$(grep -E "^[[:space:]]*$2[[:space:]]*=" "$1" | head -1 | sed -e 's/^[^=]*=//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | tr -d '\r')"
    fi
    [ -z "$v" ] && v="$3"
    printf '%s' "$v"
}
p()    { kv_get "$PARAM_FILE" "$1" "$2"; }
b64d() { [ -n "$1" ] && printf '%s' "$1" | base64 -d 2>/dev/null; }
s()    { b64d "$(kv_get "$SECRET_FILE" "$1" "")"; }
is_true() { case "$(echo "$1" | tr 'A-Z' 'a-z')" in true|yes|y|1) return 0 ;; *) return 1 ;; esac; }

SHARE_USER="$(s ShareUserB64)"; SHARE_PASS="$(s SharePassB64)"
REG_USER="$(s RegUserB64)";     REG_PASS="$(s RegPassB64)"
rm -f "$SECRET_FILE" 2>/dev/null

PROXY_NAME="$(p ProxyName)"; PROXY_IP="$(p ProxyIP)"; PROXY_PORT="$(p ProxyPort 8452)"
STAGE_DIR="$(p GuestStagingDir /opt/cvinstall_stage)"

tcp_test() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 5 bash -c "exec 3<>/dev/tcp/$1/$2" >/dev/null 2>&1 && return 0
    elif command -v nc >/dev/null 2>&1; then
        nc -z -w 5 "$1" "$2" >/dev/null 2>&1 && return 0
    else
        ( exec 3<>"/dev/tcp/$1/$2" ) >/dev/null 2>&1 && return 0
    fi
    return 1
}

mask2cidr() {
    local bits=0 o
    local IFS=.
    for o in $1; do
        case $o in
            255) bits=$((bits+8)) ;; 254) bits=$((bits+7)) ;; 252) bits=$((bits+6)) ;;
            248) bits=$((bits+5)) ;; 240) bits=$((bits+4)) ;; 224) bits=$((bits+3)) ;;
            192) bits=$((bits+2)) ;; 128) bits=$((bits+1)) ;;
        esac
    done
    echo "$bits"
}

os_family() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        case "$ID $ID_LIKE" in
            *suse*|*sles*) echo suse; return ;;
            *debian*|*ubuntu*) echo debian; return ;;
            *rhel*|*centos*|*fedora*|*ol*|*rocky*|*alma*|*amzn*) echo rhel; return ;;
        esac
    fi
    [ -f /etc/SuSE-release ] && { echo suse; return; }
    [ -f /etc/redhat-release ] && { echo rhel; return; }
    [ -f /etc/debian_version ] && { echo debian; return; }
    echo unknown
}

os_name() {
    if [ -f /etc/os-release ]; then . /etc/os-release; echo "$PRETTY_NAME"
    elif [ -f /etc/redhat-release ]; then cat /etc/redhat-release
    elif [ -f /etc/SuSE-release ]; then head -1 /etc/SuSE-release
    else uname -sr; fi
}

cv_installed() {
    [ -d /etc/CommVaultRegistry ] && return 0
    [ -x /opt/commvault/Base/cvd ] && return 0
    return 1
}

cv_base() {
    local d
    for d in /opt/commvault/Base /opt/commvault/Base64 /opt/simpana/Base; do
        [ -d "$d" ] && { echo "$d"; return; }
    done
}

# ------------------------------------------------------------- checks
check_system() {
    check OperatingSystem INFO "$(os_name) kernel $(uname -r) family $(os_family)"
    if [ "$(id -u)" -eq 0 ]; then check Elevation PASS "Running as root"
    else check Elevation FAIL "Not running as root (use root or Linux.UseSudo=true)"; fi
    local min free target
    min="$(p MinFreeSpaceMB 2048)"
    target=/opt; [ -d /opt ] || target=/
    free="$(df -Pm "$target" | awk 'NR==2 {print $4}')"
    if [ -n "$free" ] && [ "$free" -ge "$min" ]; then check FreeSpace PASS "$target free ${free} MB (min $min MB)"
    else check FreeSpace FAIL "$target free ${free:-?} MB is below $min MB"; fi
    command -v getenforce >/dev/null 2>&1 && check SELinux INFO "$(getenforce)"
}

check_hosts() {
    if [ -z "$PROXY_NAME" ] || [ -z "$PROXY_IP" ]; then check HostsEntry WARN "ProxyName/ProxyIP not supplied - skipped"; return; fi
    if grep -Eq "^[[:space:]]*${PROXY_IP//./\\.}[[:space:]].*\b${PROXY_NAME}\b" /etc/hosts; then
        check HostsEntry PASS "$PROXY_IP $PROXY_NAME present in /etc/hosts"; return
    fi
    if [ "$1" != "1" ]; then check HostsEntry WARN "$PROXY_IP $PROXY_NAME missing from /etc/hosts (added during install)"; return; fi
    local bk="/etc/hosts.cvbak_$(date +%Y%m%d%H%M%S)"
    if cp -p /etc/hosts "$bk" && printf '\n## BACKUP-COMMVAULT ##\n%s\t%s\n' "$PROXY_IP" "$PROXY_NAME" >> /etc/hosts; then
        check HostsEntry PASS "Added $PROXY_IP $PROXY_NAME (backup: $bk)"
    else check HostsEntry FAIL "Could not update /etc/hosts"; fi
}

check_route() {
    local net mask gw cidr dev fam
    net="$(p RouteNetwork)"; mask="$(p RouteMask)"; gw="$(p RouteGateway)"
    case "$gw" in CHANGE_ME*) gw="" ;; esac
    if [ -z "$net" ] || [ -z "$mask" ] || [ -z "$gw" ]; then check StaticRoute INFO "No static route defined for this VM - skipped"; return; fi
    cidr="$(mask2cidr "$mask")"
    if ip route show 2>/dev/null | grep -Eq "^${net}(/${cidr})?[[:space:]]+via[[:space:]]+${gw}([[:space:]]|$)"; then
        check StaticRoute PASS "Route $net/$cidr via $gw present"; return
    fi
    if [ "$1" != "1" ]; then
        local oth; oth="$(ip route show 2>/dev/null | grep -E "^${net}(/${cidr})?[[:space:]]" | tr '\n' ';' | sed 's/;$//')"
        if [ -n "$oth" ]; then check StaticRoute WARN "Route $net/$cidr via $gw missing (added during install). NOTE: another route to the same destination exists ($oth); it is kept unchanged."
        else check StaticRoute WARN "Route $net/$cidr via $gw missing (added during install)"; fi
        return
    fi
    dev="$(ip route get "$gw" 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)"
    if ! ip route add "$net/$cidr" via "$gw" ${dev:+dev "$dev"} ${ROUTE_METRIC:+metric "$ROUTE_METRIC"} >>"$LOG_FILE" 2>&1; then
        check StaticRoute FAIL "ip route add $net/$cidr via $gw failed (see log)"; return
    fi
    fam="$(os_family)"
    case "$fam" in
        rhel)
            if [ -n "$dev" ] && [ -d /etc/sysconfig/network-scripts ]; then
                echo "$net/$cidr via $gw dev $dev${ROUTE_METRIC:+ metric $ROUTE_METRIC}" >> "/etc/sysconfig/network-scripts/route-$dev"
                check StaticRoute PASS "Route added and persisted in route-$dev"
            elif command -v nmcli >/dev/null 2>&1; then
                local con; con="$(nmcli -t -f NAME,DEVICE con show --active | awk -F: -v d="$dev" '$2==d {print $1; exit}')"
                if [ -n "$con" ] && nmcli con mod "$con" +ipv4.routes "$net/$cidr $gw${ROUTE_METRIC:+ $ROUTE_METRIC}" >>"$LOG_FILE" 2>&1; then
                    check StaticRoute PASS "Route added and persisted via NetworkManager '$con'"
                else check StaticRoute WARN "Route added live; nmcli persistence failed - persist manually"; fi
            else check StaticRoute WARN "Route added live; persist manually"; fi ;;
        suse)
            if [ -n "$ROUTE_METRIC" ]; then echo "$net/$cidr $gw - ${dev:--} metric $ROUTE_METRIC" >> /etc/sysconfig/network/routes
            else echo "$net $gw $mask ${dev:--}" >> /etc/sysconfig/network/routes; fi
            check StaticRoute PASS "Route added and persisted in /etc/sysconfig/network/routes" ;;
        debian)
            if ls /etc/netplan/*.yaml >/dev/null 2>&1; then
                check StaticRoute WARN "Route added live; netplan detected - add route to /etc/netplan manually"
            else
                mkdir -p /etc/network/if-up.d
                printf '#!/bin/sh\n# Added by Commvault agent toolkit\nip route replace %s via %s %s %s 2>/dev/null || true\n' \
                    "$net/$cidr" "$gw" "${dev:+dev $dev}" "${ROUTE_METRIC:+metric $ROUTE_METRIC}" > /etc/network/if-up.d/cv-static-route
                chmod 755 /etc/network/if-up.d/cv-static-route
                check StaticRoute PASS "Route added and persisted via /etc/network/if-up.d/cv-static-route"
            fi ;;
        *) check StaticRoute WARN "Route added live; unknown distro - persist manually" ;;
    esac
}

route_fix() {
    # RouteFix (VMs that already have Commvault): adds ONLY the exact route RouteNetwork/RouteMask via RouteGateway
    # when that exact route (destination + mask + gateway) is missing. Never removes or changes any existing route.
    # Linux refuses two routes to one destination with the same metric, so when another route exists the new one gets a
    # HIGHER metric (lower priority): the existing route is not overridden.
    local net mask gw cidr others omax line m pref newm
    net="$(p RouteNetwork)"; mask="$(p RouteMask)"; gw="$(p RouteGateway)"
    case "$gw" in CHANGE_ME*) gw="" ;; esac
    if [ -z "$net" ] || [ -z "$mask" ] || [ -z "$gw" ]; then check StaticRoute INFO "NOT NEEDED - no static route defined for this VM"; return; fi
    if [ "$(id -u)" -ne 0 ]; then check StaticRoute FAIL "FAILED - not running as root, route not added"; return; fi
    command -v ip >/dev/null 2>&1 || { check StaticRoute FAIL "FAILED - 'ip' command not found"; return; }
    cidr="$(mask2cidr "$mask")"
    others="$(ip route show 2>/dev/null | grep -E "^${net}(/${cidr})?[[:space:]]" | grep -Ev "[[:space:]]via[[:space:]]+${gw}([[:space:]]|$)")"
    if ip route show 2>/dev/null | grep -Eq "^${net}(/${cidr})?[[:space:]]+via[[:space:]]+${gw}([[:space:]]|$)"; then
        if [ -n "$others" ]; then check StaticRoute PASS "ALREADY PRESENT - $net/$cidr via $gw. No change. Other route(s): $(echo "$others" | tr '\n' ';')"
        else check StaticRoute PASS "ALREADY PRESENT - $net/$cidr via $gw. No change."; fi
        return
    fi
    ROUTE_METRIC=""
    if [ -n "$others" ]; then
        omax=0
        while IFS= read -r line; do
            m="$(echo "$line" | sed -n 's/.* metric \([0-9]*\).*/\1/p')"; [ -z "$m" ] && m=0
            [ "$m" -gt "$omax" ] && omax="$m"
        done <<EOF2
$others
EOF2
        newm=$((omax + 100)); ROUTE_METRIC="$newm"
    fi
    check_route 1
    ROUTE_METRIC=""
    if ip route show 2>/dev/null | grep -Eq "^${net}(/${cidr})?[[:space:]]+via[[:space:]]+${gw}([[:space:]]|$)"; then
        if [ -n "$others" ]; then
            pref="Linux prefers the EXISTING route ($(echo "$others" | head -1 | tr -s ' ')) - the new route via $gw has metric $newm and is a fallback, NOT used while the other one is up"
            sed -i "s#^CHECK|StaticRoute|\(PASS\|WARN\)|\(.*\)#CHECK|StaticRoute|WARN|ADDED - \2 (metric $newm). Other route kept unchanged: $(echo "$others" | tr '\n' ';' | sed 's/ *;*$//; s/[#&]//g'). Routes compete: $pref.#" "$RESULT_FILE"
        else
            sed -i 's/^CHECK|StaticRoute|PASS|/CHECK|StaticRoute|PASS|ADDED - /' "$RESULT_FILE"
        fi
    elif [ -n "$others" ]; then
        sed -i "s#^CHECK|StaticRoute|FAIL|\(.*\)#CHECK|StaticRoute|FAIL|FAILED - \1. Existing route(s) left unchanged: $(echo "$others" | tr '\n' ';' | sed 's/ *;*$//; s/[#&]//g')#" "$RESULT_FILE"
    fi
}

check_connectivity() {
    local target="${PROXY_IP:-$PROXY_NAME}" ok r
    ok="$(ping -c 3 -W 2 "$target" 2>/dev/null | grep -c 'bytes from')"
    if [ "$ok" -gt 0 ]; then check PingProxy PASS "$target replied $ok/3"
    else check PingProxy WARN "$target did not reply to ICMP (may be blocked - TCP test is authoritative)"; fi
    if [ -n "$PROXY_NAME" ]; then
        r="$(getent hosts "$PROXY_NAME" | awk '{print $1; exit}')"
        if [ -n "$r" ]; then check ResolveProxy PASS "$PROXY_NAME -> $r"
        else check ResolveProxy FAIL "$PROXY_NAME does not resolve (check /etc/hosts / DNS)"; fi
    fi
    if tcp_test "$target" "$PROXY_PORT"; then check TcpProxyPort PASS "TCP $target:$PROXY_PORT reachable"
    else check TcpProxyPort FAIL "TCP $target:$PROXY_PORT NOT reachable - check route/VRF/firewall"; fi
}

check_existing() {
    if cv_installed; then
        local st=""
        command -v commvault >/dev/null 2>&1 && st="$(commvault status 2>/dev/null | tr '\n' ' ' | cut -c1-250)"
        check ExistingAgent WARN "Commvault already present. $st"
        return 0
    fi
    check ExistingAgent PASS "No Commvault agent found"
    return 1
}

post_check() {
    if cv_installed; then check AgentInstalled PASS "Commvault registry present (base: $(cv_base))"
    else check AgentInstalled FAIL "Commvault registry /etc/CommVaultRegistry not found"; return; fi
    local running=""
    pgrep -x cvd >/dev/null 2>&1 && running="cvd"
    pgrep -x cvlaunchd >/dev/null 2>&1 && running="$running cvlaunchd"
    pgrep -x cvfwd >/dev/null 2>&1 && running="$running cvfwd"
    if [ -z "$running" ] && command -v commvault >/dev/null 2>&1; then
        commvault start >>"$LOG_FILE" 2>&1; sleep 10
        pgrep -x cvd >/dev/null 2>&1 && running="cvd (started)"
    fi
    if echo "$running" | grep -q cvd; then check AgentServices PASS "Running: $running"
    else check AgentServices FAIL "cvd not running (try: commvault start; commvault status)"; fi
    if [ -n "$PROXY_NAME" ]; then
        if tcp_test "$PROXY_NAME" "$PROXY_PORT"; then check PostTcpProxy PASS "$PROXY_NAME:$PROXY_PORT reachable from client"
        else check PostTcpProxy FAIL "$PROXY_NAME:$PROXY_PORT not reachable after install"; fi
    fi
}

# ---------------------------------------------------------------- install
get_package() {
    local src tarball mnt cred url rc
    src="$(p PackageSource CIFS)"
    mkdir -p "$STAGE_DIR/pkg"
    case "$src" in
        CIFS)
            if ! command -v mount.cifs >/dev/null 2>&1; then check PackageCopy FAIL "mount.cifs missing (install cifs-utils) or use PackageSource=URL"; return 1; fi
            mnt="$STAGE_DIR/mnt"; mkdir -p "$mnt"
            cred="$STAGE_DIR/.smbcred"
            ( umask 077; printf 'username=%s\npassword=%s\n' "${SHARE_USER##*\\}" "$SHARE_PASS" > "$cred" )
            if ! mount -t cifs "$(p CifsShare)" "$mnt" -o "credentials=$cred,ro" >>"$LOG_FILE" 2>&1; then
                rm -f "$cred"; check PackageCopy FAIL "mount -t cifs $(p CifsShare) failed (see log; try adding vers=2.0/3.0 support)"; return 1
            fi
            rm -f "$cred"
            cp -a "$mnt/." "$STAGE_DIR/pkg/" >>"$LOG_FILE" 2>&1; rc=$?
            umount "$mnt" >/dev/null 2>&1
            [ $rc -ne 0 ] && { check PackageCopy FAIL "copy from CIFS share failed"; return 1; }
            check PackageCopy PASS "Copied package from $(p CifsShare)" ;;
        URL)
            url="$(p PackageURL)"; tarball="$STAGE_DIR/cvpackage.tar.gz"
            if [ -z "$url" ]; then check PackageCopy FAIL "PackageURL not set"; return 1; fi
            if command -v curl >/dev/null 2>&1; then curl -kfsSL -o "$tarball" "$url" >>"$LOG_FILE" 2>&1
            elif command -v wget >/dev/null 2>&1; then wget -q --no-check-certificate -O "$tarball" "$url" >>"$LOG_FILE" 2>&1
            else check PackageCopy FAIL "Neither curl nor wget available"; return 1; fi
            [ -s "$tarball" ] || { check PackageCopy FAIL "Download of $url failed"; return 1; }
            tar -xzf "$tarball" -C "$STAGE_DIR/pkg" >>"$LOG_FILE" 2>&1 || { check PackageCopy FAIL "Extract failed"; return 1; }
            check PackageCopy PASS "Downloaded and extracted $url" ;;
        *)
            tarball="$(ls "$STAGE_DIR"/*.tar.gz "$STAGE_DIR"/*.tgz "$STAGE_DIR"/*.tar 2>/dev/null | head -1)"
            [ -z "$tarball" ] && { check PackageCopy FAIL "No package tarball found in $STAGE_DIR"; return 1; }
            tar -xf "$tarball" -C "$STAGE_DIR/pkg" >>"$LOG_FILE" 2>&1 || { check PackageCopy FAIL "Extract of $tarball failed"; return 1; }
            check PackageCopy PASS "Extracted $(basename "$tarball")" ;;
    esac
    PKG_DIR="$(dirname "$(find "$STAGE_DIR/pkg" -maxdepth 4 -type f \( -name silent_install -o -name cvpkgadd \) | head -1)")"
    if [ -z "$PKG_DIR" ] || [ "$PKG_DIR" = "." ]; then check PackageCopy FAIL "silent_install/cvpkgadd not found in package"; return 1; fi
    chmod -R u+x "$PKG_DIR" 2>/dev/null
    return 0
}

do_install() {
    local answer rc base sim client chost
    if check_existing && ! is_true "$(p ForceReinstall false)"; then
        check Install WARN "Agent already installed - install skipped (set ForceReinstall=true to override)"
        post_check; return
    fi
    answer="$TOOLKIT_DIR/install.xml"
    [ -f "$answer" ] || { check AnswerFile FAIL "Answer file $answer not found (README section 4)"; return; }
    check AnswerFile PASS "$answer"

    get_package || return
    cp -f "$answer" "$PKG_DIR/install.xml"
    [ -x "$PKG_DIR/silent_install" ] || { check SilentInstall FAIL "silent_install not present in $PKG_DIR"; return; }
    log "Running: $PKG_DIR/silent_install -p install.xml $(p ExtraInstallArgs)"
    ( cd "$PKG_DIR" && ./silent_install -p install.xml $(p ExtraInstallArgs) ) >>"$LOG_FILE" 2>&1
    rc=$?
    if [ $rc -eq 0 ]; then check SilentInstall PASS "silent_install completed (exit 0)"
    else check SilentInstall FAIL "silent_install exit $rc - see cv_install.log and /var/log/commvault/Log_Files"; fi

    if [ "$(p RegistrationMode AnswerFile)" = "SIMCallWrapper" ] && [ $rc -eq 0 ]; then
        base="$(cv_base)"; sim="$base/SIMCallWrapper"
        client="$(p ClientName "$(uname -n | cut -d. -f1)")"
        chost="$(p ClientHostName "$(hostname -f 2>/dev/null || uname -n)")"
        if [ ! -x "$sim" ]; then check Registration FAIL "SIMCallWrapper not found under $base"
        elif [ -z "$REG_USER" ]; then check Registration FAIL "cvregister credential not supplied"
        else
            log "Running SIMCallWrapper -OpType 1000 for $client (password masked)"
            "$sim" -OpType 1000 -CSName "$(p CSClientName)" -CSHost "$(p CSHostName)" \
                -ClientName "$client" -ClientHostName "$chost" -user "$REG_USER" -password "$REG_PASS" \
                -ClientGroup "$(p ClientGroup)" -StoragePolicy "$(p StoragePolicy)" \
                -ConnectionInfo "$PROXY_NAME:$PROXY_PORT" -output "$TOOLKIT_DIR/simcall_output.xml" >>"$LOG_FILE" 2>&1
            rc=$?
            if [ $rc -eq 0 ] && ! grep -Eq 'ErrorCode="[1-9]' "$TOOLKIT_DIR/simcall_output.xml" 2>/dev/null; then
                check Registration PASS "Registered $client via SIMCallWrapper"
            else check Registration FAIL "SIMCallWrapper exit $rc - see simcall_output.xml"; fi
        fi
    fi
    REG_PASS=""; SHARE_PASS=""

    post_check
    if is_true "$(p CleanupStaging true)"; then
        case "$TOOLKIT_DIR/" in
            "$STAGE_DIR"/*) rm -rf "$STAGE_DIR/pkg" "$STAGE_DIR/mnt" "$STAGE_DIR"/*.tar.gz "$STAGE_DIR"/*.tgz "$STAGE_DIR"/*.tar
                            check Cleanup INFO "Removed package files from $STAGE_DIR" ;;
            *)              rm -rf "$STAGE_DIR"; check Cleanup INFO "Removed staging $STAGE_DIR" ;;
        esac
    fi
}

# ------------------------------------------------------------------ main
case "$MODE" in
    precheck)  check_system; check_hosts 0; check_route 0; check_connectivity; check_existing ;;
    install)
        check_system
        if [ "$(id -u)" -eq 0 ]; then
            if is_true "$(p AddHostsEntry true)"; then check_hosts 1; else check_hosts 0; fi
            if is_true "$(p AddStaticRoute true)"; then check_route 1; else check_route 0; fi
            check_connectivity
            if grep -Eq '^CHECK\|(TcpProxyPort|FreeSpace)\|FAIL' "$RESULT_FILE"; then
                check Install FAIL "Install aborted: proxy port unreachable or insufficient disk space"
            else
                do_install
            fi
        fi ;;
    routefix)  route_fix ;;
    postcheck) check_hosts 0; check_route 0; post_check ;;
esac

OVERALL=PASS
grep -q '^CHECK|[^|]*|WARN|' "$RESULT_FILE" && OVERALL=WARN
grep -q '^CHECK|[^|]*|FAIL|' "$RESULT_FILE" && OVERALL=FAIL
echo "SUMMARY|$OVERALL|Mode=$MODE Host=$HOST_NAME" | tee -a "$RESULT_FILE"
log "SUMMARY|$OVERALL"
[ "$OVERALL" = "FAIL" ] && exit 1
exit 0
