#!/usr/bin/env bash
#
# NovaPanel Installer
# -------------------
# Installs the NovaPanel hosting control panel on a fresh Ubuntu host.
# This script is open source (MIT) so you can audit exactly what runs;
# the panel binary it downloads is closed source and licensed
# separately.
#
# Documents:
#   EULA           https://novapanel.dev/eula     (governs use of the panel binary)
#   Terms          https://novapanel.dev/terms    (commercial: billing, refunds, etc.)
#   Privacy        https://novapanel.dev/privacy  (data handling)
#   Source         https://github.com/teriyakiuk/novapanel-installer
#
# Running this installer constitutes acceptance of the EULA per its
# section 1. The licence notice is also displayed at the start of an
# interactive run.
#
set -uo pipefail
# Note: not using 'set -e' because many apt/service commands return non-zero
# on idempotent operations (already installed, already running, etc.)

# Curl-pipe-bash trick. When invoked as `curl ... | sudo bash`, stdin is
# the script bytes themselves — bash reads us from the pipe AND the
# script's interactive `read` prompts have nowhere real to read from.
# Naively doing `exec </dev/tty` would also break bash's own reading of
# the rest of the script (would try to read more lines from the now-
# disconnected pipe and hang).
#
# Bulletproof fix: detect "stdin isn't a tty AND a real tty is reachable
# AND we have curl", re-download the script to disk, then re-exec from
# the disk copy with /dev/tty wired up as stdin. After re-exec, bash
# reads the script from a regular file and `read` prompts work normally.
#
# "A real tty is reachable" means /dev/tty can actually be OPENED. Testing
# with -r only checks the device node's permissions, which pass even when
# the process has no controlling terminal (cloud-init, CI jobs, `lxc exec`,
# `ssh host 'curl ... | bash'`); the exec below then failed and the install
# died on its first line.
if [[ ! -t 0 ]] && { : </dev/tty; } 2>/dev/null && command -v curl >/dev/null; then
    TMPSELF=$(mktemp /tmp/novapanel-install-XXXXXX.sh)
    if curl -fsSL "${LICENSE_SERVER_BOOTSTRAP:-https://license.novapanel.dev}/install.sh" -o "$TMPSELF" 2>/dev/null \
        && [[ -s "$TMPSELF" ]]; then
        chmod +x "$TMPSELF"
        # Drain whatever's left of the original curl pipe in the
        # background so curl doesn't end with 'curl: (23) Failure
        # writing output to destination' after the install is done.
        # The drain process is inherited by the exec'd bash and runs
        # silently to completion (curl finishes writing, drain exits).
        cat >/dev/null </dev/stdin &
        # We're already running as root via the outer 'sudo bash' (or
        # the user ran us as root directly). Don't sudo again — it can
        # hang on password prompts or tty re-allocation. Plain `exec
        # bash` from disk with /dev/tty wired up is enough.
        exec bash "$TMPSELF" "$@" </dev/tty
    fi
    rm -f "$TMPSELF"
    # Fall through to non-interactive mode if the re-download failed —
    # better degraded than completely stuck.
fi

# ─────────────────────────────────────────────────────────
# NovaPanel Installer (CDN edition)
# The Modern Hosting Control Panel
# https://novapanel.dev
#
# Usage:
#   Interactive:    curl -fsSL https://license.novapanel.dev/install.sh | sudo bash
#   Quick:          curl -fsSL https://license.novapanel.dev/install.sh | sudo bash -s -- --quick
#   With Pro key:   curl -fsSL https://license.novapanel.dev/install.sh | sudo bash -s -- --key NOVA-xxxx-...
#
# Differences from scripts/bootstrap.sh (the source-tree dev installer):
#   - No Go toolchain install (binary is pre-built and downloaded)
#   - No git clone of NovaPanel (closed-source distribution)
#   - No SPA / migration / template copy (binary contains them via go:embed)
#   - Adds license fetch (community auto-issue or provided Pro key)
#     and license-gated CDN download of the binary
# Everything else (Postgres, Redis, Caddy + WAF, MariaDB, phpMyAdmin,
# Roundcube, PHP, Node, Python, Postfix+Dovecot, vsftpd, PowerDNS,
# ClamAV, SSL prompts, full Caddyfile with welcome page) is identical
# to bootstrap.sh.
# ─────────────────────────────────────────────────────────

LICENSE_SERVER="${LICENSE_SERVER:-https://license.novapanel.dev}"
NOVA_VERSION="dev"  # overwritten by the manifest fetched from the CDN
NOVA_USER="novapanel"
NOVA_DIR="/opt/novapanel"
NOVA_LOG="/var/log/novapanel"
NOVA_DATA="/var/lib/novapanel"
NOVA_LICENSE_DIR="/etc/novapanel"
PROVIDED_KEY=""
DB_NAME="novapanel"
DB_USER="novapanel"

# Secrets — preserved across re-runs. If the panel is already
# installed, the existing .env already contains DB_PASS, JWT_SECRET,
# PDNS_PASS, PDNS_API_KEY that real services (PostgreSQL, PowerDNS,
# the Go binary) are authenticating with. Regenerating them on every
# bootstrap run would lock the panel out of its own database. New
# values are only minted when no existing config is found.
EXISTING_ENV="${NOVA_DIR}/config/.env"
# Default to empty so the `-z` checks below don't hit `set -u` on a
# fresh VPS where the .env block doesn't exist yet.
DB_PASS=""
JWT_SECRET=""
PDNS_PASS=""
PDNS_API_KEY=""
if [ -f "$EXISTING_ENV" ]; then
    DB_PASS=$(grep -E '^DB_PASS=' "$EXISTING_ENV" | cut -d= -f2- | tr -d '"' || echo "")
    JWT_SECRET=$(grep -E '^JWT_SECRET=' "$EXISTING_ENV" | cut -d= -f2- | tr -d '"' || echo "")
    PDNS_PASS=$(grep -E '^PDNS_PASS=' "$EXISTING_ENV" | cut -d= -f2- | tr -d '"' || echo "")
    PDNS_API_KEY=$(grep -E '^PDNS_API_KEY=' "$EXISTING_ENV" | cut -d= -f2- | tr -d '"' || echo "")
fi
# Mint any secret that's still empty — first install, or a partial
# .env left behind by a previous failed run.
[ -z "$DB_PASS" ]      && DB_PASS=$(openssl rand -base64 32 | tr -dc 'a-zA-Z0-9' | head -c 32)
[ -z "$JWT_SECRET" ]   && JWT_SECRET=$(openssl rand -base64 64 | tr -dc 'a-zA-Z0-9' | head -c 64)
[ -z "$PDNS_PASS" ]    && PDNS_PASS=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
[ -z "$PDNS_API_KEY" ] && PDNS_API_KEY=$(openssl rand -hex 24)

# Defaults
ADMIN_EMAIL="admin@novapanel.local"
ADMIN_USER="admin"
ADMIN_PASS=""
HOSTNAME_SET=""
INSTALL_PHP="yes"
INSTALL_NODEJS="yes"
INSTALL_PYTHON="yes"
INSTALL_DNS="yes"
INSTALL_MAIL="yes"
INSTALL_FTP="yes"
INSTALL_CLAMAV="yes"
SETUP_SSL="no"
SSL_DOMAIN=""
QUICK_MODE="no"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BLUE='\033[0;34m'
MAGENTA='\033[0;35m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# ── Box drawing ────────────────────────────────────────────
# The banner/info/summary boxes are fixed-width. Their content carries colour
# codes AND variable-length values (version, hostname, IP, email), so padding by
# raw string length lands the right border in a different column on every box —
# that is the ragged/"incomplete" right edge. These helpers pad by VISIBLE width
# (ANSI stripped) and ALWAYS draw the right border, so the edge stays flush.
NOVA_BOX_W=52   # inner width of the single-line info/summary boxes
NOVA_BAN_W=57   # inner width of the double-line banner

# Visible column width of an `echo -e` string: expand escapes, strip ANSI SGR,
# count characters. ⚡ is one rune but two columns, so bump for it. (Assumes a
# UTF-8 locale, which every supported Ubuntu/Debian install has.)
_vislen() {
    # Force a UTF-8 ctype so ${#s} counts runes, not bytes, even if the installer
    # was invoked under a C locale (C.UTF-8 is built into glibc on 26.04+).
    local LC_ALL=C.UTF-8 LC_CTYPE=C.UTF-8
    local s n
    s=$(printf '%b' "$1" | sed $'s/\x1b\\[[0-9;]*m//g')
    n=${#s}
    case "$s" in *⚡*) n=$((n + 1)) ;; esac
    printf '%s' "$n"
}
# Repeat a (possibly multibyte) box char N times — tr is byte-oriented and would
# mangle ─/═, so build the run by concatenation.
_rule() { local n="$1" ch="$2" i=0 out=''; while [ "$i" -lt "$n" ]; do out="$out$ch"; i=$((i + 1)); done; printf '%s' "$out"; }

boxtop() { echo -e "  ${1:-$CYAN}┌$(_rule "$NOVA_BOX_W" '─')┐${NC}"; }
boxmid() { echo -e "  ${1:-$CYAN}├$(_rule "$NOVA_BOX_W" '─')┤${NC}"; }
boxbot() { echo -e "  ${1:-$CYAN}└$(_rule "$NOVA_BOX_W" '─')┘${NC}"; }
boxline() {
    local content="$1" color="${2:-$CYAN}" vis pad
    vis=$(_vislen "$content")
    pad=$(( NOVA_BOX_W - 1 - vis )); [ "$pad" -lt 0 ] && pad=0
    echo -e "  ${color}│${NC} ${content}$(printf '%*s' "$pad" '')${color}│${NC}"
}

banner_top() { echo -e "    ${1:-$CYAN}╔$(_rule "$NOVA_BAN_W" '═')╗${NC}"; }
banner_bot() { echo -e "    ${1:-$CYAN}╚$(_rule "$NOVA_BAN_W" '═')╝${NC}"; }
banner_line() {
    local content="$1" color="${2:-$CYAN}" vis pad
    vis=$(_vislen "$content")
    pad=$(( NOVA_BAN_W - 1 - vis )); [ "$pad" -lt 0 ] && pad=0
    echo -e "    ${color}║${NC} ${content}$(printf '%*s' "$pad" '')${color}║${NC}"
}

INSTALL_LOG="/tmp/novapanel-install.log"
# Created 600, in a subshell so the umask does not leak into the rest of the
# script. This log lives in /tmp and records every command the installer runs,
# and some of those carry database passwords -- on a hosting panel, "any local
# user who can read /tmp" is every customer with shell or FTP access.
( umask 077; : > "$INSTALL_LOG" )
chmod 600 "$INSTALL_LOG" 2>/dev/null || true

log()  { echo -e "  ${GREEN}✓${NC} $1"; }
warn() { echo -e "  ${YELLOW}⚠${NC} $1"; }
err()  { echo -e "  ${RED}✗${NC} $1"; exit 1; }
info() { echo -e "  ${DIM}$1${NC}"; }

