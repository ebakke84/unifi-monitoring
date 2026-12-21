#!/usr/bin/env bash
# =============================================================================
#  install.sh - UniFi-samleside (check_unifi_devices.py --json) på en Linux-server
# =============================================================================
#  Setter opp statussiden for storskjerm uten Opsview, etter "least privilege":
#
#   * Egen systembruker (unifimon) uten skall og uten hjemmemappe.
#   * Script og samleside eies av root - tjenestebrukeren kan ikke endre dem.
#   * Passord per controller i /etc/unifimon (root:root 600). De gis til tjenesten
#     med systemd LoadCredential, så unifimon kan ikke lese passordfilene direkte,
#     og passordet står aldri på kommandolinjen.
#   * systemd-timer (standard hvert minutt, --interval) i stedet for cron, med sandkasse:
#     ProtectSystem=strict, NoNewPrivileges, ingen capabilities, kun skrivetilgang
#     til datamappen og state-mappen.
#   * nginx: eget nettsted, IP-begrensning, innlogging med skjema på siden (unifimon-auth:
#     scrypt-hashede passord, signert økt-cookie, sperre etter 5 feil),
#     sikkerhetsheadere (CSP m.m.), kun GET/HEAD, og bare index.html + data/*.json
#     serveres. Valgfritt TLS. Andre nettsteder på serveren røres ikke.
#
#  Bruk:
#    sudo ./install.sh                 # installer / oppdater (interaktivt)
#    sudo ./install.sh add             # legg til en controller
#    sudo ./install.sh remove NAVN     # fjern en controller
#    sudo ./install.sh list            # vis controllere og status
#    sudo ./install.sh update          # rull ut ny versjon av script og samleside
#    sudo ./install.sh interval [MIN]  # hvor ofte controllerne spørres (uten tall: vis og spør)
#    sudo ./install.sh passwd NAVN      # nytt passord for en controller (testes før lagring)
#    sudo ./install.sh web-passwd [BRUKER]  # nytt passord eller ny bruker på siden
#    sudo ./install.sh web-users | web-del BRUKER | web-logout-all
#    sudo ./install.sh uninstall [--purge]
#
#  Valg for install (ellers spørres det):
#    --port N            port for samlesiden (standard 8080)
#    --listen IP         IP nginx lytter på (standard alle)
#    --allow CIDR        nett som får åpne siden (kan gjentas). Standard: private nett
#    --server-name NAVN  vertsnavn i nginx (standard _). Kreves for å dele port 80/443
#                        med andre nettsteder, f.eks. --port 80 --server-name unifi.firma.no
#    --tls-cert FIL --tls-key FIL   HTTPS med eget sertifikat
#    --self-signed       lag et selvsignert sertifikat (HTTPS internt)
#    --no-auth           ingen innlogging (bare IP-begrensning) - ikke anbefalt
#    --auth              slå innlogging på igjen etter --no-auth
#    --interval MIN      minutter mellom hver henting: 1 2 3 5 10 15 30 (standard 1)
#    --check             vis plan og kontroller, endre ingenting
#    -y                  ikke spør om bekreftelse
#
#  Krav: Ubuntu 22.04+/Debian 12+ (systemd 248+), python3 3.8+. nginx installeres
#  ved behov (apt --no-upgrade: eksisterende pakker oppgraderes ikke).
# =============================================================================
set -Eeuo pipefail
umask 027

# ---------- faste stier ----------
APP_USER=unifimon
APP_DIR=/opt/unifimon
SCRIPT=$APP_DIR/check_unifi_devices.py
CONF_DIR=/etc/unifimon
CTRL_DIR=$CONF_DIR/controllers
SETTINGS=$CONF_DIR/install.conf
STATE_DIR=/var/lib/unifimon
WEB_DIR=/var/www/unifimon
DATA_DIR=$WEB_DIR/data
UNIT_DIR=/etc/systemd/system
SERVICE=$UNIT_DIR/unifimon@.service
TIMER=$UNIT_DIR/unifimon@.timer
NGINX_SITE=/etc/nginx/sites-available/unifimon
NGINX_LINK=/etc/nginx/sites-enabled/unifimon
HTPASSWD=/etc/nginx/unifimon.htpasswd          # fra eldre versjon (basic auth) - fjernes
AUTH_SCRIPT=$APP_DIR/unifimon_auth.py
AUTH_UNIT=$UNIT_DIR/unifimon-auth.service
WEB_USERS=$CONF_DIR/web-users
WEB_SECRET=$CONF_DIR/web-secret
NGINX_HEADERS=/etc/nginx/snippets/unifimon-headers.conf
TLS_DIR=/etc/ssl/unifimon
MARKER="Managed by unifi-monitoring/install.sh"
SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ---------- standardverdier (kan overstyres av install.conf og valg) ----------
PORT=8080
LISTEN=""
ALLOW=()
SERVER_NAME=_
AUTH=yes
AUTH_USER=noc
AUTH_LISTEN=127.0.0.1:8099
SESSION_DAYS=30
INTERVAL=1         # minutter mellom hver henting fra controllerne
TLS=none          # none | custom | self-signed
TLS_CERT=""
TLS_KEY=""
CHECK_ONLY=no
ASSUME_YES=no