# Silent step execution with spinner
SPIN_PID=""
start_spinner() {
    local msg="$1"
    (
        chars='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'
        while true; do
            for (( i=0; i<${#chars}; i++ )); do
                printf "\r  ${CYAN}${chars:$i:1}${NC} ${msg}" >&2
                sleep 0.1
            done
        done
    ) &
    SPIN_PID=$!
}

stop_spinner() {
    local msg="$1"
    local status="${2:-ok}"
    if [[ -n "$SPIN_PID" ]]; then
        kill $SPIN_PID 2>/dev/null
        wait $SPIN_PID 2>/dev/null || true
        SPIN_PID=""
    fi
    if [[ "$status" == "ok" ]]; then
        printf "\r  ${GREEN}✓${NC} ${msg}%*s\n" $((60 - ${#msg})) ""
    else
        printf "\r  ${YELLOW}⚠${NC} ${msg}%*s\n" $((60 - ${#msg})) ""
    fi
}

# Run a command silently, log output to file
run() {
    # Inline passwords are stripped from the logged command. The file mode is
    # the real defence; this is so a log pasted into a support request or a bug
    # report does not carry the database credentials with it.
    echo "── $(date '+%H:%M:%S') ── $(printf '%s' "$*" | sed -E "s/(PASSWORD|IDENTIFIED BY)[[:space:]]+.[^']*./\1 [redacted]/gI")" >> "$INSTALL_LOG"
    "$@" >> "$INSTALL_LOG" 2>&1
    return $?
}

step() {
    CURRENT_STEP=$((CURRENT_STEP + 1))
    local pct=$((CURRENT_STEP * 100 / TOTAL_STEPS))
    local bar_len=30
    local filled=$((pct * bar_len / 100))
    local empty=$((bar_len - filled))
    local bar=$(printf "%${filled}s" | tr ' ' '█')$(printf "%${empty}s" | tr ' ' '░')
    echo ""
    echo -e "  ${DIM}[${bar}] ${pct}%${NC}   ${BOLD}$1${NC}"
}

# ── Platform detection ──────────────────────────────
# Single source of truth for distro-specific behaviour. Anything that differs
# between Ubuntu and Debian (repos, package names) keys off these vars instead
# of assuming Ubuntu. Run once so the preflight banner and the install steps
# below always agree. (Verified the script uses none of os-release's own var
# names — ID/NAME/VERSION/… — so sourcing it can't clobber anything.)
detect_platform() {
    if [[ -r /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        OS_ID="${ID:-}"
        OS_VER="${VERSION_ID:-}"
        # VERSION_CODENAME exists on modern Debian/Ubuntu; fall back to
        # lsb_release, then leave blank (repo setup degrades with a warning).
        CODENAME="${VERSION_CODENAME:-$(lsb_release -cs 2>/dev/null || echo '')}"
        OS_PRETTY="${PRETTY_NAME:-${ID:-unknown} ${VERSION_ID:-}}"
        OS_LIKE="${ID_LIKE:-}"
    else
        OS_ID=""; OS_VER=""; CODENAME=""; OS_PRETTY="$(uname -s)"; OS_LIKE=""
    fi
    ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"
    if command -v apt-get >/dev/null 2>&1; then PKG="apt-get"; else PKG=""; fi
}

# require_supported_os normalises apt-based derivatives (Mint, Pop!_OS, …)
# onto their Ubuntu/Debian base via ID_LIKE, and stops — with a reason — on
# anything we can't support, instead of crashing mid-install.
require_supported_os() {
    case "$OS_ID" in
        ubuntu) ;;
        debian)
            # Debian 11 and older are end-of-life: their PHP, PostgreSQL and
            # security packages were taken off the mirrors, so the install would
            # fail halfway. Testing/sid have no VERSION_ID and pass.
            if [[ "${OS_VER%%.*}" =~ ^[0-9]+$ ]] && (( ${OS_VER%%.*} < 12 )); then
                err "${OS_PRETTY} is end-of-life and its PHP and PostgreSQL packages are no longer available. NovaPanel requires Debian 12/13 or Ubuntu 22.04/24.04/26.04."
            fi
            ;;
        *)
            if [[ " ${OS_LIKE} " == *ubuntu* ]]; then
                warn "Detected ${OS_PRETTY} — treating as Ubuntu-compatible (apt derivative)."
                OS_ID="ubuntu"
                [[ -n "${UBUNTU_CODENAME:-}" ]] && CODENAME="$UBUNTU_CODENAME"
            elif [[ " ${OS_LIKE} " == *debian* ]]; then
                warn "Detected ${OS_PRETTY} — treating as Debian-compatible (apt derivative)."
                OS_ID="debian"
            else
                err "Unsupported OS: ${OS_PRETTY:-unknown}. NovaPanel requires Ubuntu 22.04/24.04/26.04 or Debian 12/13 (or an apt-based derivative)."
            fi
            ;;
    esac
    [[ -n "$PKG" ]] || err "apt-get not found — the installer only supports apt-based distributions (Debian/Ubuntu)."
}

# setup_php_repo wires Ondřej Surý's PHP repository for the running distro.
# packages.sury.org now serves BOTH Debian AND modern Ubuntu (Resolute/26.04 and
# newer) — Ondřej deprecated the Launchpad PPA, which is now Jammy/Noble-only. So we
# PREFER sury.org for the running codename, and on Ubuntu fall back to the legacy PPA
# if sury doesn't (yet) serve that codename. Success is confirmed by php8.3-fpm being
# resolvable, not by the repo add alone. Returns non-zero so the caller can skip PHP
# loudly rather than install a broken set. (History: Ubuntu 26.04 "resolute" installs
# failed here because the PPA has no resolute Release file — sury.org is the fix.)
setup_php_repo() {
    [[ -n "$CODENAME" ]] || { echo "setup_php_repo: no codename for the PHP repo" >> "$INSTALL_LOG"; return 1; }

    # 1) sury.org (canonical for Debian + Ubuntu 26.04+). Clear any stale ondrej PPA
    #    source a previous (failed) run may have left — on Resolute it has no Release
    #    file and keeps every later `apt-get update` erroring.
    rm -f /etc/apt/sources.list.d/*ondrej* 2>/dev/null || true
    curl -fsSL https://packages.sury.org/php/apt.gpg -o /usr/share/keyrings/sury-php.gpg 2>>"$INSTALL_LOG" || return 1
    echo "deb [signed-by=/usr/share/keyrings/sury-php.gpg] https://packages.sury.org/php/ ${CODENAME} main" \
        > /etc/apt/sources.list.d/sury-php.list 2>>"$INSTALL_LOG" || return 1
    apt-get update -qq >>"$INSTALL_LOG" 2>&1
    if apt-cache show php8.3-fpm >/dev/null 2>&1; then
        return 0
    fi

    # 2) sury.org doesn't serve this codename — on Ubuntu, fall back to the PPA
    #    (covers Jammy/Noble). On Debian there's no PPA, so fail.
    echo "setup_php_repo: sury.org has no php8.3 for ${CODENAME}; trying ondrej PPA" >> "$INSTALL_LOG"
    rm -f /etc/apt/sources.list.d/sury-php.list
    if [[ "$OS_ID" != "debian" ]]; then
        command -v add-apt-repository >/dev/null 2>&1 || apt-get install -y -qq software-properties-common >>"$INSTALL_LOG" 2>&1
        if add-apt-repository -y ppa:ondrej/php >>"$INSTALL_LOG" 2>&1; then
            apt-get update -qq >>"$INSTALL_LOG" 2>&1
            apt-cache show php8.3-fpm >/dev/null 2>&1 && return 0
        fi
        # The PPA does not serve this release either (add-apt-repository can
        # succeed for a codename with no Release file). Remove it, or it breaks
        # every later `apt-get update` on this server, including the panel's.
        echo "setup_php_repo: ondrej PPA has no php8.3 for ${CODENAME}; removing it" >> "$INSTALL_LOG"
        rm -f /etc/apt/sources.list.d/*ondrej* 2>/dev/null || true
        apt-get update -qq >>"$INSTALL_LOG" 2>&1 || true
    fi
    return 1
}

# preflight_conflicts refuses to install over another control panel, and warns
# when a web server already holds 80/443 (NovaPanel runs Caddy there). Printed
# before the install starts so the operator can bail cleanly.
preflight_conflicts() {
    local panels=()
    [[ -d /usr/local/cpanel ]]                              && panels+=("cPanel")
    [[ -d /usr/local/psa ]]                                 && panels+=("Plesk")
    [[ -d /usr/local/CyberCP || -d /usr/local/cyberpanel ]] && panels+=("CyberPanel")
    [[ -d /usr/local/hestia ]]                              && panels+=("HestiaCP")
    [[ -d /usr/local/vesta ]]                               && panels+=("VestaCP")
    [[ -d /etc/webmin ]]                                    && panels+=("Webmin")
    [[ -d /usr/local/ispconfig ]]                           && panels+=("ISPConfig")
    [[ -d /etc/openpanel || -d /root/openpanel ]]           && panels+=("OpenPanel")

    if [[ ${#panels[@]} -gt 0 ]]; then
        echo -e "  ${RED}[ FAIL ]${NC} Conflicting control panel(s) detected: ${panels[*]}"
        err "NovaPanel can't share a server with another control panel. Use a clean OS install."
    fi

    local webservers=()
    command -v apache2 >/dev/null 2>&1 && webservers+=("Apache")
    command -v nginx   >/dev/null 2>&1 && webservers+=("nginx")

    if [[ ${#webservers[@]} -gt 0 ]]; then
        echo -e "  ${YELLOW}[ WARN ]${NC} Web server already installed: ${webservers[*]} — NovaPanel uses Caddy on 80/443."
        info "        Stop/remove ${webservers[*]} if the install can't bind those ports."
    else
        echo -e "  ${GREEN}[ OK ]${NC} No conflicting panels or web servers found."
    fi

    [[ -d /opt/novapanel ]] && info "Existing NovaPanel detected at /opt/novapanel — re-running is safe; your data is preserved."
    echo ""
}

# ── Parse Arguments ─────────────────────────────────

while [[ $# -gt 0 ]]; do
    case $1 in
        --quick)       QUICK_MODE="yes"; shift ;;
        --admin-email) ADMIN_EMAIL="$2"; shift 2 ;;
        --admin-user)  ADMIN_USER="$2"; shift 2 ;;
        --admin-pass)  ADMIN_PASS="$2"; shift 2 ;;
        --hostname)    HOSTNAME_SET="$2"; shift 2 ;;
        --ssl-domain)  SETUP_SSL="yes"; SSL_DOMAIN="$2"; shift 2 ;;
        --key)         PROVIDED_KEY="$2"; shift 2 ;;
        --license-server) LICENSE_SERVER="$2"; shift 2 ;;
        --no-php)      INSTALL_PHP="no"; shift ;;
        --no-nodejs)   INSTALL_NODEJS="no"; shift ;;
        --no-python)   INSTALL_PYTHON="no"; shift ;;
        --no-dns)      INSTALL_DNS="no"; shift ;;
        --no-mail)     INSTALL_MAIL="no"; shift ;;
        --no-ftp)      INSTALL_FTP="no"; shift ;;
        --no-clamav)   INSTALL_CLAMAV="no"; shift ;;
        --skip-waf)    SKIP_WAF="yes"; shift ;;
        --help|-h)
            echo "NovaPanel Installer v${NOVA_VERSION}"
            echo ""
            echo "Usage: curl -fsSL https://license.novapanel.dev/install.sh | sudo bash -s -- [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --quick               Non-interactive install with defaults"
            echo "  --admin-email EMAIL   Admin email address"
            echo "  --admin-user USER     Admin username"
            echo "  --admin-pass PASS     Admin password"
            echo "  --hostname HOST       Server hostname / FQDN"
            echo "  --ssl-domain DOMAIN   Enable Let's Encrypt SSL for domain"
            echo "  --key KEY             Pro licence key (empty: free Community licence)"
            echo "  --no-php              Skip PHP 8.3 installation"
            echo "  --no-nodejs           Skip Node.js + pm2 installation"
            echo "  --no-python           Skip Python + Gunicorn installation"
            echo "  --no-dns              Skip PowerDNS installation"
            echo "  --no-mail             Skip Postfix + Dovecot installation"
            echo "  --no-ftp              Skip vsftpd installation"
            echo "  --no-clamav           Skip ClamAV installation"
            echo "  -h, --help            Show this help"
            echo ""
            echo "Build the command with options: https://novapanel.dev/install"
            exit 0
            ;;
        *) shift ;;
    esac
done

# No terminal at all (cloud-init, CI, automation): the questions below would
# read their answers from stdin, which under `curl ... | bash` is the rest of
# this script. Install with the defaults instead, as --quick does, and say so.
if [[ "$QUICK_MODE" != "yes" ]] && [[ ! -t 0 ]]; then
    QUICK_MODE="yes"
    echo "  No terminal attached: installing with the defaults (as --quick)."
    echo "  Pass --admin-email, --admin-pass, --hostname to choose them."
fi

# ── Pre-checks ──────────────────────────────────────

if [[ $EUID -ne 0 ]]; then
    err "This installer must be run as root (use sudo)"
fi

# Detect the platform up front and stop cleanly on anything we don't support,
# rather than assuming Ubuntu and crashing mid-install on Debian/derivatives.
detect_platform
require_supported_os

# Check minimum resources
TOTAL_MEM=$(free -m | awk '/^Mem:/{print $2}')
TOTAL_DISK=$(df -m / | awk 'NR==2{print $4}')
if [[ $TOTAL_MEM -lt 512 ]]; then
    warn "Low memory: ${TOTAL_MEM}MB detected (1GB+ recommended)"
fi
if [[ $TOTAL_DISK -lt 5000 ]]; then
    warn "Low disk space: $((TOTAL_DISK / 1024))GB free (10GB+ recommended)"
fi

# Detect IP
SERVER_IP=$(hostname -I | awk '{print $1}')

# Best-effort early version fetch so the banner shows the real release instead of
# "dev". jq isn't installed yet, so parse the JSON with sed; the authoritative
# manifest fetch later (jq + SHA verification) is what the install actually uses.
# Kept in its own var so NOVA_VERSION stays "dev" until that authoritative fetch.
BANNER_VER=$(curl -fsSL --max-time 5 "$LICENSE_SERVER/api/v1/version/latest" 2>/dev/null \
    | grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' | head -1 \
    | sed 's/.*"\([^"]*\)"[[:space:]]*$/\1/')

clear
echo ""
banner_top
banner_line ""
banner_line "  ${BOLD}⚡ NovaPanel${NC}${BANNER_VER:+ v${BANNER_VER}}"
banner_line "  ${DIM}The Modern Hosting Control Panel${NC}"
banner_line ""
banner_bot
echo ""
boxtop "$DIM"
boxline "  OS:       ${OS_PRETTY}" "$DIM"
boxline "  Arch:     $(uname -m) (${ARCH})" "$DIM"
boxline "  Pkg:      ${PKG}" "$DIM"
boxline "  Server:   ${BOLD}${SERVER_IP}${NC}" "$DIM"
boxline "  Memory:   $(free -h | awk '/^Mem:/{print $2}')  •  Disk: $(df -h / | awk 'NR==2{print $4}') free" "$DIM"
boxline "  Kernel:   $(uname -r)" "$DIM"
boxbot "$DIM"
echo ""

# Refuse to fight another panel; warn about a web server on 80/443.
preflight_conflicts

# ── Licence notice ──────────────────────────────────
# NovaPanel is closed-source software distributed under an EULA. The
# notice below tells the operator what they're accepting; running this
# installer constitutes acceptance per the EULA's section 1 ("By
# installing or using the Software you accept this EULA.").
#
# In interactive mode we print and pause briefly. In QUICK_MODE
# (--yes) we still print so it's visible in CI logs, but we don't
# pause — automated provisioning shouldn't have to wait on a human.
echo -e "  ${BOLD}Licence${NC}"
echo -e "  ${DIM}NovaPanel is licensed under the End-User License Agreement at${NC}"
echo -e "  ${DIM}  ${NC}${CYAN}https://novapanel.dev/eula${NC}"
echo -e "  ${DIM}Privacy policy: ${NC}${CYAN}https://novapanel.dev/privacy${NC}"
echo -e "  ${DIM}Terms of service: ${NC}${CYAN}https://novapanel.dev/terms${NC}"
echo -e "  ${DIM}Continuing the installation indicates acceptance of these terms.${NC}"
echo ""
# No "press Enter to continue" pause here. It trained the user to hit Enter,
# and any extra/buffered Enter then got consumed by the first prompt below —
# skipping the admin-email question and landing on username, leaving the install
# half-configured. The licence text above stands on its own (continuing = accept),
# and Ctrl-C still aborts at any prompt. Buffered keystrokes are flushed right
# before the first prompt instead.

# ── Interactive Setup ───────────────────────────────

if [[ "$QUICK_MODE" != "yes" ]]; then
    echo -e "  ${BOLD}${BLUE}STEP 1 of 4${NC} ${BOLD}— Admin Account${NC}"
    echo -e "  ${DIM}Configure the administrator account for the panel${NC}"
    echo ""

    # Drain any keystrokes buffered while the licence was on screen (a stray
    # Enter here would otherwise be read as an empty answer and skip this prompt).
    while read -r -t 0.05 _ 2>/dev/null; do :; done

    # Admin email
    read -p "  📧 Admin email [$ADMIN_EMAIL]: " input
    [[ -n "$input" ]] && ADMIN_EMAIL="$input"

    # Admin username
    read -p "  👤 Admin username [$ADMIN_USER]: " input
    [[ -n "$input" ]] && ADMIN_USER="$input"

    # Admin password
    if [[ -z "$ADMIN_PASS" ]]; then
        while true; do
            echo ""
            read -sp "  🔑 Admin password (min 8 chars): " ADMIN_PASS
            echo ""
            if [[ ${#ADMIN_PASS} -ge 8 ]]; then
                read -sp "  🔑 Confirm password: " ADMIN_PASS_CONFIRM
                echo ""
                if [[ "$ADMIN_PASS" == "$ADMIN_PASS_CONFIRM" ]]; then
                    break
                else
                    warn "Passwords don't match, try again"
                fi
            else
                warn "Password must be at least 8 characters"
            fi
        done
    fi

    echo ""
    echo -e "  ${BOLD}${BLUE}STEP 2 of 4${NC} ${BOLD}— Server Settings${NC}"
    echo -e "  ${DIM}Configure your server hostname and SSL${NC}"
    echo ""

    # Hostname
    DEFAULT_HOST=$(hostname -f 2>/dev/null || hostname)
    read -p "  🌐 Server hostname [$DEFAULT_HOST]: " input
    HOSTNAME_SET="${input:-$DEFAULT_HOST}"

    # SSL
    echo ""
    echo -e "  ${DIM}SSL certificates secure your panel with HTTPS.${NC}"
    echo -e "  ${DIM}Requires a domain pointing to this server's IP (${SERVER_IP}).${NC}"
    read -p "  🔒 Setup Let's Encrypt SSL? (y/N): " input
    if [[ "${input,,}" == "y" ]]; then
        SETUP_SSL="yes"
        read -p "  🔒 Domain for SSL (e.g. panel.example.com): " SSL_DOMAIN
        if [[ -z "$SSL_DOMAIN" ]]; then
            SETUP_SSL="no"
            warn "No domain entered, skipping SSL"
        fi
    fi

    echo ""
    echo -e "  ${BOLD}${BLUE}STEP 3 of 4${NC} ${BOLD}— Services${NC}"
    echo -e "  ${DIM}All services are installed by default. Press Enter to${NC}"
    echo -e "  ${DIM}accept all, or type ${BOLD}c${NC}${DIM} to customize.${NC}"
    echo ""
    echo -e "  ${GREEN}✓${NC} PHP 8.3 + Composer       ${GREEN}✓${NC} Postfix + Dovecot (Email)"
    echo -e "  ${GREEN}✓${NC} Node.js 22 + pm2         ${GREEN}✓${NC} vsftpd (FTP Server)"
    echo -e "  ${GREEN}✓${NC} Python 3 + Gunicorn      ${GREEN}✓${NC} PowerDNS (DNS Server)"
    echo -e "  ${GREEN}✓${NC} ClamAV (Virus Scanner)"
    echo ""
    read -p "  Install all services? (Y/c to customize): " input
    if [[ "${input,,}" == "c" ]]; then
        echo ""
        echo -e "  ${DIM}Press Enter to keep, type 'n' to skip:${NC}"
        echo ""
        read -p "    PHP 8.3 + Composer           [Y]: " input
        [[ "${input,,}" == "n" ]] && INSTALL_PHP="no"
        read -p "    Node.js 22 + pm2             [Y]: " input
        [[ "${input,,}" == "n" ]] && INSTALL_NODEJS="no"
        read -p "    Python 3 + Gunicorn          [Y]: " input
        [[ "${input,,}" == "n" ]] && INSTALL_PYTHON="no"
        read -p "    Postfix + Dovecot (Email)    [Y]: " input
        [[ "${input,,}" == "n" ]] && INSTALL_MAIL="no"
        read -p "    vsftpd (FTP Server)          [Y]: " input
        [[ "${input,,}" == "n" ]] && INSTALL_FTP="no"
        read -p "    PowerDNS (DNS Server)        [Y]: " input
        [[ "${input,,}" == "n" ]] && INSTALL_DNS="no"
        read -p "    ClamAV (Virus Scanner)       [Y]: " input
        [[ "${input,,}" == "n" ]] && INSTALL_CLAMAV="no"
    fi

    # ── Confirmation ───────────────────────────────

    echo ""
    echo -e "  ${BOLD}${BLUE}STEP 4 of 4${NC} ${BOLD}— Review & Install${NC}"
    echo ""
    NOVA_BOX_W=60
    svc_icon() { [ "$1" == "yes" ] && echo -e "${GREEN}✓${NC}" || echo -e "${DIM}✗${NC}"; }
    boxtop
    boxline "  ${BOLD}Installation Summary${NC}"
    boxmid
    boxline ""
    boxline "  Admin:       ${GREEN}${ADMIN_EMAIL}${NC}"
    boxline "  Username:    ${GREEN}${ADMIN_USER}${NC}"
    boxline "  Hostname:    ${GREEN}${HOSTNAME_SET}${NC}"
    boxline "  SSL:         $([ "$SETUP_SSL" == "yes" ] && echo "${GREEN}${SSL_DOMAIN}${NC}" || echo "${DIM}No${NC}")"
    boxline ""
    boxline "  ${BOLD}Core:${NC}  PostgreSQL 17 • Redis • Caddy • Fail2Ban"
    boxline "  ${BOLD}Build:${NC} Go 1.23 • Node.js (build tools)"
    boxline ""
    boxline "  $(svc_icon $INSTALL_PHP) PHP    $(svc_icon $INSTALL_NODEJS) Node    $(svc_icon $INSTALL_PYTHON) Python   $(svc_icon $INSTALL_MAIL) Mail"
    boxline "  $(svc_icon $INSTALL_FTP) FTP    $(svc_icon $INSTALL_DNS) DNS     $(svc_icon $INSTALL_CLAMAV) ClamAV"
    boxline ""
    boxbot
    echo ""
    read -p "  Proceed with installation? (Y/n): " input
    [[ "${input,,}" == "n" ]] && echo "  Cancelled." && exit 0
else
    # Random, not "NovaPanel@$(date +%Y)".
    #
    # Every other secret in this script is generated with openssl rand; the
    # admin password was the one exception, and it is the credential that
    # guards the panel. A non-interactive install -- unattended provisioning,
    # or any run where the tty re-exec did not work -- produced a public panel
    # whose password is the product name and the current year.
    #
    # Nothing is lost by randomising it: the summary prints it and it is
    # written to the credentials file, exactly as before.
    [[ -z "$ADMIN_PASS" ]] && ADMIN_PASS=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 20)
    [[ -z "$ADMIN_PASS" ]] && ADMIN_PASS="Nova-$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' 
')"
    [[ -z "$HOSTNAME_SET" ]] && HOSTNAME_SET=$(hostname -f 2>/dev/null || hostname)
fi

# The hostname answer (or --hostname) names the server itself, not only its
# mail. Only a full domain name that differs from the current one is applied;
# cloud images would put the provider's name back on reboot without
# preserve_hostname.
if [[ "${HOSTNAME_SET,,}" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$ ]] && \
   [[ "${HOSTNAME_SET,,}" != "$(hostname -f 2>/dev/null || hostname)" ]]; then
    HOSTNAME_SET="${HOSTNAME_SET,,}"
    hostnamectl set-hostname "$HOSTNAME_SET" >> "$INSTALL_LOG" 2>&1 || hostname "$HOSTNAME_SET"
    sed -i '/^127\.0\.1\.1[[:space:]]/d' /etc/hosts
    echo "127.0.1.1 ${HOSTNAME_SET} ${HOSTNAME_SET%%.*}" >> /etc/hosts
    [[ -d /etc/cloud/cloud.cfg.d ]] && echo "preserve_hostname: true" > /etc/cloud/cloud.cfg.d/99-novapanel-hostname.cfg
fi

echo ""
SECONDS=0
TOTAL_STEPS=0
CURRENT_STEP=0

# Count total steps (system update, deps, go, pg, redis, caddy, mariadb, phpmyadmin, setup, build, db, config, security, start = 14 base)
TOTAL_STEPS=14
[[ "$INSTALL_NODEJS" == "yes" ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))
[[ "$INSTALL_PHP" == "yes" ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))
[[ "$INSTALL_PYTHON" == "yes" ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))
[[ "$INSTALL_DNS" == "yes" ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))
[[ "$INSTALL_CLAMAV" == "yes" ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))
[[ "$INSTALL_MAIL" == "yes" ]] && TOTAL_STEPS=$((TOTAL_STEPS + 2))  # mail + Roundcube
[[ "$INSTALL_FTP" == "yes" ]] && TOTAL_STEPS=$((TOTAL_STEPS + 1))

echo -e "  ${DIM}Full log: ${INSTALL_LOG}${NC}"

# ── 1. System Update ────────────────────────────────

step "System update"
start_spinner "Updating system packages..."
export DEBIAN_FRONTEND=noninteractive
# Ubuntu 24.04 ships needrestart which otherwise opens an interactive
# whiptail prompt after every package install ("Which services should
# be restarted?") and blocks an automated install indefinitely.
# Mode 'a' = automatic, restart whatever needs restarting without asking.
export NEEDRESTART_MODE=a
export NEEDRESTART_SUSPEND=1

# Fresh Ubuntu VPSes fire apt-daily + unattended-upgrades on first boot,
# which races our own apt-get and makes every install fail with
# "Could not get lock /var/lib/dpkg/lock-frontend". Stop + mask those
# timers for the duration of the install so we own the dpkg lock.
run systemctl stop apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service apt-daily.service apt-daily-upgrade.service 2>/dev/null || true
run systemctl mask apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true

# Wait out any apt process that's already mid-flight (e.g. fired
# before we could mask the timers). Polls up to 5 minutes then gives
# up — an installer that waits forever is worse than one that fails
# loudly with a clear message.
wait_for_apt_lock() {
    local waited=0
    while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do
        if [ $waited -ge 300 ]; then
            echo -e "${RED}Another apt/dpkg process has held the lock for 5+ minutes.${NC}" >&2
            echo -e "${YELLOW}Run 'ps aux | grep -iE \"apt|dpkg\"' to find it, then kill or wait.${NC}" >&2
            return 1
        fi
        if [ $waited -eq 0 ]; then
            echo "  Waiting for background apt/dpkg to release the lock..." >> "$INSTALL_LOG"
        fi
        sleep 2
        waited=$((waited + 2))
    done
    return 0
}
wait_for_apt_lock || exit 1

run apt-get update -qq || true
run apt-get upgrade -y -qq || true
stop_spinner "System packages updated"

# ── 2. Base Dependencies ────────────────────────────

step "Base dependencies"
start_spinner "Installing curl, git, ufw, fail2ban, build tools..."
BASE_PKGS="curl wget gnupg2 software-properties-common \
    ca-certificates lsb-release apt-transport-https \
    zip unzip git jq htop net-tools ufw fail2ban cron \
    apparmor apparmor-utils python3 python3-pip \
    python3-systemd acl sudo build-essential"
run apt-get install -y -qq $BASE_PKGS || true
# A single unavailable package makes `apt-get install` abort the WHOLE batch and
# install NONE of them — on Debian 13 this left jq (and others) missing, crashing
# license provisioning at 77%. Retry each still-missing package individually so
# one bad package can't take down the rest.
for pkg in $BASE_PKGS; do
    dpkg -s "$pkg" >/dev/null 2>&1 || apt-get install -y -qq "$pkg" >> "$INSTALL_LOG" 2>&1 \
        || echo "WARN: could not install $pkg" >> "$INSTALL_LOG"
done
run apt-get install -y -qq python3-bcrypt || pip3 install bcrypt >> "$INSTALL_LOG" 2>&1 || true
# jq parses the version manifest + license response — fail early and clearly if it
# is genuinely unavailable, rather than crashing later mid-provision.
if ! command -v jq >/dev/null 2>&1; then
    stop_spinner "jq is required but could not be installed" fail
    echo "  jq could not be installed. Check ${INSTALL_LOG} and your apt sources, then re-run the installer." >&2
    exit 1
fi
stop_spinner "Base dependencies installed"

# ── 3. Go toolchain — SKIPPED ──────────────────────
# CDN-edition installer downloads a pre-built binary; no Go needed
# on customer servers. (bootstrap.sh installs Go for source builds.)

# ── 4. PostgreSQL 17 ───────────────────────────────

step "PostgreSQL 17"
start_spinner "Installing PostgreSQL 17..."
if ! command -v psql &>/dev/null; then
    sh -c 'echo "deb http://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" > /etc/apt/sources.list.d/pgdg.list'
    wget -q -O - https://www.postgresql.org/media/keys/ACCC4CF8.asc | gpg --dearmor -o /etc/apt/trusted.gpg.d/postgresql.gpg 2>/dev/null
    run apt-get update -qq
    run apt-get install -y -qq postgresql-17 postgresql-client-17
fi
# Hard check: bail loudly if apt didn't actually install psql. Without
# this, the bootstrap used to march on, write a broken .env, fail the
# migration step, and leave the admin with a half-installed panel and
# a confusing "Migration failed on 001_initial.sql" error that was
# really "PostgreSQL never got installed".
if ! command -v psql >/dev/null 2>&1; then
    stop_spinner "PostgreSQL install failed — psql not found" fail
    echo -e "${RED}PostgreSQL 17 did not install cleanly. Check $INSTALL_LOG.${NC}" >&2
    echo -e "${YELLOW}Common causes: apt.postgresql.org unreachable, held packages, broken dpkg state.${NC}" >&2
    exit 1
fi
if ! id postgres >/dev/null 2>&1; then
    stop_spinner "PostgreSQL install failed — postgres user missing" fail
    echo -e "${RED}postgres system user not created. Rerun:${NC}" >&2
    echo "  apt-get install --reinstall postgresql-17" >&2
    exit 1
fi
# Idempotent user + db setup. Previously these ran unconditionally
# with `|| true`, which silently hid "password differs" errors on a
# re-run — the user existed with the old password, the script
# assumed success, and the panel couldn't connect on the next boot.
# Now: create only if missing, and always sync the password to
# match whatever's in .env (which we've already preserved above).
run sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='${DB_USER}'" | grep -q 1 || \
    run sudo -u postgres psql -c "CREATE USER ${DB_USER} WITH PASSWORD '${DB_PASS}';"
run sudo -u postgres psql -c "ALTER USER ${DB_USER} WITH PASSWORD '${DB_PASS}';"
run sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'" | grep -q 1 || \
    run sudo -u postgres psql -c "CREATE DATABASE ${DB_NAME} OWNER ${DB_USER};"
run sudo -u postgres psql -c "GRANT ALL PRIVILEGES ON DATABASE ${DB_NAME} TO ${DB_USER};"
stop_spinner "PostgreSQL 17 configured"

# ── 5. Redis ───────────────────────────────────────

step "Redis"
start_spinner "Installing Redis..."
if ! command -v redis-server &>/dev/null; then
    run apt-get install -y -qq redis-server
fi
sed -i 's/^# maxmemory .*/maxmemory 256mb/' /etc/redis/redis.conf 2>/dev/null || true
sed -i 's/^# maxmemory-policy .*/maxmemory-policy allkeys-lru/' /etc/redis/redis.conf 2>/dev/null || true
run systemctl restart redis-server
run systemctl enable redis-server
stop_spinner "Redis configured"

# ── 6. Caddy Web Server ───────────────────────────

step "Caddy web server (with Coraza WAF + PowerDNS DNS modules)"
start_spinner "Installing Caddy..."
# Install the apt package first — we only want the systemd unit, caddy user,
# /etc/caddy directory and ancillary files it ships. The actual binary is
# replaced below with one that bundles two plugins: coraza-caddy so NovaPanel's
# WAF feature actually filters traffic, and caddy-dns/powerdns so Caddy can
# solve ACME DNS-01 challenges against the panel's PowerDNS — the prerequisite
# for issuing wildcard (*.domain) certificates.
if ! dpkg -s caddy &>/dev/null; then
    run apt-get install -y -qq debian-keyring debian-archive-keyring || true
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg 2>/dev/null
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' | tee /etc/apt/sources.list.d/caddy-stable.list >> "$INSTALL_LOG" 2>&1
    run apt-get update -qq
    run apt-get install -y -qq caddy
fi

# Swap the stock binary for a Caddy build that includes Coraza. Caddy's own
# build service produces reproducible binaries with selected modules.
CADDY_ARCH=$(dpkg --print-architecture)
case "$CADDY_ARCH" in
    amd64) CADDY_DL_ARCH="amd64" ;;
    arm64) CADDY_DL_ARCH="arm64" ;;
    armhf) CADDY_DL_ARCH="armv7" ;;
    *)     CADDY_DL_ARCH="amd64" ;;
esac

# Both modules are requested via repeated &p= params; the build service bundles
# each one into the single returned binary.
CADDY_BUILD_URL="https://caddyserver.com/api/download?os=linux&arch=${CADDY_DL_ARCH}&p=github.com%2Fcorazawaf%2Fcoraza-caddy%2Fv2&p=github.com%2Fcaddy-dns%2Fpowerdns"
CADDY_GOT=""

# NovaPanel's own Caddy build (amd64): stock Caddy plus the WAF, PowerDNS and
# the link-safe file system that stops a hosting customer's symlink from making
# Caddy serve another site's TLS key or files. The panel installs the same build
# at its first start if this step fails; pinned by checksum, anything else is
# refused. Keep in step with SafeCaddy in the panel (internal/services/caddy).
NP_CADDY_BUILD="2.11.9-np1"
NP_CADDY_SHA256="e504d03881600045f114418568cd49392591ac990eaa4a6c5e4c41224a24778f"
if [ "$CADDY_DL_ARCH" = "amd64" ] && \
   curl -fsSL --max-time 180 --connect-timeout 10 "${LICENSE_SERVER}/api/v1/download/caddy/${NP_CADDY_BUILD}/amd64" -o /tmp/caddy-np 2>>"$INSTALL_LOG"; then
    if [ "$(sha256sum /tmp/caddy-np | awk '{print $1}')" = "$NP_CADDY_SHA256" ]; then
        chmod +x /tmp/caddy-np
        CADDY_GOT="/tmp/caddy-np"
        echo "INFO: using the NovaPanel Caddy build ${NP_CADDY_BUILD} (WAF + link-safe file serving)." >> "$INSTALL_LOG"
    else
        echo "WARN: NovaPanel Caddy build did not match its checksum; not used." >> "$INSTALL_LOG"
        rm -f /tmp/caddy-np
    fi
fi

# Next: Caddy's hosted build service. Capped at 90s so a slow
# on-demand build on caddyserver.com doesn't hang the installer —
# the xcaddy local fallback is reliable, so bail fast and let it
# take over if the API is dragging. Skipped entirely if --skip-waf
# was passed, in which case stock Caddy is used.
if [ -z "$CADDY_GOT" ] && [ "${SKIP_WAF:-no}" != "yes" ] && curl -fsSL --max-time 90 --connect-timeout 10 "$CADDY_BUILD_URL" -o /tmp/caddy-waf 2>>"$INSTALL_LOG"; then
    chmod +x /tmp/caddy-waf
    # coraza-caddy registers its module as http.handlers.waf (not "coraza_waf"),
    # so grep for either form plus the plain word "coraza" to be robust.
    if /tmp/caddy-waf list-modules 2>/dev/null | grep -Eqi "coraza|http\.handlers\.waf"; then
        CADDY_GOT="/tmp/caddy-waf"
    else
        /tmp/caddy-waf list-modules 2>&1 | head -50 >> "$INSTALL_LOG" || true
        rm -f /tmp/caddy-waf
    fi
fi

# Fallback: build locally with xcaddy. Go is already installed for the panel.
# Each subcommand is capped by `timeout` so a stuck module fetch on a slow
# VPS doesn't block the whole install forever. Stock Caddy is a perfectly
# fine fallback — WAF just won't be available until the admin rebuilds it
# from the Settings page later.
if [ -z "$CADDY_GOT" ] && [ "${SKIP_WAF:-no}" != "yes" ] && command -v go >/dev/null 2>&1; then
    echo "INFO: Caddy build service unavailable, building locally with xcaddy" >> "$INSTALL_LOG"
    export GOBIN=/usr/local/bin
    export GOPATH=/tmp/gopath-xcaddy
    mkdir -p "$GOPATH"
    if timeout 180 go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest >>"$INSTALL_LOG" 2>&1 && \
       timeout 480 /usr/local/bin/xcaddy build \
           --with github.com/corazawaf/coraza-caddy/v2 \
           --with github.com/caddy-dns/powerdns \
           --output /tmp/caddy-waf >>"$INSTALL_LOG" 2>&1; then
        chmod +x /tmp/caddy-waf
        if /tmp/caddy-waf list-modules 2>/dev/null | grep -Eqi "coraza|http\.handlers\.waf"; then
            CADDY_GOT="/tmp/caddy-waf"
        fi
    else
        echo "WARN: xcaddy build failed or timed out, continuing with stock Caddy" >> "$INSTALL_LOG"
    fi
    rm -rf "$GOPATH"
fi

if [ -n "$CADDY_GOT" ]; then
    # Record whether the PowerDNS DNS provider made it into the binary, so a
    # later "wildcard cert won't issue" report has a definitive answer in the
    # install log. Coraza is the success gate above (WAF must work), so this is
    # informational only and never blocks the install.
    if "$CADDY_GOT" list-modules 2>/dev/null | grep -qi "dns.providers.powerdns"; then
        echo "INFO: Caddy includes dns.providers.powerdns — wildcard SSL (DNS-01) available." >> "$INSTALL_LOG"
    else
        echo "WARN: Caddy built without dns.providers.powerdns — wildcard SSL will be unavailable." >> "$INSTALL_LOG"
    fi
    mv "$CADDY_GOT" /usr/bin/caddy
    setcap 'cap_net_bind_service=+ep' /usr/bin/caddy 2>/dev/null || true
    apt-mark hold caddy >/dev/null 2>&1 || true
else
    echo "INFO: using stock Caddy (no Coraza WAF / no wildcard SSL). Can be rebuilt later from admin panel." >> "$INSTALL_LOG"
fi

run systemctl enable caddy

# Bound Caddy's shutdown so a restart doesn't hang. With HTTP/3, Caddy's default
# is an "eternal grace period" on SIGTERM (it waits for QUIC connections to
# drain), so systemd's stop timeout SIGKILLs it and marks the restart failed
# even though it comes back up. grace_period in the Caddyfile bounds the drain;
# a longer TimeoutStopSec gives it room to exit cleanly first.
mkdir -p /etc/systemd/system/caddy.service.d
cat > /etc/systemd/system/caddy.service.d/timeout.conf << 'DROPIN'
[Service]
TimeoutStopSec=30s
DROPIN
run systemctl daemon-reload

stop_spinner "Caddy installed"

# ── MariaDB (Customer Databases) ───────────────────
# IMPORTANT: install MariaDB BEFORE the optional services (Postfix,
# Dovecot, OpenDKIM, etc). Installing it after the mail stack
# triggers a known interaction where deb-systemd-invoke fails
# silently in mariadb's post-install hook ("Could not execute
# systemctl: at /usr/bin/deb-systemd-invoke line 148"), apt returns
# 0 anyway, and mariadb is left installed but never started.
# Reproducible only with the cumulative state from earlier installs;
# manual `apt-get install mariadb-server` from a fresh shell works
# fine. Putting it here ensures only Postgres + Redis + Caddy have
# touched systemd state when mariadb's hook runs.

step "MariaDB"
start_spinner "Installing MariaDB..."
if ! command -v mysql &>/dev/null; then
    INSTALL_OK=0
    for attempt in 1 2 3; do
        if apt-get install -y mariadb-server mariadb-client >> "$INSTALL_LOG" 2>&1; then
            INSTALL_OK=1
            break
        fi
        echo "── retry $attempt: apt-get install mariadb-server" >> "$INSTALL_LOG"
        sleep 5
    done
    if [[ $INSTALL_OK -eq 0 ]]; then
        stop_spinner "MariaDB apt install failed after 3 retries — see $INSTALL_LOG" fail
        exit 1
    fi
    if ! dpkg -l mariadb-server 2>/dev/null | grep -q '^ii'; then
        stop_spinner "MariaDB apt-get returned 0 but mariadb-server is not installed — see $INSTALL_LOG" fail
        exit 1
    fi
    systemctl daemon-reload >> "$INSTALL_LOG" 2>&1
    systemctl enable mariadb >> "$INSTALL_LOG" 2>&1
    if [[ ! -d /var/lib/mysql/mysql ]]; then
        echo "── initializing mariadb data dir" >> "$INSTALL_LOG"
        mariadb-install-db --user=mysql --datadir=/var/lib/mysql >> "$INSTALL_LOG" 2>&1 || \
            mysql_install_db --user=mysql --datadir=/var/lib/mysql >> "$INSTALL_LOG" 2>&1 || true
    fi
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        systemctl start mariadb >> "$INSTALL_LOG" 2>&1 || true
        sleep 2
        systemctl is-active --quiet mariadb && break
    done
    mysql -e "ALTER USER 'root'@'localhost' IDENTIFIED VIA unix_socket;" >> "$INSTALL_LOG" 2>&1 || true
fi
if ! command -v mysql >/dev/null 2>&1; then
    stop_spinner "MariaDB install failed — mysql client not found" fail
    exit 1
fi
if ! systemctl is-active --quiet mariadb; then
    stop_spinner "MariaDB install failed — service did not start" fail
    echo -e "${RED}Check: systemctl status mariadb${NC}" >&2
    exit 1
fi
stop_spinner "MariaDB installed (customer databases)"

# ── Optional: Node.js ──────────────────────────────

if [[ "$INSTALL_NODEJS" == "yes" ]]; then
    step "Node.js 22 + pm2"
    start_spinner "Installing Node.js..."
    if ! command -v node &>/dev/null; then
        curl -fsSL https://deb.nodesource.com/setup_22.x 2>/dev/null | bash - >> "$INSTALL_LOG" 2>&1
        run apt-get install -y -qq nodejs
    fi
    if ! command -v pm2 &>/dev/null; then
        run npm install -g pm2
    fi
    stop_spinner "Node.js $(node -v 2>/dev/null || echo '20') + pm2"
fi

# ── Optional: PHP 8.3 ─────────────────────────────

if [[ "$INSTALL_PHP" == "yes" ]]; then
    step "PHP 8.3"
    start_spinner "Installing PHP 8.3 + extensions..."
    if ! command -v php8.3 &>/dev/null; then
        # Wire the correct PHP repo for this distro (PPA on Ubuntu, sury.org on
        # Debian). On failure, skip PHP loudly instead of installing broken
        # packages — PHP is optional, so this never aborts the whole install.
        if setup_php_repo; then
            run apt-get install -y -qq \
                php8.3-fpm php8.3-cli php8.3-common \
                php8.3-mysql php8.3-pgsql php8.3-sqlite3 \
                php8.3-curl php8.3-gd php8.3-mbstring \
                php8.3-xml php8.3-zip php8.3-bcmath \
                php8.3-intl php8.3-readline php8.3-opcache \
                php8.3-redis php8.3-imagick || true
            sed -i 's/^upload_max_filesize.*/upload_max_filesize = 64M/' /etc/php/8.3/fpm/php.ini 2>/dev/null || true
            sed -i 's/^post_max_size.*/post_max_size = 64M/' /etc/php/8.3/fpm/php.ini 2>/dev/null || true
            sed -i 's/^memory_limit.*/memory_limit = 256M/' /etc/php/8.3/fpm/php.ini 2>/dev/null || true
            run systemctl enable php8.3-fpm
            run systemctl restart php8.3-fpm
        else
            INSTALL_PHP="failed"
        fi
    fi
    if [[ "$INSTALL_PHP" == "failed" ]]; then
        stop_spinner "PHP repo setup failed for ${OS_ID} ${CODENAME} — PHP skipped (see $INSTALL_LOG). Fix and re-run." fail
    else
        if ! command -v composer &>/dev/null && command -v php >/dev/null 2>&1; then
            curl -sS https://getcomposer.org/installer 2>/dev/null | php -- --install-dir=/usr/local/bin --filename=composer >> "$INSTALL_LOG" 2>&1 || true
        fi
        stop_spinner "PHP $(php -v 2>/dev/null | head -1 | awk '{print $2}' || echo '8.3') + Composer"
    fi
fi

# ── Optional: Python + Gunicorn ────────────────────

if [[ "$INSTALL_PYTHON" == "yes" ]]; then
    step "Python + Gunicorn"
    start_spinner "Installing Python tools..."
    run pip3 install gunicorn || true
    if ! command -v wp &>/dev/null; then
        curl -sO https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar >> "$INSTALL_LOG" 2>&1 || true
        chmod +x wp-cli.phar 2>/dev/null && mv wp-cli.phar /usr/local/bin/wp 2>/dev/null || true
    fi
    stop_spinner "Python 3 + Gunicorn + WP-CLI"
fi

# ── Optional: PowerDNS ─────────────────────────────

if [[ "$INSTALL_DNS" == "yes" ]]; then
    step "PowerDNS"
    start_spinner "Installing PowerDNS..."
    # No `command -v pdns_server` guard: install idempotently, configure always, so
    # a pre-installed PowerDNS still gets the gpgsql backend, schema and API config.
        # PowerDNS binds 0.0.0.0:53, which collides with systemd-resolved's stub
        # listener on 127.0.0.53:53. `disable` alone is NOT enough — a reboot or
        # unattended-upgrades can re-enable/re-pull it, and then it grabs :53
        # before pdns and pdns crash-loops with "Address already in use". MASK it
        # (symlink the unit to /dev/null) so it can never start again.
        run systemctl stop systemd-resolved || true
        run systemctl disable systemd-resolved || true
        run systemctl mask systemd-resolved || true
        # Point the resolver at real upstreams — resolved's stub (127.0.0.53) is
        # gone now, so a stale symlink/config would leave the box unable to
        # resolve anything. Rewrite unconditionally (drop any symlink first).
        rm -f /etc/resolv.conf
        printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > /etc/resolv.conf
        run apt-get install -y -qq pdns-server pdns-backend-pgsql || true
        # Ensure config directories exist
        mkdir -p /etc/powerdns/pdns.d 2>/dev/null || true
        rm -f /etc/powerdns/pdns.d/bind.conf 2>/dev/null || true
        rm -f /etc/powerdns/named.conf 2>/dev/null || true
        # Remove default configs that conflict
        rm -f /etc/powerdns/pdns.d/gdnsd.conf 2>/dev/null || true
        run sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='pdns'" | grep -q 1 || \
            run sudo -u postgres psql -c "CREATE USER pdns WITH PASSWORD '${PDNS_PASS}';"
        run sudo -u postgres psql -c "ALTER USER pdns WITH PASSWORD '${PDNS_PASS}';"
        run sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='pdns'" | grep -q 1 || \
            run sudo -u postgres psql -c "CREATE DATABASE pdns OWNER pdns;"
        cat > /etc/powerdns/pdns.d/gpgsql.conf 2>/dev/null << PDNSEOF
launch=gpgsql
gpgsql-host=127.0.0.1
gpgsql-dbname=pdns
gpgsql-user=pdns
gpgsql-password=${PDNS_PASS}
gpgsql-dnssec=yes
PDNSEOF
        # Contains the PowerDNS DB password — lock it down so only
        # root + pdns (via the group it's usually in) can read.
        chown root:pdns /etc/powerdns/pdns.d/gpgsql.conf 2>/dev/null || chmod 0600 /etc/powerdns/pdns.d/gpgsql.conf
        chmod 0640 /etc/powerdns/pdns.d/gpgsql.conf 2>/dev/null || true
        # Find and apply schema (location varies by distro)
        PDNS_SCHEMA=$(find /usr/share/doc/pdns-backend-pgsql* -name "schema.pgsql.sql" 2>/dev/null | head -1)
        if [[ -n "$PDNS_SCHEMA" ]]; then
            PGPASSWORD="${PDNS_PASS}" psql -U pdns -h localhost -d pdns < "$PDNS_SCHEMA" >> "$INSTALL_LOG" 2>&1 || true
        fi
        cat > /etc/powerdns/pdns.d/api.conf 2>/dev/null << APIEOF
api=yes
api-key=${PDNS_API_KEY}
webserver=yes
webserver-address=127.0.0.1
webserver-port=8081
webserver-allow-from=127.0.0.1
APIEOF
        run systemctl enable pdns || true
        run systemctl restart pdns || true
    if systemctl is-active --quiet pdns 2>/dev/null; then
        stop_spinner "PowerDNS installed"
    else
        stop_spinner "PowerDNS installed (needs restart)" "warn"
    fi
fi

# ── Optional: ClamAV ──────────────────────────────

if [[ "$INSTALL_CLAMAV" == "yes" ]]; then
    step "ClamAV"
    start_spinner "Installing ClamAV virus scanner..."
    # No `command -v clamscan` guard: install idempotently, configure always.
    run apt-get install -y -qq clamav clamav-daemon || true
    run systemctl stop clamav-freshclam || true
    run freshclam || true
    run systemctl enable clamav-freshclam || true
    run systemctl start clamav-freshclam || true
    # clamav-daemon (the scanner that NovaPanel's virus-scan feature
    # calls) is a separate unit from freshclam. It refuses to start
    # until freshclam has at least one signature DB on disk, so enable
    # it unconditionally and let systemd bring it up once ready.
    run systemctl enable clamav-daemon 2>/dev/null || true
    run systemctl start clamav-daemon 2>/dev/null || true
    stop_spinner "ClamAV installed"
fi

# ── Optional: Postfix + Dovecot (Email) ────────────

if [[ "$INSTALL_MAIL" == "yes" ]]; then
    step "Email (Postfix + Dovecot)"
    start_spinner "Installing email services..."
    # No `command -v postfix` guard here on purpose: the packages are ensured
    # idempotently (apt-get install is a no-op when present) and EVERY line below
    # runs unconditionally. A box that pre-ships postfix (many Proxmox/LXC
    # templates do) must still be configured for NovaPanel — the old guard also
    # skipped the dovecot-imapd/pop3d/lmtpd packages and all the vmail / virtual_*
    # / Dovecot config, so mailbox creation failed (chown vmail:vmail) and IMAP
    # had no listener.
        debconf-set-selections <<< "postfix postfix/mailname string ${HOSTNAME_SET}"
        debconf-set-selections <<< "postfix postfix/main_mailer_type string 'Internet Site'"
        run apt-get install -y -qq postfix dovecot-core dovecot-imapd dovecot-pop3d dovecot-lmtpd dovecot-sieve || true
        # Ensure directories exist (packages may not create them on all distros)
        mkdir -p /etc/postfix /etc/dovecot/conf.d 2>/dev/null || true
        postconf -e "virtual_mailbox_domains = /etc/postfix/virtual_domains" 2>/dev/null || true
        postconf -e "virtual_mailbox_base = /var/mail/vhosts" 2>/dev/null || true
        postconf -e "virtual_mailbox_maps = hash:/etc/postfix/vmailbox" 2>/dev/null || true
        # virtual_alias_maps powers email forwarders + catch-all (the panel
        # regenerates /etc/postfix/virtual from its database). Without this line
        # forwarder rows exist but no mail is ever forwarded.
        postconf -e "virtual_alias_maps = hash:/etc/postfix/virtual" 2>/dev/null || true
        postconf -e "virtual_uid_maps = static:5000" 2>/dev/null || true
        postconf -e "virtual_gid_maps = static:5000" 2>/dev/null || true
        postconf -e "smtpd_tls_cert_file = /etc/ssl/certs/ssl-cert-snakeoil.pem" 2>/dev/null || true
        postconf -e "smtpd_tls_key_file = /etc/ssl/private/ssl-cert-snakeoil.key" 2>/dev/null || true
        postconf -e "smtpd_tls_security_level = may" 2>/dev/null || true
        postconf -e "myhostname = ${HOSTNAME_SET}" 2>/dev/null || true
        # Authenticated submission (587, STARTTLS-required) and smtps (465,
        # implicit TLS). Without these master.cf services the firewall opened
        # the ports but nothing listened — no mail client could ever send
        # authenticated mail through the server. Restricted to SASL-
        # authenticated senders only, so neither port can relay.
        postconf -Me "submission/inet=submission inet n - y - - smtpd" 2>/dev/null || true
        postconf -P "submission/inet/syslog_name=postfix/submission" 2>/dev/null || true
        postconf -P "submission/inet/smtpd_tls_security_level=encrypt" 2>/dev/null || true
        postconf -P "submission/inet/smtpd_sasl_auth_enable=yes" 2>/dev/null || true
        postconf -P "submission/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject" 2>/dev/null || true
        postconf -P "submission/inet/smtpd_relay_restrictions=permit_sasl_authenticated,reject" 2>/dev/null || true
        postconf -P "submission/inet/milter_macro_daemon_name=ORIGINATING" 2>/dev/null || true
        postconf -Me "smtps/inet=smtps inet n - y - - smtpd" 2>/dev/null || true
        postconf -P "smtps/inet/syslog_name=postfix/smtps" 2>/dev/null || true
        postconf -P "smtps/inet/smtpd_tls_wrappermode=yes" 2>/dev/null || true
        postconf -P "smtps/inet/smtpd_sasl_auth_enable=yes" 2>/dev/null || true
        postconf -P "smtps/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject" 2>/dev/null || true
        postconf -P "smtps/inet/smtpd_relay_restrictions=permit_sasl_authenticated,reject" 2>/dev/null || true
        postconf -P "smtps/inet/milter_macro_daemon_name=ORIGINATING" 2>/dev/null || true
        groupadd -g 5000 vmail 2>/dev/null || true
        useradd -g vmail -u 5000 -d /var/mail/vhosts -s /usr/sbin/nologin vmail 2>/dev/null || true
        mkdir -p /var/mail/vhosts
        chown -R vmail:vmail /var/mail/vhosts
        touch /etc/postfix/vmailbox /etc/postfix/virtual_domains /etc/postfix/virtual 2>/dev/null || true
        postmap /etc/postfix/vmailbox >> "$INSTALL_LOG" 2>&1 || true
        postmap /etc/postfix/virtual >> "$INSTALL_LOG" 2>&1 || true
        # Dovecot main config for virtual users
        # Dovecot 2.4 (Ubuntu 26.04+) rewrote the config format — renamed the auth
        # and ssl settings, changed the passdb/userdb block syntax, and dropped
        # mail_location and the plugin{} block. Detect the installed version and
        # write matching syntax so the same installer works on Dovecot 2.3
        # (Ubuntu 22.04/24.04, Debian 12) and 2.4 (Ubuntu 26.04+).
        DOVECOT_VER="$(dovecot --version 2>/dev/null | head -n1 | awk '{print $1}')"
        [[ -n "$DOVECOT_VER" ]] || DOVECOT_VER="$(doveconf --version 2>/dev/null | head -n1 | awk '{print $1}')"
        DOVECOT_24=0
        case "$DOVECOT_VER" in
            2.4*|2.5*|2.6*|2.7*|2.8*|2.9*|3.*) DOVECOT_24=1 ;;
        esac
        echo "Dovecot version detected: ${DOVECOT_VER:-unknown} (2.4-syntax=${DOVECOT_24})" >> "$INSTALL_LOG"
        # The nova drop-ins are numbered 99, not 10: they used to be
        # 10-<thing>-nova.conf, which sorts BEFORE the distro's own
        # 10-<thing>.conf ('-' < '.'), and Ubuntu 26.04's stock files set
        # their values EXPLICITLY where older releases left them commented —
        # so the distro config loaded last and silently reverted ours
        # (mail_driver fell back to mbox and every inbound message was
        # invisible over IMAP). A drop-in that must win has to sort last.
        rm -f /etc/dovecot/conf.d/10-auth-nova.conf /etc/dovecot/conf.d/10-mail-nova.conf \
              /etc/dovecot/conf.d/10-ssl-nova.conf /etc/dovecot/conf.d/10-master-nova.conf 2>/dev/null || true
        if [[ "$DOVECOT_24" == "1" ]]; then
            # ---- Dovecot 2.4+ syntax ----
            cat > /etc/dovecot/conf.d/99-auth-nova.conf 2>/dev/null << 'DOVEOF'
# NovaPanel virtual user auth (Dovecot 2.4 syntax)
auth_allow_cleartext = yes
auth_mechanisms = plain login

passdb passwd-file {
  passwd_file_path = /etc/dovecot/users
  default_password_scheme = BLF-CRYPT
}

userdb static {
  fields {
    uid = 5000
    gid = 5000
    home = /var/mail/vhosts/%{user | domain}/%{user | username}
  }
}
DOVEOF

            # mail_inbox_path is load-bearing on 2.4: without it Dovecot does
            # not treat the maildir root as INBOX — it invents a `.INBOX`
            # subfolder and everything Postfix delivers to new/ is invisible.
            cat > /etc/dovecot/conf.d/99-mail-nova.conf 2>/dev/null << 'DOVMAILEOF'
mail_driver = maildir
mail_path = /var/mail/vhosts/%{user | domain}/%{user | username}/Maildir
mail_inbox_path = /var/mail/vhosts/%{user | domain}/%{user | username}/Maildir
namespace inbox {
  inbox = yes
}
mail_privileged_group = vmail
DOVMAILEOF

            cat > /etc/dovecot/conf.d/99-ssl-nova.conf 2>/dev/null << 'DOVSSLEOF'
ssl = yes
ssl_server_cert_file = /etc/ssl/certs/ssl-cert-snakeoil.pem
ssl_server_key_file = /etc/ssl/private/ssl-cert-snakeoil.key
DOVSSLEOF
        else
            # ---- Dovecot 2.3 syntax (Ubuntu 22.04/24.04, Debian 12) ----
            cat > /etc/dovecot/conf.d/99-auth-nova.conf 2>/dev/null << 'DOVEOF'
# Disable default auth mechanisms
!include_try /etc/dovecot/conf.d/auth-system.conf.ext

# NovaPanel virtual user auth
disable_plaintext_auth = no
auth_mechanisms = plain login

passdb {
  driver = passwd-file
  args = scheme=BLF-CRYPT username_format=%u /etc/dovecot/users
}

userdb {
  driver = static
  args = uid=5000 gid=5000 home=/var/mail/vhosts/%d/%n
}
DOVEOF

            # Mail location config
            cat > /etc/dovecot/conf.d/99-mail-nova.conf 2>/dev/null << 'DOVMAILEOF'
mail_location = maildir:/var/mail/vhosts/%d/%n/Maildir
namespace inbox {
  inbox = yes
}
mail_privileged_group = vmail
DOVMAILEOF

            # SSL config for Dovecot
            cat > /etc/dovecot/conf.d/99-ssl-nova.conf 2>/dev/null << 'DOVSSLEOF'
ssl = yes
ssl_cert = </etc/ssl/certs/ssl-cert-snakeoil.pem
ssl_key = </etc/ssl/private/ssl-cert-snakeoil.key
DOVSSLEOF
        fi

        # Disable default auth includes that conflict
        sed -i 's/^!include auth-system/#!include auth-system/' /etc/dovecot/conf.d/10-auth.conf 2>/dev/null || true

        # Postfix SMTP auth via Dovecot
        postconf -e "smtpd_sasl_type = dovecot" 2>/dev/null || true
        postconf -e "smtpd_sasl_path = private/auth" 2>/dev/null || true
        postconf -e "smtpd_sasl_auth_enable = yes" 2>/dev/null || true

        # Dovecot auth socket for Postfix
        cat > /etc/dovecot/conf.d/99-master-nova.conf 2>/dev/null << 'DOVMASTEREOF'
service auth {
  unix_listener /var/spool/postfix/private/auth {
    mode = 0666
    user = postfix
    group = postfix
  }
}
DOVMASTEREOF

        # Sieve on LMTP delivery — powers mailbox autoresponders (vacation).
        # Matches internal/services/mail/sieve.go (the panel writes the same
        # drop-in as a self-heal on already-installed servers). ONLY enable it if
        # the Pigeonhole plugin actually installed — the apt line above is
        # `|| true`, and referencing a missing sieve plugin makes LMTP fatal on
        # load and would bounce ALL incoming mail, not just autoresponders.
        if command -v sievec >/dev/null 2>&1; then
            if [[ "$DOVECOT_24" == "1" ]]; then
                # Dovecot 2.4 removed the plugin{} block and changed the sieve /
                # mail_plugins syntax; the 2.3 drop-in below is INVALID on 2.4 and
                # would make LMTP fatal on load — bouncing ALL mail, not just
                # autoresponders. Skip it until a verified 2.4 sieve config ships:
                # autoresponders stay off on 2.4, nothing else breaks.
                rm -f /etc/dovecot/conf.d/90-sieve-nova.conf 2>/dev/null || true
                echo "NOTE: Dovecot 2.4 detected; sieve autoresponder drop-in skipped (2.4 sieve config pending)" >> "$INSTALL_LOG"
            else
                cat > /etc/dovecot/conf.d/90-sieve-nova.conf 2>/dev/null << 'DOVSIEVEEOF'
# Managed by NovaPanel — enables Sieve (mailbox autoresponders) on LMTP delivery.
protocol lmtp {
  mail_plugins = $mail_plugins sieve
}
plugin {
  sieve = file:~/sieve;active=~/.dovecot.sieve
}
DOVSIEVEEOF
            fi
        else
            echo "WARN: dovecot-sieve not installed; mailbox autoresponders disabled (panel will retry on boot)" >> "$INSTALL_LOG"
        fi

        touch /etc/dovecot/users 2>/dev/null || true
        chown root:dovecot /etc/dovecot/users >> "$INSTALL_LOG" 2>&1 || true
        chmod 640 /etc/dovecot/users 2>/dev/null || true
        run systemctl enable postfix dovecot || true
        run systemctl restart postfix dovecot || true
    stop_spinner "Postfix + Dovecot installed"

    # ── OpenDKIM + OpenDMARC (email auth) ──────────────
    # Required for deliverability — unsigned outgoing mail goes straight
    # to spam on Gmail/Outlook. The admin-panel Mail Config page lets
    # operators enable/rotate keys later; this just installs the
    # packages + base config so the daemons exist and listen on a milter
    # socket Postfix can use.
    start_spinner "Installing OpenDKIM + OpenDMARC..."
    # No `command -v opendkim` guard: install idempotently, configure always, so a
    # pre-installed opendkim/opendmarc still gets NovaPanel's milter wiring (else
    # outbound mail goes unsigned straight to spam).
        run apt-get install -y -qq opendkim opendkim-tools opendmarc || true
        mkdir -p /etc/opendkim/keys /etc/opendmarc
        chown -R opendkim:opendkim /etc/opendkim 2>/dev/null || true
        chmod 750 /etc/opendkim/keys 2>/dev/null || true

        # Base OpenDKIM config — listens on a local unix socket that
        # Postfix talks to as a milter. KeyTable/SigningTable are
        # populated per-domain by the admin panel when a customer
        # enables DKIM signing.
        cat > /etc/opendkim.conf << 'DKIMEOF'
Syslog                  yes
UMask                   002
Mode                    sv
Canonicalization        relaxed/simple
SubDomains              no
AutoRestart             yes
AutoRestartRate         10/1M
Background              yes
DNSTimeout              5
SignatureAlgorithm      rsa-sha256
Socket                  local:/var/spool/postfix/opendkim/opendkim.sock
PidFile                 /var/run/opendkim/opendkim.pid
OversignHeaders         From
TrustAnchorFile         /usr/share/dns/root.key
UserID                  opendkim
KeyTable                refile:/etc/opendkim/KeyTable
SigningTable            refile:/etc/opendkim/SigningTable
ExternalIgnoreList      refile:/etc/opendkim/TrustedHosts
InternalHosts           refile:/etc/opendkim/TrustedHosts
DKIMEOF
        touch /etc/opendkim/KeyTable /etc/opendkim/SigningTable
        cat > /etc/opendkim/TrustedHosts << 'TRUSTEOF'
127.0.0.1
localhost
::1
TRUSTEOF
        mkdir -p /var/spool/postfix/opendkim
        chown opendkim:postfix /var/spool/postfix/opendkim 2>/dev/null || true
        chmod 750 /var/spool/postfix/opendkim 2>/dev/null || true

        # Base OpenDMARC config
        cat > /etc/opendmarc.conf << 'DMARCEOF'
AuthservID              HOSTNAME
PidFile                 /var/run/opendmarc/opendmarc.pid
RejectFailures          false
Syslog                  true
TrustedAuthservIDs      HOSTNAME
UserID                  opendmarc:opendmarc
UMask                   0002
Socket                  local:/var/spool/postfix/opendmarc/opendmarc.sock
DMARCEOF
        mkdir -p /var/spool/postfix/opendmarc
        chown opendmarc:postfix /var/spool/postfix/opendmarc 2>/dev/null || true
        chmod 750 /var/spool/postfix/opendmarc 2>/dev/null || true

        # Hook milters into Postfix so every outgoing mail passes
        # through DKIM+DMARC. Two sockets chained via smtpd_milters.
        postconf -e "milter_default_action = accept" 2>/dev/null || true
        postconf -e "milter_protocol = 6" 2>/dev/null || true
        postconf -e "smtpd_milters = unix:opendkim/opendkim.sock, unix:opendmarc/opendmarc.sock" 2>/dev/null || true
        postconf -e "non_smtpd_milters = unix:opendkim/opendkim.sock, unix:opendmarc/opendmarc.sock" 2>/dev/null || true

        run systemctl enable opendkim opendmarc 2>/dev/null || true
        run systemctl restart opendkim opendmarc 2>/dev/null || true
        # OpenDKIM's socket lives in the Postfix chroot, owned opendkim:opendkim
        # and group-writable. Postfix (user 'postfix') must be in the 'opendkim'
        # group to connect to it — otherwise cleanup gets "Permission denied" and,
        # because milter_default_action=accept, sends ALL mail UNSIGNED. Add it,
        # then RESTART (not reload) postfix so the new group membership takes hold.
        gpasswd -a postfix opendkim >/dev/null 2>&1 || usermod -aG opendkim postfix 2>/dev/null || true
        # Same requirement one socket over: the OpenDMARC socket is
        # group-writable to 'opendmarc' only, and without this membership every
        # smtpd connection gets "Permission denied" on the DMARC milter — which
        # TEMPFAILS mail in both directions the moment the milter is registered.
        gpasswd -a postfix opendmarc >/dev/null 2>&1 || usermod -aG opendmarc postfix 2>/dev/null || true
        run systemctl restart postfix 2>/dev/null || true
    stop_spinner "OpenDKIM + OpenDMARC installed"

    # ── SpamAssassin (inbound spam filtering) ──────────
    start_spinner "Installing SpamAssassin..."
    # No `command -v spamassassin` guard: install idempotently, configure always.
    run apt-get install -y -qq spamassassin spamc || true
    sed -i 's/^ENABLED=.*/ENABLED=1/' /etc/default/spamassassin 2>/dev/null || true
    run systemctl enable spamassassin 2>/dev/null || true
    run systemctl restart spamassassin 2>/dev/null || true

    # spamd is NOT a milter -- Postfix cannot hand it a message -- so scoring
    # needs the spamass-milter bridge. Installed here (not wired) so enabling
    # spam filtering from the panel is instant and needs no apt on a live box.
    # Its wrapper exits 1 unless this user can chgrp the socket to postfix.
    run apt-get install -y -qq spamass-milter || true
    gpasswd -a spamass-milter postfix >/dev/null 2>&1 || true

    # clamd and postgrey are not milters either -- clamd speaks its own protocol
    # and postgrey is a POLICY service -- so mail scanning needs clamav-milter
    # and greylisting needs postgrey wired into recipient restrictions. Both are
    # installed here but NOT wired, so enabling either from the panel is instant
    # and never runs apt on a live server. Greylisting stays off by default: it
    # delays a sender's first message on purpose.
    # The milter pulls in ClamAV, so it is left out with --no-clamav.
    run apt-get install -y -qq $([[ "$INSTALL_CLAMAV" == "yes" ]] && echo clamav-milter) postgrey || true
    systemctl disable --now clamav-milter >/dev/null 2>&1 || true
    systemctl disable --now postgrey >/dev/null 2>&1 || true
    stop_spinner "SpamAssassin installed"
fi

# ── Optional: vsftpd (FTP) ─────────────────────────

if [[ "$INSTALL_FTP" == "yes" ]]; then
    step "FTP (vsftpd)"
    start_spinner "Installing FTP server..."
    # No `command -v vsftpd` guard: install idempotently, write config always, so
    # a template that pre-ships vsftpd still gets NovaPanel's virtual-user setup.
        run apt-get install -y -qq vsftpd db-util || true
        cat > /etc/vsftpd.conf << 'FTPEOF'
listen=YES
listen_ipv6=NO
anonymous_enable=NO
local_enable=YES
write_enable=YES
chroot_local_user=YES
allow_writeable_chroot=YES
guest_enable=YES
guest_username=ftp
virtual_use_local_privs=YES
user_sub_token=$USER
local_root=/srv/sites/$USER
pasv_enable=YES
pasv_min_port=30000
pasv_max_port=31000
user_config_dir=/etc/vsftpd/user_conf
pam_service_name=vsftpd.virtual
ssl_enable=NO
FTPEOF
        mkdir -p /etc/vsftpd/user_conf
        # Create empty virtual users file and build initial Berkeley DB
        touch /etc/vsftpd/virtual_users.txt
        db_load -T -t hash -f /etc/vsftpd/virtual_users.txt /etc/vsftpd/virtual_users.db >> "$INSTALL_LOG" 2>&1 || true

        # Ensure ftp system user exists (guest_username)
        id ftp &>/dev/null || useradd -r -d /srv/sites -s /usr/sbin/nologin ftp 2>/dev/null || true

        cat > /etc/pam.d/vsftpd.virtual << 'PAMEOF'
auth required pam_userdb.so db=/etc/vsftpd/virtual_users
account required pam_userdb.so db=/etc/vsftpd/virtual_users
PAMEOF
        run systemctl enable vsftpd || true
        run systemctl restart vsftpd || true
    stop_spinner "vsftpd installed"
fi

# ── phpMyAdmin ─────────────────────────────────────

step "phpMyAdmin"
start_spinner "Installing phpMyAdmin..."
if [[ ! -d /opt/novapanel/web/phpmyadmin ]]; then
    PMA_VERSION="5.2.3"
    run wget -q "https://files.phpmyadmin.net/phpMyAdmin/${PMA_VERSION}/phpMyAdmin-${PMA_VERSION}-all-languages.tar.gz" -O /tmp/phpmyadmin.tar.gz || true
    if [[ -f /tmp/phpmyadmin.tar.gz ]]; then
        mkdir -p /opt/novapanel/web/phpmyadmin
        tar -xzf /tmp/phpmyadmin.tar.gz -C /opt/novapanel/web/phpmyadmin --strip-components=1 >> "$INSTALL_LOG" 2>&1
        rm -f /tmp/phpmyadmin.tar.gz
        # The web setup wizard is never used (the config is written below) and
        # its validate.php is an SSRF in <= 5.2.3 (CVE-2026-119428).
        rm -rf /opt/novapanel/web/phpmyadmin/setup
        PMA_SECRET=$(openssl rand -hex 16)
        cat > /opt/novapanel/web/phpmyadmin/config.inc.php << PMAEOF
<?php
\$cfg['blowfish_secret'] = '${PMA_SECRET}';
\$cfg['Servers'][1]['auth_type'] = 'cookie';
\$cfg['Servers'][1]['host'] = 'localhost';
\$cfg['Servers'][1]['compress'] = false;
\$cfg['Servers'][1]['AllowNoPassword'] = false;
\$cfg['UploadDir'] = '';
\$cfg['SaveDir'] = '';
\$cfg['TempDir'] = '/tmp';
\$cfg['CookieSameSite'] = 'Strict';
PMAEOF
    fi
fi
stop_spinner "phpMyAdmin installed"

# ── Roundcube ──────────────────────────────────────
# Webmail only with a mail server. Its Caddy blocks, ports and summary line
# follow /opt/novapanel/web/roundcube, as the panel's own Caddyfile code does.
if [[ "$INSTALL_MAIL" == "yes" ]]; then
step "Roundcube Webmail"
start_spinner "Installing Roundcube..."
if [[ ! -d /opt/novapanel/web/roundcube ]]; then
    # Keep in step with RoundcubeVersion in the panel (webengine/roundcube.go),
    # which upgrades existing servers in place.
    RC_VERSION="1.6.21"
    RC_SHA256="31b42871e7237c2aa30e4bfaab5e943401cc42e8a4948653abe801504855d5e2"
    run wget -q "https://github.com/roundcube/roundcubemail/releases/download/${RC_VERSION}/roundcubemail-${RC_VERSION}-complete.tar.gz" -O /tmp/roundcube.tar.gz || true
    if [[ -f /tmp/roundcube.tar.gz ]] && ! echo "${RC_SHA256}  /tmp/roundcube.tar.gz" | sha256sum -c --status -; then
        echo "WARN: Roundcube download did not match its checksum; webmail not installed" >> "$INSTALL_LOG"
        rm -f /tmp/roundcube.tar.gz
    fi
    if [[ -f /tmp/roundcube.tar.gz ]]; then
        mkdir -p /opt/novapanel/web/roundcube
        tar --no-same-owner -xzf /tmp/roundcube.tar.gz -C /opt/novapanel/web/roundcube --strip-components=1 >> "$INSTALL_LOG" 2>&1
        rm -f /tmp/roundcube.tar.gz
        # The web installer is only for manual setup and should not be reachable.
        rm -rf /opt/novapanel/web/roundcube/installer

        # Create Roundcube database. Webmail gets a password of its OWN: it used
        # to reuse the panel's database password, in a config file every
        # hosting customer could read.
        RC_DB_PASS=$(openssl rand -hex 24)
        run sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='roundcube'" | grep -q 1 || \
            run sudo -u postgres psql -c "CREATE USER roundcube WITH PASSWORD '${RC_DB_PASS}';"
        run sudo -u postgres psql -c "ALTER USER roundcube WITH PASSWORD '${RC_DB_PASS}';"
        run sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='roundcube'" | grep -q 1 || \
            run sudo -u postgres psql -c "CREATE DATABASE roundcube OWNER roundcube;"
        PGPASSWORD="${RC_DB_PASS}" psql -U roundcube -h localhost -d roundcube < /opt/novapanel/web/roundcube/SQL/postgres.initial.sql >> "$INSTALL_LOG" 2>&1 || true

        # Roundcube config
        RC_DES_KEY=$(openssl rand -hex 12)
        cat > /opt/novapanel/web/roundcube/config/config.inc.php << RCEOF
<?php
\$config['db_dsnw'] = 'pgsql://roundcube:${RC_DB_PASS}@localhost/roundcube';
\$config['imap_host'] = 'localhost:143';
\$config['smtp_host'] = 'localhost:25';
\$config['smtp_user'] = '';
\$config['smtp_pass'] = '';
\$config['support_url'] = '';
\$config['product_name'] = 'NovaPanel Webmail';
\$config['des_key'] = '${RC_DES_KEY}';
\$config['plugins'] = array('archive', 'zipdownload');
\$config['skin'] = 'elastic';
\$config['language'] = 'en_US';
RCEOF
    fi
fi
stop_spinner "Roundcube Webmail installed"
fi

# ── System User & Directories ──────────────────────

step "NovaPanel setup"
start_spinner "Creating system user and directories..."
if ! id "${NOVA_USER}" &>/dev/null; then
    run useradd -r -m -s /bin/bash -d /home/${NOVA_USER} ${NOVA_USER}
fi
loginctl enable-linger ${NOVA_USER} 2>/dev/null || true

mkdir -p ${NOVA_DIR}/{bin,config,web/admin,web/customer,migrations,templates,scripts}
mkdir -p ${NOVA_LOG}
mkdir -p ${NOVA_DATA}/{sites,backups,ssl,tmp}
mkdir -p /srv/sites
mkdir -p /srv/sites/.deploy-keys
mkdir -p /etc/caddy/sites
mkdir -p /var/log/caddy
# The systemd unit lists /var/spool/cron as a mandatory ReadWritePaths entry; if
# it's missing (Debian minimal doesn't ship cron by default) the service fails at
# the NAMESPACE step and never starts. The cron package (base deps) creates it,
# but ensure it here too so the panel can start even if cron isn't present.
mkdir -p /var/spool/cron
mkdir -p /opt/novapanel/web/default

# License file lives in /etc/novapanel/license.json — owned by the panel
# user so it can be auto-fetched/refreshed by the running binary.
mkdir -p /etc/novapanel
chown ${NOVA_USER}:${NOVA_USER} /etc/novapanel
chmod 750 /etc/novapanel

# Default welcome page for unconfigured domains
cat > /opt/novapanel/web/default/index.html << 'DEFHTML'
<!DOCTYPE html>
<html lang="en">
<head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Server — NovaPanel</title>
<style>*{margin:0;padding:0;box-sizing:border-box}body{min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0a0e1a;color:#e2e8f0;font-family:system-ui,sans-serif}
.card{background:#111827;border:1px solid #1f2b3f;border-radius:16px;padding:48px;text-align:center;max-width:520px}
h1{font-size:32px;margin-bottom:12px;background:linear-gradient(135deg,#3b82f6,#8b5cf6);-webkit-background-clip:text;-webkit-text-fill-color:transparent}
p{color:#94a3b8;font-size:15px;line-height:1.6}
.badge{display:inline-block;margin-top:24px;padding:6px 16px;border-radius:999px;font-size:12px;color:#3b82f6;border:1px solid #3b82f620;background:#3b82f610}
</style></head>
<body><div class="card">
<h1>NovaPanel</h1>
<p>This server is managed by NovaPanel.<br>The domain you're visiting hasn't been configured yet.</p>
<span class="badge">Powered by NovaPanel</span>
</div></body></html>
DEFHTML

echo 'novapanel ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/novapanel
chmod 440 /etc/sudoers.d/novapanel
stop_spinner "System user configured"

# ── License + Binary Download (CDN edition) ───────────
#
# Replaces the bootstrap.sh "git clone + go build + npm build SPAs +
# copy migrations" steps. The pre-built binary on R2 already contains:
#   - admin SPA       (//go:embed in internal/webui)
#   - customer SPA    (//go:embed in internal/webui)
#   - migrations      (//go:embed in internal/migrations)
# So we only need: fingerprint -> license -> download binary -> verify.

step "Provisioning license"
mkdir -p "${NOVA_LICENSE_DIR}"

# Stable machine fingerprint — matches what the panel computes at runtime
MACHINE_ID=$(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null)
PRIMARY_MAC=$(ip -o link show 2>/dev/null | awk -F': ' '$2 !~ /^lo$|^docker|^br-|^veth|^virbr|^tun|^tap/ && $3 ~ /MULTICAST/ {print $2; exit}' | xargs -I{} cat /sys/class/net/{}/address 2>/dev/null | head -1)
HOST_FOR_FP=$(hostname)
FINGERPRINT=$(printf 'novapanel:v1\nmachine-id:%s\nmac:%s\nhost:%s\n' "$MACHINE_ID" "$PRIMARY_MAC" "$HOST_FOR_FP" | sha256sum | awk '{print $1}')
info "fingerprint: ${FINGERPRINT:0:16}…"

# Public IPs (best-effort, sent to license server for the dashboard)
PUBLIC_IPV4=$(curl -s -4 --max-time 3 https://api.ipify.org 2>/dev/null || echo "")
PUBLIC_IPV6=$(curl -s -6 --max-time 3 https://api6.ipify.org 2>/dev/null || echo "")

# Fetch the version manifest FIRST so the activate / community-license
# call can report the actual NovaPanel version (otherwise the dashboard
# shows panel_version="installer" forever, until the panel itself does
# its first heartbeat refresh ~24 days later).
start_spinner "Fetching version manifest..."
MANIFEST=$(curl -sf "$LICENSE_SERVER/api/v1/version/latest")
if [[ -z "$MANIFEST" ]]; then
    stop_spinner "Couldn't fetch version manifest" fail
    exit 1
fi
EXPECTED_SHA=$(echo "$MANIFEST" | jq -r .sha256)
NOVA_VER=$(echo "$MANIFEST" | jq -r .version)
EXPECTED_SIZE=$(echo "$MANIFEST" | jq -r .size_bytes)
NOVA_VERSION="$NOVA_VER"
NOVA_COMMIT=$(echo "$MANIFEST" | jq -r .commit)
stop_spinner "Latest version: ${NOVA_VER}"

start_spinner "Fetching license..."
if [[ -n "$PROVIDED_KEY" ]]; then
    LIC_RESP=$(curl -sf -X POST "$LICENSE_SERVER/api/v1/activate" \
        -H "Content-Type: application/json" \
        -d "$(jq -n --arg lk "$PROVIDED_KEY" --arg fp "$FINGERPRINT" \
            --arg hn "${HOSTNAME_SET:-$HOST_FOR_FP}" --arg pv "$NOVA_VER" \
            --arg v4 "$PUBLIC_IPV4" --arg v6 "$PUBLIC_IPV6" \
            '{license_key:$lk, fingerprint:$fp, hostname:$hn, panel_version:$pv, public_ipv4:$v4, public_ipv6:$v6}')")
    if [[ -z "$LIC_RESP" ]]; then
        stop_spinner "License activation failed (key invalid?)" fail
        exit 1
    fi
    LICENSE_KEY="$PROVIDED_KEY"
else
    LIC_RESP=$(curl -sf -X POST "$LICENSE_SERVER/api/v1/community-license" \
        -H "Content-Type: application/json" \
        -d "$(jq -n --arg fp "$FINGERPRINT" --arg hn "${HOSTNAME_SET:-$HOST_FOR_FP}" \
            --arg pv "$NOVA_VER" --arg v4 "$PUBLIC_IPV4" --arg v6 "$PUBLIC_IPV6" \
            --arg em "$ADMIN_EMAIL" \
            '{fingerprint:$fp, hostname:$hn, panel_version:$pv, public_ipv4:$v4, public_ipv6:$v6, email:$em}')")
    if [[ -z "$LIC_RESP" ]]; then
        stop_spinner "Community license issuance failed" fail
        exit 1
    fi
    LICENSE_KEY=$(echo "$LIC_RESP" | jq -r .license_key)
fi
LICENSE_TOKEN=$(echo "$LIC_RESP" | jq -r .token)
LICENSE_TIER=$(echo "$LIC_RESP" | jq -r .tier)
LICENSE_EXPIRES=$(echo "$LIC_RESP" | jq -r .expires_at)
cat > "${NOVA_LICENSE_DIR}/license.json" <<EOF
{
  "license_key": "${LICENSE_KEY}",
  "token": "${LICENSE_TOKEN}",
  "fingerprint": "${FINGERPRINT}",
  "tier": "${LICENSE_TIER}",
  "issued_at": "$(date -u +'%Y-%m-%dT%H:%M:%SZ')",
  "expires_at": "${LICENSE_EXPIRES}"
}
EOF
chmod 640 "${NOVA_LICENSE_DIR}/license.json"
stop_spinner "License: ${LICENSE_TIER} (${LICENSE_KEY})"

step "Downloading NovaPanel binary"

start_spinner "Downloading binary..."
mkdir -p "${NOVA_DIR}/bin"
if ! curl -fL -H "Authorization: Bearer $LICENSE_TOKEN" \
    "$LICENSE_SERVER/api/v1/download/latest" \
    -o "${NOVA_DIR}/bin/novapanel" \
    >> "$INSTALL_LOG" 2>&1; then
    stop_spinner "Binary download failed" fail
    exit 1
fi
ACTUAL_SIZE=$(stat -c%s "${NOVA_DIR}/bin/novapanel")
ACTUAL_SHA=$(sha256sum "${NOVA_DIR}/bin/novapanel" | awk '{print $1}')
if [[ "$ACTUAL_SIZE" -ne "$EXPECTED_SIZE" ]] || [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
    stop_spinner "Binary verification failed (size or sha256 mismatch)" fail
    rm -f "${NOVA_DIR}/bin/novapanel"
    exit 1
fi
chmod +x "${NOVA_DIR}/bin/novapanel"
echo "${NOVA_VER}" > "${NOVA_DIR}/VERSION"
echo "${NOVA_COMMIT}" > "${NOVA_DIR}/COMMIT"

# Symlink the binary into PATH so admins can run `novapanel status`,
# `novapanel user list`, etc. from any cwd. The panel binary itself
# detects when its first arg is a known CLI subcommand and dispatches
# to the CLI code path; otherwise it boots the HTTP server. One binary,
# both modes. Also expose `nova` as an alias for muscle-memory from the
# old standalone CLI.
ln -sf "${NOVA_DIR}/bin/novapanel" /usr/local/bin/novapanel
ln -sf "${NOVA_DIR}/bin/novapanel" /usr/local/bin/nova

# MOTD: replace the default Ubuntu banner with a NovaPanel-branded one
# so anyone SSH'ing into the box sees panel URLs, version, license tier.
# /etc/update-motd.d scripts run on each new login session and the
# output gets cached at /run/motd.dynamic — pkill with a -HUP to
# update-motd ensures the next login reflects the new banner.
mkdir -p /etc/update-motd.d
cat > /etc/update-motd.d/00-novapanel <<'MOTD_EOF'
#!/bin/sh
# NovaPanel dynamic login banner. Regenerated on each login (via update-motd /
# pam_motd), so system + panel state is always live. No external deps beyond
# coreutils + systemctl — works on any supported Ubuntu/Debian.
. /opt/novapanel/config/.env 2>/dev/null || true
VER=$(cat /opt/novapanel/VERSION 2>/dev/null || echo "?")
HOST=$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo server)
IP=$(hostname -I 2>/dev/null | awk '{print $1}'); [ -n "$IP" ] || IP="your-ip"

# Real ESC char so colours render inside the heredoc on dash (POSIX sh).
E=$(printf '\033')
B="${E}[1m"; D="${E}[0m"; DIM="${E}[2m"; C="${E}[36m"; G="${E}[32m"; R="${E}[31m"

# Live system stats
UPT=$(uptime -p 2>/dev/null | sed 's/^up //'); [ -n "$UPT" ] || UPT="-"
LOAD=$(awk '{print $1", "$2", "$3}' /proc/loadavg 2>/dev/null)
CORES=$(nproc 2>/dev/null || echo "?")
MEM=$(free -m 2>/dev/null | awk '/^Mem:/{p=($2>0)?int($3/$2*100):0; printf "%s / %s MB  %s%%", $3, $2, p}')
DISK=$(df -h / 2>/dev/null | awk 'NR==2{printf "%s / %s  %s", $3, $2, $5}')

# License tier — parsed without jq so the banner never depends on it.
TIER=$(grep -o '"tier"[[:space:]]*:[[:space:]]*"[^"]*"' /etc/novapanel/license.json 2>/dev/null | head -1 | sed 's/.*"\([^"]*\)"$/\1/')
[ -n "$TIER" ] || TIER="community"

# FQDN → show HTTPS on the hostname; always show the HTTP-by-IP fallback ports.
case "$HOST" in *.*) FQDN="$HOST" ;; *) FQDN="" ;; esac

dot() { if systemctl is-active --quiet "$1" 2>/dev/null; then printf "%s*%s %s  " "$G" "$D" "$2"; else printf "%s*%s %s  " "$R" "$D" "$2"; fi; }

printf '\n'
printf '  %s%s> NovaPanel%s %sv%s%s   %s%s (%s)%s\n' "$B" "$C" "$D" "$G" "$VER" "$D" "$DIM" "$HOST" "$IP" "$D"
printf '  %s------------------------------------------------------------%s\n' "$DIM" "$D"
printf '   %sUptime%s %-26s %sLoad%s  %s\n' "$DIM" "$D" "$UPT" "$DIM" "$D" "$LOAD"
printf '   %sMemory%s %-26s %sCPU%s   %s cores\n' "$DIM" "$D" "$MEM" "$DIM" "$D" "$CORES"
printf '   %sDisk /%s %-26s %sTier%s  %s\n' "$DIM" "$D" "$DISK" "$DIM" "$D" "$TIER"
printf '\n'
if [ -n "$FQDN" ]; then
printf '   %sAdmin %s  https://%s:2087   %s.  http://%s:2086%s\n' "$DIM" "$D" "$FQDN" "$DIM" "$IP" "$D"
printf '   %sClient%s  https://%s:2083   %s.  http://%s:2082%s\n' "$DIM" "$D" "$FQDN" "$DIM" "$IP" "$D"
else
printf '   %sAdmin %s  http://%s:2086\n' "$DIM" "$D" "$IP"
printf '   %sClient%s  http://%s:2082\n' "$DIM" "$D" "$IP"
fi
printf '\n'
printf '   '; dot novapanel Panel; dot caddy Caddy; dot postgresql DB; dot mariadb MySQL; dot pdns DNS; dot dovecot Mail; printf '\n'
printf '\n'
printf '   %sCLI%s novapanel status %s.%s user list %s.%s help    %sLogs%s journalctl -u novapanel -f\n' "$DIM" "$D" "$DIM" "$D" "$DIM" "$D" "$DIM" "$D"
printf '\n'
MOTD_EOF
chmod +x /etc/update-motd.d/00-novapanel

# Silence the default Ubuntu motd noise so ours is the only banner: the stock
# "Welcome to Ubuntu" header, the slow ad-fetching news script, the legal help
# text, and the hardware/ESM upsell lines. (The genuinely useful
# 90-updates-available "N packages can be updated" line is intentionally kept.)
for f in 00-header 10-help-text 50-motd-news 88-esm-announce 91-contract-ua-esm-status 91-release-upgrade 85-fwupd 98-fsck-at-reboot; do
    chmod -x "/etc/update-motd.d/$f" 2>/dev/null || true
done

# Render once now so the operator's very next login already shows it.
run-parts /etc/update-motd.d > /run/motd.dynamic 2>/dev/null || true

stop_spinner "Downloaded + verified (${ACTUAL_SIZE} bytes, sha256=${EXPECTED_SHA:0:12}…)"

# systemd unit: try a hosted copy first, fall back to writing inline
# below if it's not on R2 yet (the /etc/systemd/system/novapanel.service
# block in the Configuration step further down will overwrite either way).

# ── Database Migration ─────────────────────────────
# CDN edition: migrations run inside the panel binary at startup
# (internal/migrations is //go:embed-ed and applied by
# database.ApplyMigrationsFromFS). Admin user creation is deferred
# until after the panel is started — see the post-start block below.
step "Database"
start_spinner "Hashing admin password..."
ADMIN_HASH=$(echo -n "${ADMIN_PASS}" | python3 -c "import sys,bcrypt; print(bcrypt.hashpw(sys.stdin.buffer.read(), bcrypt.gensalt(12)).decode())" 2>/dev/null || echo "")
if [[ -z "$ADMIN_HASH" ]]; then
    stop_spinner "bcrypt hashing failed (python3 + python3-bcrypt missing?)" fail
    apt-get install -y -qq python3-bcrypt >> "$INSTALL_LOG" 2>&1
    ADMIN_HASH=$(echo -n "${ADMIN_PASS}" | python3 -c "import sys,bcrypt; print(bcrypt.hashpw(sys.stdin.buffer.read(), bcrypt.gensalt(12)).decode())" 2>/dev/null || echo "")
fi
stop_spinner "Admin password hashed (will be applied after first start)"

# ── Configuration ──────────────────────────────────

step "Configuration"
start_spinner "Writing config files..."

# .env
cat > ${NOVA_DIR}/config/.env << ENVEOF
NOVA_ENV=production
NOVA_LOG_LEVEL=info
NOVA_CUSTOMER_PORT=8083
NOVA_ADMIN_PORT=8087
NOVA_DB_HOST=localhost
NOVA_DB_PORT=5432
NOVA_DB_NAME=${DB_NAME}
NOVA_DB_USER=${DB_USER}
NOVA_DB_PASSWORD=${DB_PASS}
NOVA_DB_SSLMODE=disable
NOVA_DB_MAX_CONNS=25
NOVA_DB_MIN_CONNS=5
NOVA_REDIS_URL=redis://localhost:6379/0
NOVA_JWT_SECRET=${JWT_SECRET}
NOVA_JWT_ACCESS_TTL=15m
NOVA_JWT_REFRESH_TTL=7d
NOVA_CORS_ORIGINS=http://${SERVER_IP}:2083,http://${SERVER_IP}:2087,http://${HOSTNAME_SET}:2083,http://${HOSTNAME_SET}:2087$([ "$SETUP_SSL" == "yes" ] && echo ",https://${SSL_DOMAIN},https://${SSL_DOMAIN}:2083,https://${SSL_DOMAIN}:2087")
NOVA_TRUSTED_PROXIES=127.0.0.1
NOVA_LICENSE_KEY=
NOVA_LICENSE_SERVER=https://license.novapanel.dev
NOVA_CADDY_API=http://localhost:2019
NOVA_POWERDNS_API=http://localhost:8081
NOVA_POWERDNS_KEY=${PDNS_API_KEY}
NOVA_ACME_EMAIL=${ADMIN_EMAIL}
ENVEOF
chmod 600 ${NOVA_DIR}/config/.env
chown ${NOVA_USER}:${NOVA_USER} ${NOVA_DIR}/config/.env
ln -sf ${NOVA_DIR}/config/.env ${NOVA_DIR}/.env

# Let's Encrypt refuses a placeholder contact (the default admin@novapanel.local,
# example.com, ...) and then issues no certificate at all, leaving 2083/2087
# dead. Without an email Caddy registers the account anonymously.
CADDY_EMAIL_LINE="    email ${ADMIN_EMAIL}"
case "${ADMIN_EMAIL,,}" in
    *@example.com|*@example.net|*@example.org|*.local|*.localhost|*.test|*.invalid|*.example|*@localhost|"") CADDY_EMAIL_LINE="" ;;
esac

# Caddy main config
if [[ "$SETUP_SSL" == "yes" && -n "$SSL_DOMAIN" ]]; then
    cat > /etc/caddy/Caddyfile << CADDYEOF
{
    order coraza_waf first
    admin unix//var/lib/caddy/admin.sock|0600
${CADDY_EMAIL_LINE}
    grace_period 5s
}

# Panel hostname — HTTPS on all ports
${SSL_DOMAIN} {
    reverse_proxy localhost:8083 {
        header_up X-Real-IP {remote_host}
        header_up X-Forwarded-Proto {scheme}
    }
    encode gzip
}

${SSL_DOMAIN}:2083 {
    reverse_proxy localhost:8083 {
        header_up X-Real-IP {remote_host}
    }
    encode gzip
}

${SSL_DOMAIN}:2087 {
    reverse_proxy localhost:8087 {
        header_up X-Real-IP {remote_host}
    }
    encode gzip
}

${SSL_DOMAIN}:8443 {
    root * /opt/novapanel/web/phpmyadmin
    php_fastcgi unix//run/php/php8.3-fpm.sock
    file_server
}

${SSL_DOMAIN}:2096 {
    root * /opt/novapanel/web/roundcube
    php_fastcgi unix//run/php/php8.3-fpm.sock
    file_server
}

# IP / no-domain access — HTTP on the PAIRED ports (cPanel convention: 2082/2086/
# 2095 + 8080). Kept on SEPARATE ports from the HTTPS ones above so a plain
# http://IP:PORT request never lands on a TLS listener (which 400s). All are
# Cloudflare-proxied ports too.
http://:2082 {
    reverse_proxy localhost:8083 {
        header_up X-Real-IP {remote_host}
    }
    encode gzip
}

http://:2086 {
    reverse_proxy localhost:8087 {
        header_up X-Real-IP {remote_host}
    }
    encode gzip
}

http://:8080 {
    root * /opt/novapanel/web/phpmyadmin
    php_fastcgi unix//run/php/php8.3-fpm.sock
    file_server
}

http://:2095 {
    root * /opt/novapanel/web/roundcube
    php_fastcgi unix//run/php/php8.3-fpm.sock
    file_server
}

# Default welcome page (port 80 only)
http://:80 {
    root * /opt/novapanel/web/default
    file_server
    encode gzip
}

import /etc/caddy/sites/*.caddy
CADDYEOF
else
    cat > /etc/caddy/Caddyfile << 'CADDYEOF'
{
    order coraza_waf first
    admin unix//var/lib/caddy/admin.sock|0600
    grace_period 5s
}

# No SSL: everything is HTTP. Serve the panels/webmail/phpMyAdmin on the paired
# HTTP ports (2082/2086/2095/8080) AND on 2083/2087/2096/8443 for backward compat
# — all plain HTTP, no conflict.
http://:2082 {
    reverse_proxy localhost:8083 {
        header_up X-Real-IP {remote_host}
    }
    encode gzip
}

http://:2083 {
    reverse_proxy localhost:8083 {
        header_up X-Real-IP {remote_host}
    }
    encode gzip
}

http://:2086 {
    reverse_proxy localhost:8087 {
        header_up X-Real-IP {remote_host}
    }
    encode gzip
}

http://:2087 {
    reverse_proxy localhost:8087 {
        header_up X-Real-IP {remote_host}
    }
    encode gzip
}

http://:8080 {
    root * /opt/novapanel/web/phpmyadmin
    php_fastcgi unix//run/php/php8.3-fpm.sock
    file_server
}

http://:8443 {
    root * /opt/novapanel/web/phpmyadmin
    php_fastcgi unix//run/php/php8.3-fpm.sock
    file_server
}

http://:2095 {
    root * /opt/novapanel/web/roundcube
    php_fastcgi unix//run/php/php8.3-fpm.sock
    file_server
}

http://:2096 {
    root * /opt/novapanel/web/roundcube
    php_fastcgi unix//run/php/php8.3-fpm.sock
    file_server
}

http://:80 {
    root * /opt/novapanel/web/default
    file_server
    encode gzip
}

import /etc/caddy/sites/*.caddy
CADDYEOF
fi

# Resilience: the base Caddyfile above declares `order coraza_waf first`, which
# only stock-plus-Coraza Caddy understands. If the WAF-enabled Caddy couldn't be
# obtained (the hosted build service was down / the Coraza module lagged a new
# Caddy release, or --skip-waf was passed), we're on stock Caddy — which fails to
# start with "coraza_waf is not a registered directive". Strip that global line so
# Caddy starts and serves every site normally; WAF simply stays unavailable until
# a WAF-enabled Caddy is installed. Without this a transient upstream build outage
# leaves the whole box with no web server.
if [ -z "$CADDY_GOT" ]; then
    sed -i '/order coraza_waf first/d' /etc/caddy/Caddyfile
    echo "INFO: stock Caddy in use (no Coraza) — removed 'order coraza_waf first' so Caddy can start; WAF unavailable until a WAF-enabled Caddy is installed." >> "$INSTALL_LOG"
fi

rm -f /etc/caddy/sites/phpmyadmin.caddy /etc/caddy/sites/roundcube.caddy 2>/dev/null || true
# No webmail installed (--no-mail): drop its 2095/2096 blocks.
[[ -d /opt/novapanel/web/roundcube ]] || sed -i '/:209[56] {$/,/^}$/d' /etc/caddy/Caddyfile

# Service ports (cPanel-convention pairs, all Cloudflare-proxied):
#   panels 2083/2087 HTTPS + 2082/2086 HTTP; phpMyAdmin 8443/8080; webmail 2096/2095
# HTTP and HTTPS on SEPARATE ports so http://IP:PORT never hits a TLS listener.
# 2083/2087 are opened in the firewall step below.
ufw allow 2082/tcp >> "$INSTALL_LOG" 2>&1 || true
ufw allow 2086/tcp >> "$INSTALL_LOG" 2>&1 || true
ufw allow 8443/tcp >> "$INSTALL_LOG" 2>&1 || true
ufw allow 8080/tcp >> "$INSTALL_LOG" 2>&1 || true
if [[ -d /opt/novapanel/web/roundcube ]]; then
    ufw allow 2096/tcp >> "$INSTALL_LOG" 2>&1 || true
    ufw allow 2095/tcp >> "$INSTALL_LOG" 2>&1 || true
fi

# Systemd service — written inline since CDN-edition has no source tree
cat > /etc/systemd/system/novapanel.service <<'SVCEOF'
[Unit]
Description=NovaPanel Hosting Control Panel
Documentation=https://novapanel.dev
After=network-online.target postgresql.service redis-server.service
Wants=network-online.target redis-server.service
Requires=postgresql.service

[Service]
Type=simple
User=novapanel
Group=novapanel
WorkingDirectory=/opt/novapanel
EnvironmentFile=/opt/novapanel/config/.env
ExecStart=/opt/novapanel/bin/novapanel
Restart=always
RestartSec=5
TimeoutStartSec=120
SyslogIdentifier=novapanel

NoNewPrivileges=false
PrivateTmp=yes
ProtectSystem=true
ProtectHome=read-only
ReadWritePaths=/srv /var/log/novapanel /var/lib/novapanel /var/spool/cron /etc/novapanel -/etc/caddy -/etc/php -/etc/postfix -/etc/dovecot -/etc/powerdns -/etc/vsftpd -/etc/opendkim -/etc/opendmarc -/etc/fail2ban
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=no
RestrictRealtime=yes
LockPersonality=yes

LimitNOFILE=65535
MemoryMax=2G
CPUQuota=200%
TasksMax=2048

[Install]
WantedBy=multi-user.target
SVCEOF
chown novapanel:novapanel "${NOVA_LICENSE_DIR}/license.json" 2>/dev/null || true
# systemd before v253 (Ubuntu 22.04, Debian 11/12) turns the seccomp-based
# options above into NoNewPrivileges for a User= service, and sudo then refuses
# to run: the panel could change nothing on the server. Ask systemd itself; only
# where it forces the flag, turn those four options off (same drop-in as
# `novapanel repair` writes).
if systemd-run --wait --pipe -q -p User=nobody -p NoNewPrivileges=false \
     -p ProtectKernelModules=yes -p ProtectKernelTunables=yes -p LockPersonality=yes -p RestrictRealtime=yes \
     grep -q '^NoNewPrivs:[[:space:]]*1' /proc/self/status >> "$INSTALL_LOG" 2>&1; then
    mkdir -p /etc/systemd/system/novapanel.service.d
    cat > /etc/systemd/system/novapanel.service.d/10-allow-sudo.conf <<'NNPEOF'
# Written by NovaPanel (novapanel repair / installer). This systemd version
# turns these options into NoNewPrivileges, which stops the panel's sudo.
[Service]
ProtectKernelModules=no
ProtectKernelTunables=no
LockPersonality=no
RestrictRealtime=no
NNPEOF
    echo "── systemd forces NoNewPrivileges here: wrote novapanel.service.d/10-allow-sudo.conf" >> "$INSTALL_LOG"
fi

# Permissions
chown -R ${NOVA_USER}:${NOVA_USER} ${NOVA_DIR}
chown -R ${NOVA_USER}:${NOVA_USER} ${NOVA_LOG}
chown -R ${NOVA_USER}:${NOVA_USER} ${NOVA_DATA}
chown -R ${NOVA_USER}:${NOVA_USER} /srv/sites
# Backups hold every customer's files and database dumps: root and the panel
# only (they used to be readable by every hosting customer).
chmod 750 ${NOVA_DATA}/backups
# Webmail's config holds its database password: its PHP pool (www-data) and
# the panel only. After the chown -R above, which would otherwise undo it.
if [[ -f /opt/novapanel/web/roundcube/config/config.inc.php ]]; then
    chown www-data:${NOVA_USER} /opt/novapanel/web/roundcube/config/config.inc.php
    chmod 640 /opt/novapanel/web/roundcube/config/config.inc.php
fi
chown ${NOVA_USER}:${NOVA_USER} /etc/caddy/sites
# The panel rewrites the base Caddyfile in place when provisioning panel HTTPS
# (admin "Enable HTTPS for the panel") and when un-jamming duplicate site blocks,
# so it must own it — Caddy still reads it (mode stays 0644).
chown ${NOVA_USER}:${NOVA_USER} /etc/caddy/Caddyfile 2>/dev/null || true
chown caddy:caddy /var/log/caddy
chmod 755 /var/log/caddy ${NOVA_DATA}/tmp

stop_spinner "Configuration written"

# ── Firewall + Security ────────────────────────────

step "Security"
start_spinner "Configuring firewall, Fail2Ban, kernel..."
# ufw rule order matters when the firewall is already active — we
# add every allow rule FIRST, then set the default deny, then enable.
# Otherwise "ufw default deny incoming" applies before 22/tcp is
# allowed and a remote installer loses its own SSH session.
ufw allow 22/tcp    >> "$INSTALL_LOG" 2>&1 || true
ufw allow 80/tcp    >> "$INSTALL_LOG" 2>&1 || true
ufw allow 443/tcp   >> "$INSTALL_LOG" 2>&1 || true
ufw allow 443/udp   >> "$INSTALL_LOG" 2>&1 || true   # HTTP/3
ufw allow 2083/tcp  >> "$INSTALL_LOG" 2>&1 || true
ufw allow 2087/tcp  >> "$INSTALL_LOG" 2>&1 || true
[[ "$INSTALL_MAIL" == "yes" ]] && {
    ufw allow 25/tcp  >> "$INSTALL_LOG" 2>&1 || true
    ufw allow 587/tcp >> "$INSTALL_LOG" 2>&1 || true
    ufw allow 465/tcp >> "$INSTALL_LOG" 2>&1 || true
    ufw allow 993/tcp >> "$INSTALL_LOG" 2>&1 || true
    ufw allow 995/tcp >> "$INSTALL_LOG" 2>&1 || true
}
[[ "$INSTALL_FTP" == "yes" ]] && {
    ufw allow 21/tcp >> "$INSTALL_LOG" 2>&1 || true
    ufw allow 30000:31000/tcp >> "$INSTALL_LOG" 2>&1 || true
}
[[ "$INSTALL_DNS" == "yes" ]] && {
    ufw allow 53/tcp >> "$INSTALL_LOG" 2>&1 || true
    ufw allow 53/udp >> "$INSTALL_LOG" 2>&1 || true
}
ufw default deny incoming >> "$INSTALL_LOG" 2>&1 || true
ufw default allow outgoing >> "$INSTALL_LOG" 2>&1 || true
ufw --force enable >> "$INSTALL_LOG" 2>&1 || true

# Log rotation — without this /var/log/caddy can grow gigabytes on
# a busy host. daily + rotate 14 keeps two weeks.
cp "${NOVA_DIR}/scripts/logrotate.novapanel" /etc/logrotate.d/novapanel 2>/dev/null || \
    cp ${NOVA_DIR}/scripts/logrotate.novapanel /etc/logrotate.d/novapanel 2>/dev/null || true
chmod 0644 /etc/logrotate.d/novapanel 2>/dev/null || true

mkdir -p /etc/fail2ban/jail.d /etc/fail2ban/filter.d 2>/dev/null || true
# The panel logs to journald (SyslogIdentifier=novapanel), not to a file —
# /var/log/novapanel/panel.log never exists, and fail2ban refuses to start
# a jail whose logpath is missing. Read the journal directly instead
# (requires python3-systemd, installed with the base deps).
cat > /etc/fail2ban/jail.d/novapanel.conf 2>/dev/null << 'F2BEOF'
[novapanel-auth]
enabled = true
port = 2083,2087
filter = novapanel-auth
backend = systemd
journalmatch = _SYSTEMD_UNIT=novapanel.service
maxretry = 5
bantime = 12h
findtime = 300
F2BEOF
cat > /etc/fail2ban/filter.d/novapanel-auth.conf 2>/dev/null << 'F2BFILTER'
[Definition]
failregex = .*"status":401.*"ip":"<HOST>".*
ignoreregex =
F2BFILTER
# Debian 12+ ships journald-only (no rsyslog, no /var/log/auth.log), and
# the distro package enables the sshd jail by default — with the file
# backend it finds no log and the WHOLE fail2ban service fails to start.
# The systemd backend reads sshd from the journal and works on Ubuntu
# too, so set it unconditionally.
cat > /etc/fail2ban/jail.d/zz-sshd-systemd.conf 2>/dev/null << 'F2BSSHD'
[sshd]
backend = systemd
F2BSSHD
run systemctl restart fail2ban || true

cat > /etc/sysctl.d/99-novapanel.conf << 'SYSEOF'
net.core.somaxconn = 65535
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
fs.file-max = 2097152
vm.swappiness = 10
SYSEOF
sysctl -p /etc/sysctl.d/99-novapanel.conf >> "$INSTALL_LOG" 2>&1 || true

# MOTD display wiring. The NovaPanel banner (/etc/update-motd.d/00-novapanel)
# was already installed + made executable above — do NOT chmod -x the whole
# dir here (that previously disabled our own banner). pam_motd prints
# /run/motd.dynamic on login for both Ubuntu and Debian; PrintMotd=no avoids
# sshd double-printing on top of pam. Blank the static /etc/motd so only our
# dynamic banner shows.
sed -i 's/^#\?PrintMotd.*/PrintMotd no/' /etc/ssh/sshd_config 2>/dev/null || true
: > /etc/motd 2>/dev/null || true

# Ubuntu's pam_motd regenerates /run/motd.dynamic from update-motd.d at each
# login; Debian's does NOT (it only reads /run/motd.dynamic if present). A tiny
# systemd timer keeps the file fresh on both — safe (no PAM edits, no SSH
# lockout risk) and harmless on Ubuntu where pam refreshes it live anyway.
# Every 15 min at idle priority, skipping landscape-sysinfo + motd-news: the
# old 2-min run-parts of everything was a CPU spike every 2 minutes, forever.
# ("$$" is a literal "$" in a unit file.) Keep in step with the panel's
# internal/services/system/motd.go, which repairs older installs.
cat > /etc/systemd/system/novapanel-motd.service <<'MOTDSVC_EOF'
[Unit]
Description=Regenerate NovaPanel dynamic MOTD
[Service]
Type=oneshot
Nice=19
IOSchedulingClass=idle
ExecStart=/bin/sh -c 'for f in /etc/update-motd.d/*; do case "$${f##*/}" in *landscape*|*motd-news*|*.*) continue;; esac; [ -x "$$f" ] && "$$f"; done > /run/motd.dynamic 2>/dev/null; exit 0'
MOTDSVC_EOF
cat > /etc/systemd/system/novapanel-motd.timer <<'MOTDTIMER_EOF'
[Unit]
Description=Refresh NovaPanel dynamic MOTD periodically
[Timer]
OnBootSec=20s
OnUnitActiveSec=15min
[Install]
WantedBy=timers.target
MOTDTIMER_EOF
systemctl daemon-reload >> "$INSTALL_LOG" 2>&1 || true
systemctl enable --now novapanel-motd.timer >> "$INSTALL_LOG" 2>&1 || true
systemctl reload sshd >> "$INSTALL_LOG" 2>&1 || systemctl reload ssh >> "$INSTALL_LOG" 2>&1 || true

stop_spinner "Firewall + Fail2Ban + MOTD configured"

# ── Start Services ─────────────────────────────────

step "Starting NovaPanel"
start_spinner "Starting services..."
# Restore the apt-daily timers we masked at the start of the install
# so security updates resume in the background.
run systemctl unmask apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
# Distribution security updates (MariaDB, Postfix, OpenSSL, the kernel) only
# install themselves through unattended-upgrades. Minimal Debian images and some
# trimmed Ubuntu templates do not ship it, and enabling a service that is not
# installed did nothing. The panel re-checks this at every boot.
if ! dpkg-query -W -f='${Status}' unattended-upgrades 2>/dev/null | grep -q "install ok installed"; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -o DPkg::Lock::Timeout=600 unattended-upgrades >> "$INSTALL_LOG" 2>&1 || true
fi
if ! grep -rqsE 'APT::Periodic::Unattended-Upgrade[[:space:]]+"[01]"' /etc/apt/apt.conf.d/; then
    printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > /etc/apt/apt.conf.d/20auto-upgrades
fi
run systemctl enable --now apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service 2>/dev/null || true

run systemctl daemon-reload
run systemctl enable novapanel
run systemctl restart caddy
run systemctl start novapanel

sleep 3

if systemctl is-active --quiet novapanel; then
    STATUS="${GREEN}● Running${NC}"
else
    STATUS="${RED}● Failed${NC} — check: ${DIM}journalctl -u novapanel -n 50${NC}"
fi
stop_spinner "NovaPanel started"

# ── Apply admin credentials post-start ─────────────
# Migrations run on the first panel startup. Wait for the users table
# to exist, then INSERT/UPDATE the admin row with operator's chosen
# email + username + bcrypt-hashed password.
if [[ -n "$ADMIN_HASH" ]]; then
    start_spinner "Applying admin credentials..."
    APPLIED=0
    LAST_ERR=""
    # 90 retries × 1s = 90s wall-clock max. Migrations run on the first panel
    # start and create the users table; we poll for it. Do NOT bail just because
    # the service isn't active on an early iteration — it may still be starting
    # (systemd "activating"), and bailing early is exactly what made a slow/late
    # start fall back to the default-seed admin. We wait the full window and only
    # diagnose the reason afterwards.
    for i in $(seq 1 90); do
        EXISTS=$(PGPASSWORD="${DB_PASS}" psql -h localhost -U ${DB_USER} -d ${DB_NAME} -tAc "SELECT to_regclass('public.users')" 2>>"$INSTALL_LOG" || true)
        if [[ "$EXISTS" == "users" ]]; then
            if PGPASSWORD="${DB_PASS}" psql -v ON_ERROR_STOP=1 -h localhost -U ${DB_USER} -d ${DB_NAME} >> "$INSTALL_LOG" 2>&1 <<EOF
INSERT INTO users (email, username, password_hash, role)
VALUES ('${ADMIN_EMAIL}', '${ADMIN_USER}', '${ADMIN_HASH}', 'admin')
ON CONFLICT (username) DO UPDATE SET
    email = EXCLUDED.email,
    password_hash = EXCLUDED.password_hash,
    is_active = true,
    updated_at = NOW();
-- Remove the default-seed admin (migration 001 ships admin@novapanel.local with
-- a fixed password as a fallback). Now that the operator's own admin is applied,
-- the seed is a known-password backdoor — drop it, unless the operator chose it
-- as their own account (guarded by the email mismatch).
DELETE FROM users
WHERE username = 'admin' AND email = 'admin@novapanel.local' AND email <> '${ADMIN_EMAIL}';
EOF
            then
                APPLIED=1
            else
                LAST_ERR="INSERT/UPDATE failed — see $INSTALL_LOG"
            fi
            break
        fi
        sleep 1
    done
    if [[ $APPLIED -ne 1 && -z "$LAST_ERR" ]]; then
        if systemctl is-active --quiet novapanel; then
            LAST_ERR="users table did not appear within 90s — see $INSTALL_LOG"
        else
            LAST_ERR="novapanel service is not running (check: journalctl -u novapanel -n 50)"
        fi
    fi
    if [[ $APPLIED -eq 1 ]]; then
        stop_spinner "Admin credentials applied (login: $ADMIN_USER / your chosen password)"
    else
        stop_spinner "Couldn't apply admin credentials: $LAST_ERR — falling back to default seed" fail
        echo -e "  ${YELLOW}Default credentials: admin@novapanel.local / NovaPanel@2024${NC}" >&2
        echo -e "  ${YELLOW}Change immediately after first login.${NC}" >&2
        ADMIN_EMAIL="admin@novapanel.local"
        ADMIN_USER="admin"
        ADMIN_PASS="NovaPanel@2024"
    fi
fi

# Cleanup
rm -rf /tmp/gopath 2>/dev/null || true

DURATION=$SECONDS

# Service health check — lists every service the installer actually
# enables, so the admin gets an honest snapshot at the end. Each entry
# is gated by whether the relevant --no-* flag was used OR whether the
# service unit exists on disk (for core services installed via deps of
# others like php-fpm, mariadb, clamav).
svc_status() {
    # Allow the caller to pass socket-activated units or timers
    # explicitly — default to .service otherwise.
    local unit="$1"
    case "$unit" in
        *.service|*.socket|*.timer|*.target|*.mount) : ;;
        *) unit="${unit}.service" ;;
    esac
    if systemctl list-unit-files --quiet "$unit" 2>/dev/null | grep -q "^${unit}"; then
        if systemctl is-active --quiet "$unit" 2>/dev/null; then
            echo -e "    ${GREEN}●${NC} $1"
        else
            echo -e "    ${RED}●${NC} $1"
        fi
    fi
}

echo ""
echo -e "  ${BOLD}Service Status:${NC}"
svc_status novapanel
svc_status caddy
svc_status postgresql
svc_status redis-server
svc_status mariadb
svc_status fail2ban
[[ "$INSTALL_PHP"    == "yes" ]] && svc_status php8.3-fpm
[[ "$INSTALL_MAIL"   == "yes" ]] && { svc_status postfix; svc_status dovecot; svc_status opendkim; svc_status opendmarc; svc_status spamassassin; }
[[ "$INSTALL_FTP"    == "yes" ]] && svc_status vsftpd
[[ "$INSTALL_DNS"    == "yes" ]] && svc_status pdns
[[ "$INSTALL_CLAMAV" == "yes" ]] && { svc_status clamav-daemon; svc_status clamav-freshclam; }

# ── Done ───────────────────────────────────────────

PANEL_URL="http://${SERVER_IP}"

echo ""
echo ""
banner_top "$GREEN"
banner_line "" "$GREEN"
banner_line "  ${GREEN}${BOLD}✓ NovaPanel installed successfully!${NC}" "$GREEN"
banner_line "" "$GREEN"
banner_bot "$GREEN"
echo ""
echo -e "  ${BOLD}Status:${NC}        ${STATUS}"
echo -e "  ${BOLD}Installed in:${NC}  ${GREEN}$((DURATION / 60))m $((DURATION % 60))s${NC}"
echo ""
NOVA_BOX_W=64
boxtop
boxline "  ${BOLD}Panel Access${NC}"
boxline ""
if [[ "$SETUP_SSL" == "yes" && -n "$SSL_DOMAIN" ]]; then
boxline "  Customer Panel   ${BOLD}https://${SSL_DOMAIN}:2083${NC}"
boxline "  Admin Panel      ${BOLD}https://${SSL_DOMAIN}:2087${NC}"
boxline "  phpMyAdmin       ${BOLD}https://${SSL_DOMAIN}:8443${NC}"
[[ -d /opt/novapanel/web/roundcube ]] && boxline "  Roundcube Mail   ${BOLD}https://${SSL_DOMAIN}:2096${NC}"
CERT_NOTE="  ${DIM}Cert issues once DNS points here. By IP: http://${SERVER_IP}:2086${NC}"
else
boxline "  Customer Panel   ${BOLD}http://${SERVER_IP}:2082${NC}"
boxline "  Admin Panel      ${BOLD}http://${SERVER_IP}:2086${NC}"
boxline "  phpMyAdmin       ${BOLD}http://${SERVER_IP}:8080${NC}"
[[ -d /opt/novapanel/web/roundcube ]] && boxline "  Roundcube Mail   ${BOLD}http://${SERVER_IP}:2095${NC}"
CERT_NOTE="  ${DIM}Add a domain in Settings > General to enable HTTPS${NC}"
fi
boxline ""
boxline "  ${BOLD}Login Credentials${NC}"
boxline "  Email:     ${GREEN}${ADMIN_EMAIL}${NC}"
boxline "  Password:  ${GREEN}${ADMIN_PASS}${NC}"
boxline ""
boxline "  ${BOLD}Database${NC}"
boxline "  Host: localhost  DB: ${DB_NAME}  User: ${DB_USER}"
boxline "  Password:  ${YELLOW}${DB_PASS}${NC}"
boxbot
# The cert/domain hint is a note, not a field — print it under the box so a long
# "http://<ip>:2086" line can't blow out the right border (it did before).
echo -e "$CERT_NOTE"
echo ""
echo -e "  ${BOLD}Useful Commands:${NC}"
echo -e "    ${DIM}systemctl status novapanel${NC}        Service status"
echo -e "    ${DIM}journalctl -u novapanel -f${NC}        Live logs"
echo -e "    ${DIM}nova status${NC}                       Panel status"
# `nova update` — NOT `nova-update`. That name belongs to the source-build
# installer, which symlinks it to scripts/update.sh (git clone + go build).
# This edition never installs that script, so the old text named a command
# that does not exist here. `nova update` downloads the verified binary from
# the CDN, which is the correct path for a CDN install.
echo -e "    ${DIM}nova update${NC}                       Update to latest"
echo ""

# Save credentials to file
cat > /root/.novapanel-credentials << CREDEOF
NovaPanel Installation Credentials
===================================
Installed: $(date)
Version:   ${NOVA_VERSION}

Customer Panel: ${PANEL_URL}:2083
Admin Panel:    ${PANEL_URL}:2087

Admin Email:    ${ADMIN_EMAIL}
Admin User:     ${ADMIN_USER}
Admin Password: ${ADMIN_PASS}

Database:
  Host:     localhost
  Name:     ${DB_NAME}
  User:     ${DB_USER}
  Password: ${DB_PASS}

JWT Secret:     ${JWT_SECRET}
PowerDNS Key:   ${PDNS_API_KEY}

Config File:    ${NOVA_DIR}/config/.env
Service File:   /etc/systemd/system/novapanel.service
CREDEOF
chmod 600 /root/.novapanel-credentials

echo -e "  ${YELLOW}${BOLD}⚠  Credentials saved to /root/.novapanel-credentials${NC}"
echo -e "  ${YELLOW}${BOLD}⚠  Keep this file safe and delete when no longer needed!${NC}"
echo ""