# ---------- utskrift ----------
if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; D=$'\e[2m'; N=$'\e[0m'; else B= G= Y= R= D= N=; fi
step() { printf '\n%s==> %s%s\n' "$B" "$*" "$N"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
info() { printf '  %s%s%s\n' "$D" "$*" "$N"; }
warn() { printf '  %s!%s %s\n' "$Y" "$N" "$*"; }
die()  { printf '%sFEIL:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }
trap 'die "uventet feil på linje $LINENO (kommando: $BASH_COMMAND)"' ERR

ask() {  # ask "Spørsmål" standard -> REPLY
    local q=$1 def=${2-}
    if [[ $ASSUME_YES == yes && -n $def ]]; then REPLY=$def; return; fi
    read -r -p "  $q${def:+ [$def]}: " REPLY </dev/tty || true
    REPLY=${REPLY:-$def}
}
confirm() { [[ $ASSUME_YES == yes ]] && return 0; ask "$1 (j/n)" "${2:-n}"; [[ $REPLY =~ ^[jJyY] ]]; }

# ---------- innstillinger som huskes mellom kjøringer ----------
load_settings() {
    [[ -f $SETTINGS ]] || return 0
    # shellcheck disable=SC1090
    source "$SETTINGS"
    [[ -n ${ALLOW_SAVED-} ]] && read -r -a ALLOW <<<"$ALLOW_SAVED"
    return 0
}
save_settings() {
    install -d -o root -g root -m 750 "$CONF_DIR"
    local tmp; tmp=$(mktemp "$CONF_DIR/.install.XXXXXX")
    {
        echo "# $MARKER - innstillinger for samlesiden"
        printf 'PORT=%q\nLISTEN=%q\nSERVER_NAME=%q\nAUTH=%q\nAUTH_USER=%q\nAUTH_LISTEN=%q\nSESSION_DAYS=%q\nINTERVAL=%q\nTLS=%q\nTLS_CERT=%q\nTLS_KEY=%q\n' \
            "$PORT" "$LISTEN" "$SERVER_NAME" "$AUTH" "$AUTH_USER" "$AUTH_LISTEN" "$SESSION_DAYS" "$INTERVAL" "$TLS" "$TLS_CERT" "$TLS_KEY"
        printf 'ALLOW_SAVED=%q\n' "${ALLOW[*]}"
    } >"$tmp"
    chmod 600 "$tmp"; mv "$tmp" "$SETTINGS"
}

# =============================================================================
#  KONTROLLER
# =============================================================================
preflight() {
    step "Kontroller"
    [[ $EUID -eq 0 ]] || die "kjør med sudo/root"
    [[ -f $SRC_DIR/check_unifi_devices.py && -f $SRC_DIR/unifi-dashboard.html && -f $SRC_DIR/unifimon_auth.py ]] \
        || die "install.sh må ligge sammen med check_unifi_devices.py, unifi-dashboard.html og unifimon_auth.py"
    . /etc/os-release 2>/dev/null || true
    [[ ${ID-} == ubuntu || ${ID-} == debian || ${ID_LIKE-} == *debian* ]] || die "støtter bare Ubuntu/Debian (fant ${PRETTY_NAME-ukjent})"
    ok "OS: ${PRETTY_NAME-}"
    command -v python3 >/dev/null || die "python3 mangler (apt install python3)"
    python3 -c 'import sys; sys.exit(sys.version_info < (3, 8))' || die "python3 3.8 eller nyere kreves"
    ok "python3 $(python3 -c 'import platform; print(platform.python_version())')"
    local sv; sv=$(systemctl --version | awk 'NR==1{print $2}')
    (( sv >= 248 )) || die "systemd $sv er for gammel (krever 248+, Ubuntu 22.04 / Debian 12)"
    ok "systemd $sv"
    if command -v nginx >/dev/null; then
        nginx -t >/dev/null 2>&1 || die "eksisterende nginx-oppsett er ugyldig (nginx -t). Rett det før installasjon."
        ok "nginx finnes, oppsettet er gyldig"
        if [[ $AUTH == yes ]] && ! nginx -V 2>&1 | grep -q http_auth_request_module; then
            die "nginx mangler modulen auth_request (trengs for innlogging). Installer pakken nginx fra Ubuntu/Debian, eller bruk --no-auth"
        fi
    else
        info "nginx mangler og installeres (apt --no-upgrade)"
    fi
    check_port
    if [[ -f $NGINX_SITE ]] && ! grep -q "$MARKER" "$NGINX_SITE"; then
        die "$NGINX_SITE finnes og er ikke laget av dette scriptet"
    fi
    if id "$APP_USER" >/dev/null 2>&1 && [[ $(id -u "$APP_USER") -ge 1000 ]]; then
        die "brukeren $APP_USER finnes som vanlig bruker - avbryter for ikke å overta den"
    fi
    if id -nG www-data 2>/dev/null | grep -qw "$APP_USER"; then
        warn "www-data er medlem av gruppen $APP_USER - bør fjernes"
    fi
}

# Porten kan deles med andre nginx-nettsteder (f.eks. 80/443) når siden får eget vertsnavn.
check_port() {
    command -v ss >/dev/null || return 0
    local users; users=$(ss -ltnpH "sport = :$PORT" 2>/dev/null || true)
    [[ -n $users ]] || { ok "port $PORT er ledig"; return 0; }
    if ! grep -q '"nginx"' <<<"$users"; then
        die "port $PORT brukes av et annet program enn nginx: $(grep -o 'users:(("[^"]*"' <<<"$users" | head -1 | cut -d'"' -f2)"
    fi
    if [[ $SERVER_NAME == _ ]]; then
        [[ -f $NGINX_SITE ]] && { ok "port $PORT brukes av dette oppsettet"; return 0; }
        die "port $PORT brukes allerede av nginx. Del porten med eget vertsnavn: --server-name unifi.firma.no (eller velg en annen --port)"
    fi
    # samme vertsnavn på samme port i et annet nettsted = konflikt
    local f hit=""
    for f in /etc/nginx/sites-enabled/* /etc/nginx/conf.d/*.conf; do
        [[ -e $f && $(readlink -f "$f") != "$NGINX_SITE" ]] || continue
        if grep -Eq "^[[:space:]]*server_name[^;]*[[:space:]]$SERVER_NAME([[:space:];]|$)" "$f"; then hit+=" $f"; fi
    done
    [[ -z $hit ]] || die "vertsnavnet $SERVER_NAME brukes allerede av:$hit - fjern eller deaktiver det nettstedet først"
    ok "port $PORT deles med andre nginx-nettsteder (vertsnavn $SERVER_NAME)"
}

# =============================================================================
#  INSTALLASJON
# =============================================================================
install_packages() {
    step "Pakker"
    local pkgs=()
    command -v nginx >/dev/null || pkgs+=(nginx)
    command -v flock >/dev/null || pkgs+=(util-linux)
    command -v openssl >/dev/null || pkgs+=(openssl)
    if (( ${#pkgs[@]} == 0 )); then ok "alt som trengs er installert"; return; fi
    export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
    apt-get update -qq
    apt-get install -y -qq --no-upgrade --no-install-recommends "${pkgs[@]}" >/dev/null
    ok "installert: ${pkgs[*]}"
}

create_user_dirs() {
    step "Bruker og mapper"
    if ! id "$APP_USER" >/dev/null 2>&1; then
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$APP_USER"
        ok "systembruker $APP_USER (uten skall og hjemmemappe)"
    else
        ok "systembruker $APP_USER finnes"
    fi
    install -d -o root -g root -m 755 "$APP_DIR"
    install -d -o root -g root -m 750 "$CONF_DIR"
    install -d -o root -g root -m 700 "$CTRL_DIR"
    install -d -o "$APP_USER" -g "$APP_USER" -m 700 "$STATE_DIR"
    install -d -o root -g root -m 755 "$WEB_DIR"
    install -d -o "$APP_USER" -g www-data -m 750 "$DATA_DIR"
    ok "$APP_DIR (root, 755) - $CONF_DIR (root, 750/700) - $STATE_DIR ($APP_USER, 700)"
    ok "$WEB_DIR (root, 755) - $DATA_DIR ($APP_USER:www-data, 750)"
}

deploy_files() {
    step "Script og samleside"
    install -o root -g root -m 755 "$SRC_DIR/check_unifi_devices.py" "$SCRIPT"
    ok "$SCRIPT (root, 755 - kan ikke endres av $APP_USER)"
    install -o root -g root -m 755 "$SRC_DIR/unifimon_auth.py" "$AUTH_SCRIPT"
    ok "$AUTH_SCRIPT (root, 755)"
    render_dashboard
}

# samlesiden får SOURCES fra controllerne som er satt opp
render_dashboard() {
    local list=() f
    for f in "$CTRL_DIR"/*.env; do
        [[ -e $f ]] || continue
        local n; n=$(basename "$f" .env)
        list+=("$n" "$(sed -n "s/^TITLE=//p" "$f" | sed "s/^['\"]//; s/['\"]\$//")")
    done
    python3 - "$SRC_DIR/unifi-dashboard.html" "$WEB_DIR/index.html.tmp" "$AUTH" "$INTERVAL" "${list[@]}" <<'PY'
import json, re, sys
src, dst, auth, interval, *pairs = sys.argv[1:]
html = open(src, encoding="utf-8").read()
items = [{"name": pairs[i + 1] or pairs[i], "url": f"data/{pairs[i]}.json"} for i in range(0, len(pairs), 2)]
body = "\n".join(f"  {{name: {json.dumps(x['name'], ensure_ascii=False)}, url: {json.dumps(x['url'])}}}," for x in items)
new, n = re.subn(r"const SOURCES = \[.*?\];", "const SOURCES = [\n" + body + "\n];", html, count=1, flags=re.S)
if n != 1:
    sys.exit("fant ikke SOURCES i unifi-dashboard.html")
new, n = re.subn(r"const STALE_S\s*= \d+;", f"const STALE_S   = {max(180, int(interval) * 180)};", new, count=1)
if n != 1:
    sys.exit("fant ikke STALE_S i unifi-dashboard.html")
if auth == "yes":
    new = new.replace('<span id="upd"></span></footer>', '<span id="upd"></span> · <a href="/logout" style="color:inherit">Logg ut</a></footer>', 1)
open(dst, "w", encoding="utf-8").write(new)
PY
    chown root:root "$WEB_DIR/index.html.tmp"; chmod 644 "$WEB_DIR/index.html.tmp"
    mv "$WEB_DIR/index.html.tmp" "$WEB_DIR/index.html"
    ok "$WEB_DIR/index.html (root, 644) med $(( ${#list[@]} / 2 )) controller(e)"
}

write_units() {
    step "systemd-tjeneste og timer"
    cat >"$SERVICE.tmp" <<EOF
# $MARKER
# Én instans per controller: unifimon@<navn>. Innstillinger i $CTRL_DIR/<navn>.env,
# passord i $CTRL_DIR/<navn>.pw (root 600), gitt til tjenesten som credential.
[Unit]
Description=UniFi enhetsstatus for samlesiden (%i)
After=network-online.target
Wants=network-online.target
ConditionPathExists=$CTRL_DIR/%i.env

[Service]
Type=oneshot
User=$APP_USER
Group=$APP_USER
EnvironmentFile=$CTRL_DIR/%i.env
LoadCredential=password:$CTRL_DIR/%i.pw
ExecStart=$SCRIPT -H \${HOST} -u \${USERNAME} -P %d/password -s all --fresh \${FRESH} --ignore \${IGNORE} \$INSECURE --timeout 20 --state-dir $STATE_DIR --json $DATA_DIR/%i.json --html-title \${TITLE}
# 1/2/3 = WARNING/CRITICAL/UNKNOWN fra Nagios-sjekken - ikke en feil i tjenesten
SuccessExitStatus=1 2 3
StandardOutput=null
StandardError=journal
TimeoutStartSec=50
UMask=0027

# --- sandkasse ---
NoNewPrivileges=yes
CapabilityBoundingSet=
AmbientCapabilities=
ProtectSystem=strict
ReadWritePaths=$DATA_DIR $STATE_DIR
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
ProcSubset=pid
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
RemoveIPC=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged
EOF
    cat >"$TIMER.tmp" <<EOF
# $MARKER
[Unit]
Description=UniFi enhetsstatus, hver $INTERVAL. minutt (%i)

[Timer]
OnCalendar=*:0/$INTERVAL
AccuracySec=5s
RandomizedDelaySec=10s

[Install]
WantedBy=timers.target
EOF
    chmod 644 "$SERVICE.tmp" "$TIMER.tmp"
    mv "$SERVICE.tmp" "$SERVICE"; mv "$TIMER.tmp" "$TIMER"
    systemctl daemon-reload
    ok "$SERVICE og $TIMER"
}

# ---------- hvor ofte controllerne spørres ----------
INTERVALS="1 2 3 5 10 15 30"     # går opp i en time, så avstanden alltid er lik
valid_interval() { [[ $1 =~ ^[0-9]+$ && " $INTERVALS " == *" $1 "* ]]; }
every() { if [[ $INTERVAL == 1 ]]; then echo "hvert minutt"; else echo "hvert $INTERVAL. minutt"; fi; }

ask_interval() {
    while :; do
        ask "Minutter mellom hver henting fra controllerne ($INTERVALS)" "$INTERVAL"
        valid_interval "$REPLY" && { INTERVAL=$REPLY; return 0; }
        warn "velg en av: $INTERVALS"
    done
}

# et eget tillegg fra "systemctl edit unifimon@.timer" ville overstyrt valget her
check_timer_override() {
    [[ -d $TIMER.d ]] && grep -qs '^OnCalendar=' "$TIMER.d"/*.conf || return 0
    warn "$TIMER.d har et eget intervall som overstyrer $(every)"
    if confirm "Fjerne det, så valget her gjelder?" j; then rm -rf "$TIMER.d"; systemctl daemon-reload; ok "fjernet"; fi
}

restart_timers() {   # nytt intervall gjelder først når timerne startes på nytt
    local f n
    for f in "$CTRL_DIR"/*.env; do
        [[ -e $f ]] || continue
        n=$(basename "$f" .env)
        systemctl enable "unifimon@$n.timer" >/dev/null 2>&1
        systemctl restart "unifimon@$n.timer"
    done
}

cmd_interval() {
    [[ -f $TIMER ]] || die "kjør install først"
    if [[ -n ${1-} ]]; then
        valid_interval "$1" || die "ugyldig intervall: $1 (velg en av: $INTERVALS)"
        INTERVAL=$1
    else
        step "Intervall"; info "nå: $(every)"; ask_interval
    fi
    save_settings; write_units; check_timer_override; restart_timers; render_dashboard
    ok "controllerne spørres nå $(every)"
}

# ---------- nginx ----------
# ---------- innlogging med skjema (unifimon-auth) ----------
hash_pw() {   # passord på stdin -> scrypt-hash
    local f=$AUTH_SCRIPT; [[ -f $f ]] || f=$SRC_DIR/unifimon_auth.py
    python3 "$f" hash
}

new_pw() { openssl rand -base64 24 | tr -d '/+=' | cut -c1-20; }

write_auth_unit() {
    cat >"$AUTH_UNIT.tmp" <<EOF
# $MARKER
[Unit]
Description=Innlogging for UniFi-samlesiden (skjema, bak nginx auth_request)
After=network.target

[Service]
ExecStart=/usr/bin/python3 $AUTH_SCRIPT serve
Environment=LISTEN=$AUTH_LISTEN SESSION_DAYS=$SESSION_DAYS COOKIE_SECURE=$([[ $TLS != none ]] && echo 1 || echo 0)
LoadCredential=users:$WEB_USERS
LoadCredential=secret:$WEB_SECRET
DynamicUser=yes
Restart=on-failure
RestartSec=2

# --- sandkasse: bare localhost inn, ingen nettverk ut ---
IPAddressAllow=localhost
IPAddressDeny=any
NoNewPrivileges=yes
CapabilityBoundingSet=
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
ProtectProc=invisible
ProcSubset=pid
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$AUTH_UNIT.tmp"; mv "$AUTH_UNIT.tmp" "$AUTH_UNIT"
    systemctl daemon-reload
}

setup_web_auth() {
    if [[ $AUTH != yes ]]; then
        if [[ -f $AUTH_UNIT ]]; then systemctl disable --now unifimon-auth >/dev/null 2>&1 || true; rm -f "$AUTH_UNIT"; systemctl daemon-reload; fi
        rm -f "$HTPASSWD"
        warn "ingen innlogging (--no-auth) - bare IP-begrensning"
        return 0
    fi
    if [[ ! -s $WEB_SECRET ]]; then
        (umask 077; openssl rand -hex 32 >"$WEB_SECRET")
        ok "ny nøkkel for økter ($WEB_SECRET, root 600)"
    fi
    if [[ ! -s $WEB_USERS ]]; then
        local pw; pw=$(new_pw)
        (umask 077; printf '%s:%s\n' "$AUTH_USER" "$(printf '%s\n' "$pw" | hash_pw)" >"$WEB_USERS")
        GENERATED_PW=$pw
        ok "innlogging: bruker $AUTH_USER opprettet (passordet vises til slutt)"
    else
        ok "brukere for innlogging finnes fra før ($WEB_USERS)"
    fi
    chmod 600 "$WEB_USERS" "$WEB_SECRET"; chown root:root "$WEB_USERS" "$WEB_SECRET"
    if [[ -e $HTPASSWD ]]; then rm -f "$HTPASSWD"; ok "gammel basic auth-fil fjernet ($HTPASSWD)"; fi
    if ! systemctl is-active --quiet unifimon-auth && command -v ss >/dev/null \
        && [[ -n $(ss -ltnH "sport = :${AUTH_LISTEN##*:}" 2>/dev/null || true) ]]; then
        die "port ${AUTH_LISTEN##*:} (innloggingstjenesten) er i bruk av et annet program. Sett AUTH_LISTEN i $SETTINGS"
    fi
    write_auth_unit
    systemctl enable unifimon-auth >/dev/null 2>&1 || true
    systemctl restart unifimon-auth
    local i; for i in 1 2 3 4 5 6; do
        python3 -c "import urllib.request; urllib.request.urlopen('http://$AUTH_LISTEN/login', timeout=2)" 2>/dev/null && break
        sleep 1
    done
    systemctl is-active --quiet unifimon-auth || die "unifimon-auth startet ikke - se: journalctl -u unifimon-auth"
    ok "unifimon-auth kjører på $AUTH_LISTEN (økter varer $SESSION_DAYS dager)"
}

make_tls() {
    case $TLS in
        custom)
            [[ -r $TLS_CERT && -r $TLS_KEY ]] || die "finner ikke --tls-cert/--tls-key"
            ok "eget sertifikat $TLS_CERT" ;;
        self-signed)
            TLS_CERT=$TLS_DIR/unifimon.crt TLS_KEY=$TLS_DIR/unifimon.key
            if [[ ! -s $TLS_CERT ]]; then
                install -d -o root -g root -m 700 "$TLS_DIR"
                local cn=$SERVER_NAME; [[ $cn == _ ]] && cn=$(hostname -f 2>/dev/null || hostname)
                openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 825 \
                    -subj "/CN=$cn" -addext "subjectAltName=DNS:$cn" \
                    -keyout "$TLS_KEY" -out "$TLS_CERT" >/dev/null 2>&1
                chmod 600 "$TLS_KEY"; chmod 644 "$TLS_CERT"
                ok "selvsignert sertifikat for $cn ($TLS_DIR)"
            else
                ok "selvsignert sertifikat finnes ($TLS_CERT)"
            fi ;;
        none) warn "ingen TLS - siden går over HTTP. Bruk --self-signed eller --tls-cert på delte nett." ;;
    esac
}

write_nginx() {
    step "nginx"
    setup_web_auth
    make_tls
    local listen=${LISTEN:+$LISTEN:}$PORT allow_lines="" a
    for a in "${ALLOW[@]}"; do allow_lines+="    allow $a;"$'\n'; done
    local ssl_lines="" listen_opts=""
    if [[ $TLS != none ]]; then
        listen_opts=" ssl"
        ssl_lines="    ssl_certificate     $TLS_CERT;
    ssl_certificate_key $TLS_KEY;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_prefer_server_ciphers off;
    ssl_session_tickets off;"
    fi
    local auth_lines="" protect=""
    if [[ $AUTH == yes ]]; then
        protect="        auth_request /_auth;
        error_page 401 = @login;"
        auth_lines="    # innlogging med skjema: unifimon-auth på $AUTH_LISTEN
    location = /_auth {
        internal;
        proxy_pass http://$AUTH_LISTEN/auth;
        proxy_pass_request_body off;
        proxy_set_header Content-Length \"\";
        proxy_set_header Cookie \$http_cookie;
    }
    location = /login {
        limit_except GET POST { deny all; }
        client_max_body_size 4k;
        proxy_pass http://$AUTH_LISTEN/login;
        proxy_set_header X-Real-IP \$remote_addr;
        add_header X-Robots-Tag \"noindex\" always;   # stopper arv av side-headerne (CSP form-action)
    }
    location = /logout {
        limit_except GET { deny all; }
        proxy_pass http://$AUTH_LISTEN/logout;
        add_header X-Robots-Tag \"noindex\" always;
    }
    location @login { return 302 /login; }"
    fi
    install -d -m 755 /etc/nginx/snippets
    local hsts="# (ingen HSTS uten TLS)"
    [[ $TLS != none ]] && hsts='add_header Strict-Transport-Security "max-age=31536000" always;'
    cat >"$NGINX_HEADERS" <<EOF
# Managed by unifi-monitoring/install.sh
add_header Content-Security-Policy "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'" always;
add_header X-Content-Type-Options "nosniff" always;
add_header Referrer-Policy "no-referrer" always;
add_header X-Frame-Options "DENY" always;
add_header Permissions-Policy "camera=(), microphone=(), geolocation=()" always;
add_header Cross-Origin-Resource-Policy "same-origin" always;
$hsts
EOF
    chmod 644 "$NGINX_HEADERS"
    local tmp; tmp=$(mktemp /etc/nginx/.unifimon.XXXXXX)
    cat >"$tmp" <<EOF
# $MARKER
# Samleside for UniFi-overvåking. Endres med install.sh, ikke for hånd.
server {
    listen $listen$listen_opts;
    server_name $SERVER_NAME;
    root $WEB_DIR;
    index index.html;
    server_tokens off;
    autoindex off;
    charset utf-8;

$ssl_lines

    # bare angitte nett (gjelder også innloggingssiden)
${allow_lines}    deny all;

    # sikkerhetsheadere (add_header i en location overstyrer server-nivå, derfor include i hver)
    include $NGINX_HEADERS;

$auth_lines

    location = / {
        limit_except GET { deny all; }
$protect
        try_files /index.html =404;
        include $NGINX_HEADERS;
        add_header Cache-Control "no-cache" always;
    }
    location = /index.html {
        limit_except GET { deny all; }
$protect
        include $NGINX_HEADERS;
        add_header Cache-Control "no-cache" always;
    }
    location ~ ^/data/[a-z0-9-]+\.json\$ {
        limit_except GET { deny all; }
$protect
        default_type application/json;
        include $NGINX_HEADERS;
        add_header Cache-Control "no-store" always;
    }
    location / { return 404; }
}
EOF
    chmod 644 "$tmp"
    local had=no; [[ -f $NGINX_SITE ]] && { cp -p "$NGINX_SITE" "$NGINX_SITE.bak"; had=yes; }
    mv "$tmp" "$NGINX_SITE"
    ln -sfn "$NGINX_SITE" "$NGINX_LINK"
    if ! nginx -t >/dev/null 2>&1; then
        nginx -t || true
        if [[ $had == yes ]]; then mv "$NGINX_SITE.bak" "$NGINX_SITE"; else rm -f "$NGINX_SITE" "$NGINX_LINK"; fi
        die "nginx-oppsettet ble ikke godtatt - rullet tilbake, ingen andre nettsteder er påvirket"
    fi
    rm -f "$NGINX_SITE.bak"
    systemctl enable --now nginx >/dev/null 2>&1 || true
    systemctl reload nginx
    ok "$NGINX_SITE (port $PORT, ${#ALLOW[@]} tillatte nett, innlogging: $AUTH, TLS: $TLS)"
}

# =============================================================================
#  CONTROLLERE
# =============================================================================
valid_name() { [[ $1 =~ ^[a-z0-9][a-z0-9-]{0,30}$ ]]; }

test_login() {  # test_login host user pwfile insecure -> 0/1
    local out rc=0
    # shellcheck disable=SC2086  # $4 er tom eller --insecure
    out=$(timeout 30 python3 "$SRC_DIR/check_unifi_devices.py" -H "$1" -u "$2" -P "$3" $4 --list-sites 2>&1 || exit $?) || rc=$?
    if (( rc == 0 )); then
        ok "innlogging OK - $(printf '%s\n' "$out" | wc -l) siter"
        return 0
    fi
    warn "$(printf '%s\n' "$out" | tail -1)"
    return 1
}

add_controller() {
    step "Ny controller"
    local name title host user insecure ignore fresh pw
    while :; do
        local existing=("$CTRL_DIR"/*.env); [[ -e ${existing[0]} ]] || existing=()
        ask "Kortnavn (a-z, 0-9, -), brukes i filnavn" "ctrl$(( ${#existing[@]} + 1 ))"
        name=$REPLY
        valid_name "$name" || { warn "ugyldig navn"; continue; }
        [[ -e $CTRL_DIR/$name.env ]] && { warn "$name finnes fra før"; continue; }
        break
    done
    ask "Visningsnavn på samlesiden" "Controller ${name#ctrl}"; title=$REPLY
    while :; do
        ask "Adresse (host:port)" ""; host=$REPLY
        [[ $host =~ ^[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] && break
        warn "skriv f.eks. unifi1.firma.no:11443"
    done
    [[ $host == *:* ]] || host+=":11443"
    ask "Bruker (lokal View Only)" "svc-monitoring"; user=$REPLY
    insecure=""
    confirm "Selvsignert sertifikat på controlleren (--insecure)?" n && insecure="--insecure"
    ask "Ignorer enheter (regex, - = ingen)" '^(STAGED|SPARE|DECOM|RMA)-'; ignore=$REPLY
    [[ -z $ignore || $ignore == - ]] && ignore='(?!)'   # tom regex ville matchet alt; (?!) matcher ingenting
    python3 -c 'import re,sys; re.compile(sys.argv[1])' "$ignore" 2>/dev/null || die "ugyldig regex: $ignore"
    ask "Minutter før en feil regnes som kjent (--fresh)" 30; fresh=$REPLY
    [[ $fresh =~ ^[0-9]+$ ]] || die "--fresh må være et tall"

    local tmp; tmp=$(mktemp "$CTRL_DIR/.pw.XXXXXX"); chmod 600 "$tmp"
    while :; do
        read -r -s -p "  Passord for $user: " pw </dev/tty; echo
        [[ -n $pw ]] || { warn "tomt passord"; continue; }
        printf '%s\n' "$pw" >"$tmp"
        if test_login "$host" "$user" "$tmp" "$insecure"; then break; fi
        confirm "Prøve igjen?" j || { rm -f "$tmp"; die "controller ikke lagt til"; }
    done
    unset pw
    mv "$tmp" "$CTRL_DIR/$name.pw"; chown root:root "$CTRL_DIR/$name.pw"; chmod 600 "$CTRL_DIR/$name.pw"

    local env; env=$(mktemp "$CTRL_DIR/.env.XXXXXX")
    {
        echo "# $MARKER"
        # enkle anførselstegn: systemd tolker ikke \ i dem, så regex kan inneholde \d osv.
        printf "HOST='%s'\nUSERNAME='%s'\nTITLE='%s'\nIGNORE='%s'\nFRESH='%s'\nINSECURE='%s'\n" \
            "$host" "$user" "${title//\'/}" "${ignore//\'/}" "$fresh" "$insecure"
    } >"$env"
    chmod 600 "$env"; mv "$env" "$CTRL_DIR/$name.env"
    ok "$CTRL_DIR/$name.env og $name.pw (root, 600)"

    render_dashboard
    systemctl enable --now "unifimon@$name.timer" >/dev/null
    systemctl start "unifimon@$name.service" || true
    sleep 1
    if [[ -s $DATA_DIR/$name.json ]]; then ok "første kjøring OK: $DATA_DIR/$name.json"
    else warn "ingen JSON ennå - se: journalctl -u unifimon@$name.service"; fi
}

remove_controller() {
    local name=${1-}; valid_name "$name" || die "bruk: install.sh remove NAVN"
    [[ -e $CTRL_DIR/$name.env ]] || die "finner ikke controlleren $name"
    systemctl disable --now "unifimon@$name.timer" >/dev/null 2>&1 || true
    rm -f "$CTRL_DIR/$name.env" "$CTRL_DIR/$name.pw" "$DATA_DIR/$name.json"
    render_dashboard
    ok "$name fjernet"
}

controller_passwd() {
    local name=${1-}; valid_name "$name" || die "bruk: install.sh passwd NAVN  (se: install.sh list)"
    local env=$CTRL_DIR/$name.env; [[ -e $env ]] || die "finner ikke controlleren $name"
    local host user insecure pw
    host=$(sed -n "s/^HOST=['\"]\(.*\)['\"]\$/\1/p" "$env")
    user=$(sed -n "s/^USERNAME=['\"]\(.*\)['\"]\$/\1/p" "$env")
    insecure=$(sed -n "s/^INSECURE=['\"]\(.*\)['\"]\$/\1/p" "$env")
    step "Nytt passord for $name ($user@$host)"
    local tmp; tmp=$(mktemp "$CTRL_DIR/.pw.XXXXXX"); chmod 600 "$tmp"
    while :; do
        read -r -s -p "  Nytt passord: " pw </dev/tty; echo
        [[ -n $pw ]] || { warn "tomt passord"; continue; }
        printf '%s\n' "$pw" >"$tmp"
        test_login "$host" "$user" "$tmp" "$insecure" && break
        confirm "Prøve igjen?" j || { rm -f "$tmp"; die "passordet er ikke endret"; }
    done
    unset pw
    mv "$tmp" "$CTRL_DIR/$name.pw"; chown root:root "$CTRL_DIR/$name.pw"; chmod 600 "$CTRL_DIR/$name.pw"
    ok "lagret - brukes fra neste kjøring (spørres $(every))"
}

web_passwd() {
    [[ -f $AUTH_UNIT ]] || die "innlogging er ikke satt opp (installert med --no-auth?)"
    local user=${1:-$AUTH_USER} pw pw2
    [[ $user =~ ^[A-Za-z0-9._@-]{1,64}$ ]] || die "ugyldig brukernavn: $user"
    step "Passord for $user på samlesiden"
    read -r -s -p "  Nytt passord (tomt = lag et tilfeldig): " pw </dev/tty; echo
    if [[ -z $pw ]]; then pw=$(new_pw); GENERATED_PW=$pw
    else
        read -r -s -p "  Gjenta passordet: " pw2 </dev/tty; echo
        [[ $pw == "$pw2" ]] || die "passordene er ulike"
        (( ${#pw} >= 12 )) || die "bruk minst 12 tegn"
    fi
    local h; h=$(printf '%s\n' "$pw" | hash_pw); unset pw pw2
    local tmp; tmp=$(mktemp "$CONF_DIR/.users.XXXXXX"); chmod 600 "$tmp"
    { grep -v "^$user:" "$WEB_USERS" 2>/dev/null || true; printf '%s:%s\n' "$user" "$h"; } >"$tmp"
    mv "$tmp" "$WEB_USERS"
    systemctl restart unifimon-auth
    ok "$user lagret. Eksisterende innlogginger for $user er logget ut."
    [[ -n ${GENERATED_PW-} ]] && echo "  Passord: $GENERATED_PW  ${Y}(lagre det nå - vises ikke igjen)${N}"
    return 0
}

web_users() { step "Brukere på samlesiden"; [[ -s $WEB_USERS ]] && cut -d: -f1 "$WEB_USERS" | sed 's/^/  /' || info "ingen"; }

web_del() {
    local user=${1-}; [[ -n $user ]] || die "bruk: install.sh web-del BRUKER"
    grep -q "^$user:" "$WEB_USERS" 2>/dev/null || die "finner ikke $user"
    (( $(grep -c . "$WEB_USERS") > 1 )) || die "kan ikke slette siste bruker (bruk --no-auth for å slå av innlogging)"
    local tmp; tmp=$(mktemp "$CONF_DIR/.users.XXXXXX"); chmod 600 "$tmp"
    grep -v "^$user:" "$WEB_USERS" >"$tmp" || true; mv "$tmp" "$WEB_USERS"
    systemctl restart unifimon-auth; ok "$user slettet og logget ut"
}

web_logout_all() {
    (umask 077; openssl rand -hex 32 >"$WEB_SECRET.tmp"); mv "$WEB_SECRET.tmp" "$WEB_SECRET"
    systemctl restart unifimon-auth; ok "ny nøkkel - alle er logget ut og må logge inn på nytt"
}

list_controllers() {
    step "Controllere (spørres $(every))"
    local f any=no
    for f in "$CTRL_DIR"/*.env; do
        [[ -e $f ]] || continue; any=yes
        local n; n=$(basename "$f" .env)
        local host; host=$(sed -n "s/^HOST=['\"]\(.*\)['\"]\$/\1/p" "$f")
        local age="-" st="ingen data"
        if [[ -s $DATA_DIR/$n.json ]]; then
            age=$(( $(date +%s) - $(stat -c %Y "$DATA_DIR/$n.json") ))s
            st=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["status"])' "$DATA_DIR/$n.json" 2>/dev/null || echo "?")
        fi
        printf '  %-12s %-32s %-9s oppdatert for %s siden   timer: %s\n' "$n" "$host" "$st" "$age" \
            "$(systemctl is-active "unifimon@$n.timer" 2>/dev/null || true)"
    done
    [[ $any == yes ]] || info "ingen controllere - legg til med: sudo ./install.sh add"
}

# =============================================================================
#  KOMMANDOER
# =============================================================================
ask_web_settings() {
    step "Samlesiden"
    if (( ${#ALLOW[@]} == 0 )); then
        ask "Nett som får åpne siden (mellomrom mellom)" "10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"
        read -r -a ALLOW <<<"$REPLY"
    fi
    local a; for a in "${ALLOW[@]}"; do
        [[ $a =~ ^[0-9a-fA-F.:]+(/[0-9]{1,3})?$ ]] || die "ugyldig nett: $a"
    done
    [[ $PORT =~ ^[0-9]+$ ]] && (( PORT > 0 && PORT < 65536 )) || die "ugyldig port: $PORT"
    [[ $PORT == 80 && $TLS != none ]] && die "TLS på port 80 virker ikke i nettleseren - bruk --port 443"
    valid_interval "$INTERVAL" || die "ugyldig intervall: $INTERVAL (velg en av: $INTERVALS)"
    if [[ ! -f $SETTINGS && $INTERVAL_SET == no ]]; then ask_interval; fi
    if [[ $TLS == none && ! -f $SETTINGS ]]; then
        if [[ $PORT == 80 ]]; then
            warn "port 80 = HTTP uten kryptering. For HTTPS: --port 443 --self-signed (eller --tls-cert/--tls-key)"
        else
            confirm "Lage selvsignert sertifikat (HTTPS)?" j && TLS=self-signed
        fi
    fi
    ok "port $PORT, nett: ${ALLOW[*]}, innlogging: $AUTH, TLS: $TLS, henter $(every)"
}

show_plan() {
    step "Plan"
    cat <<EOF
  Bruker:        $APP_USER (system, uten skall)
  Script:        $SCRIPT (root)
  Passord:       $CTRL_DIR/<navn>.pw (root 600, til tjenesten via LoadCredential)
  Kjøring:       systemd unifimon@<navn>.timer, $(every), med sandkasse
  Data:          $DATA_DIR/<navn>.json
  Samleside:     $WEB_DIR/index.html via nginx ($NGINX_SITE)
                 port $PORT, nett: ${ALLOW[*]}, innlogging: $AUTH, TLS: $TLS
  Endres ikke:   andre nginx-nettsteder, eksisterende pakker (ingen oppgradering), cron
EOF
}

cmd_install() {
    preflight
    ask_web_settings
    show_plan
    [[ $CHECK_ONLY == yes ]] && { ok "--check: ingenting er endret"; exit 0; }
    confirm "Fortsette?" j || die "avbrutt"
    save_settings
    install_packages
    create_user_dirs
    write_units
    deploy_files
    write_nginx
    if ! ls "$CTRL_DIR"/*.env >/dev/null 2>&1; then
        while :; do add_controller; confirm "Legge til en controller til?" n || break; done
    else
        check_timer_override; restart_timers
        ok "eksisterende controllere beholdt"
    fi
    list_controllers
    finish
}

cmd_update() {
    preflight
    create_user_dirs; write_units; check_timer_override; deploy_files; write_nginx; restart_timers
    ok "oppdatert"; list_controllers
    if [[ -n ${GENERATED_PW-} ]]; then
        echo; echo "  Innlogging på siden er nå et skjema. Ny bruker: $AUTH_USER / $GENERATED_PW"
        echo "  ${Y}Lagre passordet nå - det vises ikke igjen. Bytt med: sudo $0 web-passwd${N}"
    fi
}

cmd_uninstall() {
    [[ $EUID -eq 0 ]] || die "kjør med sudo/root"
    confirm "Fjerne UniFi-samlesiden${PURGE:+ og alle innstillinger/passord}?" n || die "avbrutt"
    local f
    for f in "$CTRL_DIR"/*.env; do [[ -e $f ]] && systemctl disable --now "unifimon@$(basename "$f" .env).timer" >/dev/null 2>&1 || true; done
    systemctl disable --now unifimon-auth >/dev/null 2>&1 || true
    rm -f "$SERVICE" "$TIMER" "$AUTH_UNIT"; systemctl daemon-reload
    if [[ -f $NGINX_SITE ]] && grep -q "$MARKER" "$NGINX_SITE"; then
        rm -f "$NGINX_LINK" "$NGINX_SITE" "$HTPASSWD" "$NGINX_HEADERS"; nginx -t >/dev/null 2>&1 && systemctl reload nginx || true
    fi
    rm -rf "$APP_DIR" "$WEB_DIR" "$STATE_DIR"
    if [[ -n ${PURGE-} ]]; then
        rm -rf "$CONF_DIR" "$TLS_DIR"
        id "$APP_USER" >/dev/null 2>&1 && userdel "$APP_USER" || true
        ok "alt fjernet, også innstillinger og passord"
    else
        ok "fjernet. Innstillinger og passord er beholdt i $CONF_DIR (bruk --purge for å slette)"
    fi
}

finish() {
    local proto=http; [[ $TLS != none ]] && proto=https
    local ip; ip=$( (hostname -I 2>/dev/null || true) | awk '{print $1}')
    local host=$SERVER_NAME; [[ $host == _ ]] && host=${ip:-<server>}
    step "Ferdig"
    echo "  Samleside: $proto://$host:$PORT/"
    if [[ -n ${GENERATED_PW-} ]]; then
        echo "  Innlogging på siden: $AUTH_USER / $GENERATED_PW"
        echo "  ${Y}Lagre passordet i passordhvelvet nå - det vises ikke igjen.${N}"
    fi
    echo "  Logg:      journalctl -u 'unifimon@*' --since -10min"
    echo "  Ny controller: sudo $0 add      Status: sudo $0 list"
}

# ---------- argumenter ----------
load_settings      # lagrede verdier først, så valg på kommandolinjen går foran
CMD=install PURGE="" INTERVAL_SET=no ALLOW_SET=no
args=()
while (( $# )); do
    case $1 in
        install|add|remove|list|update|uninstall|interval|passwd|web-passwd|web-users|web-del|web-logout-all) CMD=$1 ;;
        --port) PORT=${2:?}; shift ;;
        --listen) LISTEN=${2:?}; shift ;;
        --allow) [[ $ALLOW_SET == yes ]] || ALLOW=(); ALLOW_SET=yes; ALLOW+=("${2:?}"); shift ;;
        --interval) INTERVAL=${2:?}; INTERVAL_SET=yes; shift ;;
        --server-name) SERVER_NAME=${2:?}; shift ;;
        --tls-cert) TLS=custom TLS_CERT=${2:?}; shift ;;
        --tls-key) TLS_KEY=${2:?}; shift ;;
        --self-signed) TLS=self-signed ;;
        --no-auth) AUTH=no ;;
        --auth) AUTH=yes ;;
        --check) CHECK_ONLY=yes ;;
        --purge) PURGE=yes ;;
        -y|--yes) ASSUME_YES=yes ;;
        -h|--help) awk '/^# =====/{if(++n==3) exit; next} n==2{sub(/^# ?/,""); print}' "${BASH_SOURCE[0]}"; exit 0 ;;
        -*) die "ukjent valg: $1 (se --help)" ;;
        *) args+=("$1") ;;
    esac
    shift
done

case $CMD in
    install)   cmd_install ;;
    interval)  [[ $EUID -eq 0 ]] || die "kjør med sudo/root"; cmd_interval "${args[0]-}" ;;
    passwd)    [[ $EUID -eq 0 ]] || die "kjør med sudo/root"; controller_passwd "${args[0]-}" ;;
    web-passwd) [[ $EUID -eq 0 ]] || die "kjør med sudo/root"; web_passwd "${args[0]-}" ;;
    web-users) [[ $EUID -eq 0 ]] || die "kjør med sudo/root"; web_users ;;
    web-del)   [[ $EUID -eq 0 ]] || die "kjør med sudo/root"; web_del "${args[0]-}" ;;
    web-logout-all) [[ $EUID -eq 0 ]] || die "kjør med sudo/root"; web_logout_all ;;
    add)       [[ $EUID -eq 0 ]] || die "kjør med sudo/root"
               [[ -f $SERVICE ]] || die "kjør install først"; add_controller; list_controllers ;;
    remove)    [[ $EUID -eq 0 ]] || die "kjør med sudo/root"; remove_controller "${args[0]-}" ;;
    list)      list_controllers ;;
    update)    cmd_update ;;
    uninstall) cmd_uninstall ;;
esac
