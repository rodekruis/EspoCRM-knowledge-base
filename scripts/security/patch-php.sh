#!/usr/bin/env bash
[ -z "${BASH_VERSION:-}" ] && exec /bin/bash "$0" "$@"   # Run Command may start scripts with sh

# ===================== SETTINGS - edit these before pasting into Portal > Run command =====================
MODE="${MODE:-apply}"                   # apply (patch) | report (changes nothing) | mitigate
MIN_FIXED_VERSIONS="8.2.37 8.3.38 8.4.29 8.5.14 8.6.1"   # php.net security releases, 17 Dec 2026
FIXED_VERSIONS="${FIXED_VERSIONS-$MIN_FIXED_VERSIONS}"
MITIGATE="${MITIGATE:-1}"               # apply: switch off upload_progress (php2shell only)
REBUILD="${REBUILD:-1}"                 # apply: build a local patched image when no patched tag exists
SKIP_CONTAINERS="${SKIP_CONTAINERS:-}"  # e.g. "espocrm-websocket,other"
SKIP_HOST="${SKIP_HOST:-0}"             # 1 = containers only
HOST_REPO="${HOST_REPO:-auto}"          # auto (default: Surý only if configured repos have no fix) | never | always
SITE_PROBE_PATH="${SITE_PROBE_PATH:-}"  # optional PHP-backed absolute URL path for non-EspoCRM applications
# ============================================================================================================
# php2shell-patch: find and patch PHP for CVE-2026-151113 (Apache mod_php use-after-free)
# and CVE-2026-129289 (PHP-FPM request smuggling).
# The November PHP releases also include the earlier php2shell RCE fixes (CVE-2026-109618 / CVE-2026-109619).
# Upstream advisory: https://github.com/php/php-src/security/advisories/GHSA-qc49-hpvq-g2w6
# on ONE Linux VM — both PHP installed on the VM itself and PHP inside every running
# Docker container — so EspoCRM is covered whether it was installed natively or with Docker.
# Built to run as root through Azure Run Command (ARM Microsoft.Compute/virtualMachines/runCommands).
#
# SETTINGS: edit the block at the top, or set them as environment variables (the ARM template / fleet
# script does that):
#   MODE            apply    (default) see below
#                   report   inventory only, changes nothing
#                   mitigate switch off session.upload_progress (php2shell stop-gap only)
#                   (apply = upgrade PHP; where still unpatched afterwards, mitigate - see MITIGATE)
#   FIXED_VERSIONS  first release per branch that fixes all four CVEs, or a later release.
#                   Defaults to MIN_FIXED_VERSIONS. Leave empty to skip upstream version checks
#                   and container upgrades.
#   MITIGATE        1 (default): in apply mode, apply the php2shell stop-gap where PHP stays unpatched.
#                   This does not mitigate CVE-2026-151113 or CVE-2026-129289. Keep FastCGI connection reuse disabled
#                   (nginx fastcgi_keep_conn off, the default) while waiting for the update.
#   REBUILD         1 (default): in apply mode, when no patched image exists for a container's own
#                   tag (old pinned versions such as espocrm/espocrm:9.2.5-fpm), build a local image
#                   that keeps the app untouched and swaps in the patched PHP binaries of the same
#                   branch and distro from the official php image
#   SKIP_CONTAINERS comma-separated container names to leave alone
#   SKIP_HOST       1: only handle containers (default 0)
#   HOST_REPO       auto (default): upgrade from configured repos first; only if host PHP is still
#                   vulnerable afterwards, add packages.sury.org/php (supported Ubuntu LTS) and upgrade again.
#                   Distro backports must cover all four CVEs. Ubuntu USN-8948 alone only fixes
#                   php2shell, even if the package is newer than the October fixed version.
#                   never: configured repos only · always: enable the Surý repository before upgrading
#                   Whenever Surý is added, the generic packages (php, php-cli, php-fpm, php-<ext>,
#                   libapache2-mod-php) are put on apt-mark hold: the repo stays in the apt sources, and
#                   without the hold a later routine `apt upgrade` could pull its newest PHP branch and
#                   switch /usr/bin/php. The summary says when this happened.
#   SITE_PROBE_PATH optional PHP-backed URL path for other applications, e.g. /health.php.
#                   Its HTTP status must match before and after recreation and rollback.
#
# PHP NEVER CHANGES BRANCH: 8.2 stays 8.2, 8.3 stays 8.3 (apps such as EspoCRM 8 don't run on newer
#   branches). Only the latest patch release of the branch already in use is installed.
#
# WHAT "apply" DOES
#   Host: upgrades only the installed branch-versioned PHP packages (php8.x-*, libapache2-mod-php8.x, plesk-php8x-*) with
#     apt or dnf/yum (optionally via packages.sury.org/php, see HOST_REPO). Only if a package actually changed
#     are the php-fpm / Apache units that were running restarted, so re-runs don't interrupt sites.
#     Verifies via the package changelog (distro backports) or the upstream version, including a
#     separate check of installed apt mod_php packages. The summary lists package changes and restarts.
#   Containers (grouped per image): 1) re-pull the same tag and use it only if its PHP is patched
#     AND the app version env (e.g. ESPOCRM_VERSION) is unchanged — a floating tag such as
#     espocrm/espocrm:fpm is never allowed to upgrade EspoCRM behind your back; 2) otherwise rebuild
#     locally (REBUILD=1). The patched image is tagged with the SAME name, the original is kept as
#     php2shell-backup/<name>, and compose services are recreated with --no-deps --pull never.
#     Each recreated service is checked (running, healthy, PHP version and baseline HTTP status).
#     EspoCRM API endpoints and SITE_PROBE_PATH, when set, are also checked before and after.
#     An unavailable baseline prevents recreation. Failed recreation triggers a verified rollback.
#   Digest-pinned and non-Compose containers require manual updates. PHP versions are
#     checked via the CLI; separately verify custom images with a different mod_php build.
#
# OUTPUT: full log on stdout and /var/log/php2shell-patch.log; a compact SUMMARY block at the end
# (Run Command keeps only the last 4 KB of output in the instance view).
# EXIT: 0 = nothing left vulnerable · 1 = something still needs action · 2 = bad settings / busy
set -uo pipefail
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

LOG_FILE="${LOG_FILE:-/var/log/php2shell-patch.log}"
INI_NAME='zz-php2shell.ini'
INI_LINE='session.upload_progress.enabled = Off'
MIN_FREE_KB=$((3 * 1024 * 1024))
RUN_ID="$(date -u +%Y%m%d%H%M%S)"
WHY_FILE="$(mktemp)"; trap 'rm -f "$WHY_FILE"' EXIT

SUMMARY=()
NEED_ACTION=0
NO_VERDICT=0

mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null
exec > >(tee -a "$LOG_FILE") 2>&1

log() { echo "[php2shell $(date -u +%H:%M:%S)] $*" >&2; }   # stderr: keeps $(...) results clean
add() { SUMMARY+=("$*"); [[ "$*" == *" UNKNOWN "* ]] && NO_VERDICT=1; return 0; }
flag() { NEED_ACTION=1; add "$@"; }

# ---------- settings check ----------
case "$MODE" in report|mitigate|apply) ;; *) log "MODE must be report, mitigate or apply (got '$MODE')"; exit 2 ;; esac
if [ -n "$FIXED_VERSIONS" ] && ! [[ "$FIXED_VERSIONS" =~ ^[0-9]+\.[0-9]+\.[0-9]+([[:space:]]+[0-9]+\.[0-9]+\.[0-9]+)*$ ]]; then
  log "FIXED_VERSIONS must look like '$MIN_FIXED_VERSIONS' (got '$FIXED_VERSIONS')"; exit 2
fi
case "$HOST_REPO" in auto|always|never) ;; *) log "HOST_REPO must be auto, always or never (got '$HOST_REPO')"; exit 2 ;; esac
case "$SITE_PROBE_PATH" in ""|/*) ;; *) log "SITE_PROBE_PATH must begin with /"; exit 2 ;; esac
[ "$(id -u)" = 0 ] || { log "must run as root"; exit 2; }

# ---------- version helpers ----------
upstream() { local v="${1%%-*}"; echo "${v%%+*}"; }          # 8.1.2-1ubuntu2.18 -> 8.1.2
branch() { local v; v="$(upstream "$1")"; echo "${v%.*}"; }   # 8.3.37 -> 8.3
ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }
fixed_for() {   # first fixed version for the branch of $1, empty if none listed
  local b f; b="$(branch "$1")"
  for f in $FIXED_VERSIONS; do [ "${f%.*}" = "$b" ] && { echo "$f"; return; }; done
}
judge() {   # judge <version> -> patched | vulnerable | eol | unknown
  local v f; v="$(upstream "$1")"
  [ -z "$FIXED_VERSIONS" ] && { echo unknown; return; }
  f="$(fixed_for "$v")"
  [ -z "$f" ] && { echo eol; return; }
  if ver_ge "$v" "$f"; then echo patched; else echo vulnerable; fi
}

for v in $FIXED_VERSIONS; do
  for f in $MIN_FIXED_VERSIONS; do
    if [ "${v%.*}" = "${f%.*}" ] && ! ver_ge "$v" "$f"; then
      log "FIXED_VERSIONS entry $v must be at least $f to cover CVE-2026-151113"; exit 2
    fi
  done
done

exec 9>/run/lock/php2shell-patch.lock
flock -n 9 || { log "another php2shell-patch run is in progress"; exit 2; }
# don't collide with the weekly EspoCRM infrastructure refresh (EspoCRM-knowledge-base/scripts/image-refresh)
exec 8>/run/lock/espocrm-image-refresh.lock
flock -w 900 8 || { log "espocrm-image-refresh has been running for 15 min; try again later"; exit 2; }

# ======================================================================
# HOST
# ======================================================================
PKG=""
if command -v dpkg-query >/dev/null 2>&1; then PKG=apt
elif command -v dnf >/dev/null 2>&1; then PKG=dnf
elif command -v yum >/dev/null 2>&1; then PKG=yum
fi

host_php_pkgs() {
  # apt: ONLY branch-versioned packages (php8.3-fpm, libapache2-mod-php8.3, plesk-php83-*). The generic
  # metapackages (php, php-fpm, php-mysql, ...) are left out: with the Surý repository they point at the
  # newest branch, and upgrading them would install e.g. PHP 8.5 next to 8.3.
  # rpm: package names are unversioned but follow the enabled module stream (dnf module php:8.2),
  # so an upgrade stays on the same branch.
  case "$PKG" in
    apt) dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'php*' 'libapache2-mod-php*' 'plesk-php*' 2>/dev/null \
           | awk '$1 ~ /^ii/ {print $2}' \
           | grep -E '^(php[0-9]+\.[0-9]+(-.+)?|libapache2-mod-php[0-9]+\.[0-9]+|plesk-php[0-9]+(-.+)?)$' ;;
    dnf|yum) rpm -qa --qf '%{NAME}\n' 'php*' 'plesk-php*' 'ea-php*' 2>/dev/null ;;
  esac | sort -u
}

host_modphp_pkgs() {
  [ "$PKG" = apt ] || return 0
  host_php_pkgs | grep -E '^libapache2-mod-php[0-9]+\.[0-9]+$' || true
}

host_pkg_versions() {   # "<package> <version>" per installed PHP package
  local pkgs; pkgs="$(host_php_pkgs | tr '\n' ' ')"
  [ -z "${pkgs// }" ] && return 0
  case "$PKG" in
    # shellcheck disable=SC2086
    apt) dpkg-query -W -f='${Package} ${Version}\n' $pkgs 2>/dev/null ;;
    # shellcheck disable=SC2086
    dnf|yum) rpm -q --qf '%{NAME} %{VERSION}-%{RELEASE}\n' $pkgs 2>/dev/null ;;
  esac
}

host_php_bins() {
  {
    command -v php 2>/dev/null
    ls -1 /usr/bin/php[0-9]* /usr/sbin/php-fpm* /usr/local/bin/php /usr/local/sbin/php-fpm \
          /opt/plesk/php/*/bin/php /opt/remi/*/root/usr/bin/php /opt/cpanel/ea-php*/root/usr/bin/php 2>/dev/null
  } | while read -r b; do [ -x "$b" ] && readlink -f "$b"; done | sort -u
}

bin_version() { local v; v="$("$1" -v 2>/dev/null | awk 'NR==1 && $1=="PHP" {print $2}')"; is_ver "$v" && echo "$v"; }

bin_pkg() {
  case "$PKG" in
    apt) dpkg -S "$1" 2>/dev/null | head -n1 | cut -d: -f1 ;;
    dnf|yum) rpm -qf "$1" --qf '%{NAME}\n' 2>/dev/null | head -n1 ;;
  esac
}

pkg_has_cve_fix() {
  local p="$1" cve="$2"
  case "$PKG" in
    apt) local c; for c in /usr/share/doc/"$p"/changelog.Debian.gz /usr/share/doc/"$p"/changelog.gz; do
           [ -r "$c" ] && zgrep -qwF "$cve" "$c" && return 0
         done; return 1 ;;
    dnf|yum) rpm -q --changelog "$p" 2>/dev/null | grep -wF "$cve" >/dev/null ;;
    *) return 1 ;;
  esac
}

# Ubuntu backports keep the upstream version. Use only published fixed package versions.
ubuntu_fixed_version() {   # ubuntu_fixed_version <phpX.Y> <CVE>
  local cn; cn="$(sed -n 's/^VERSION_CODENAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
  if [ "$2" = CVE-2026-129289 ]; then
    # https://ubuntu.com/security/CVE-2026-129289
    case "$cn/$1" in
      bionic/php7.2) echo 7.2.24-0ubuntu0.18.04.17+esm15 ;;
      xenial/php7.0) echo 7.0.33-0ubuntu0.16.04.16+esm23 ;;
    esac
    return
  fi
  case "$2" in CVE-2026-109618|CVE-2026-109619) ;; *) return ;; esac
  # USN-8948 covers CVE-2026-109618 and CVE-2026-109619.
  case "$cn/$1" in
    stonking/php8.5) echo 8.5.9-0ubuntu2.1 ;;
    resolute/php8.5) echo 8.5.4-0ubuntu1.5 ;;
    noble/php8.3)    echo 8.3.6-0ubuntu0.24.04.13 ;;
    jammy/php8.1)    echo 8.1.2-1ubuntu2.28 ;;
    focal/php7.4)    echo 7.4.3-4ubuntu2.29+esm5 ;;
    bionic/php7.2)   echo 7.2.24-0ubuntu0.18.04.17+esm14 ;;
    xenial/php7.0)   echo 7.0.33-0ubuntu0.16.04.16+esm22 ;;
  esac
}
pkg_ubuntu_fixed() {   # pkg_ubuntu_fixed <package> <CVE>
  local p="$1" br iv fx
  [ "$PKG" = apt ] || return 1
  br="$(grep -oE '^php[0-9]+\.[0-9]+' <<< "${p#libapache2-mod-}")"; [ -z "$br" ] && return 1
  iv="$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null)"
  [[ "$iv" =~ -[0-9]+ubuntu ]] || return 1                  # Surý / other builds use upstream versions
  fx="$(ubuntu_fixed_version "$br" "$2")"; [ -z "$fx" ] && return 1
  dpkg --compare-versions "$iv" ge "$fx"
}

pkg_covers_all_cves() {
  local cve
  for cve in CVE-2026-109618 CVE-2026-109619 CVE-2026-129289 CVE-2026-151113; do
    pkg_ubuntu_fixed "$1" "$cve" || pkg_has_cve_fix "$1" "$cve" || return 1
  done
}

host_modphp_status() {   # host_modphp_status <package> -> "<version> <status> <how>"
  local p="$1" v s
  v="$(dpkg-query -W -f='${Version}' "$p" 2>/dev/null)" || { echo "? unknown no-version"; return; }
  v="${v#*:}"
  is_ver "$v" || { echo "? unknown no-version"; return; }
  s="$(judge "$v")"
  if [ "$s" != patched ] && pkg_covers_all_cves "$p"; then
    echo "$v patched backports:$p"; return
  fi
  echo "$v $s $p"
}

host_bin_status() {   # host_bin_status <bin> -> "<version> <status> <how>"
  local b="$1" v p s
  v="$(bin_version "$b")"; [ -z "$v" ] && { echo "? unknown no-version"; return; }
  p="$(bin_pkg "$b")"
  s="$(judge "$v")"
  if [ "$s" != patched ] && [ -n "$p" ] && pkg_covers_all_cves "$p"; then
    echo "$v patched backports:$p"; return
  fi
  echo "$v $s ${p:-unpackaged}"
}

RESTARTED=""
restarted_add() { [[ " $RESTARTED " == *" $1 "* ]] || RESTARTED+="${RESTARTED:+ }$1"; }
host_restart_php_services() {
  local u failed=0
  for u in $(systemctl list-units --type=service --state=active --no-legend --plain 2>/dev/null \
             | awk '{print $1}' | grep -E '^(php[0-9.]*-fpm|php[0-9]+-php-fpm|plesk-php[0-9]*-fpm|ea-php[0-9]*-php-fpm)\.service$'); do
    log "host: restarting $u"
    if systemctl restart "$u"; then restarted_add "${u%.service}"; else flag "HOST  FAILED to restart $u"; failed=1; fi
  done
  if host_php_pkgs | grep -qE '^(libapache2-mod-php|php$|mod_php)'; then
    for u in apache2 httpd; do
      systemctl is-active --quiet "$u" 2>/dev/null || continue
      log "host: restarting $u (mod_php)"
      if systemctl restart "$u"; then restarted_add "$u"; else flag "HOST  FAILED to restart $u"; failed=1; fi
    done
  fi
  return "$failed"
}

host_upgrade() {
  local pkgs; pkgs="$(host_php_pkgs | tr '\n' ' ')"
  [ -z "${pkgs// }" ] && return 0
  log "host: upgrading PHP packages with $PKG: $pkgs"
  case "$PKG" in
    apt) apt-get -q -o DPkg::Lock::Timeout=600 update >/dev/null || log "host: WARNING apt-get update reported errors"
         # shellcheck disable=SC2086
         apt-get -y -q -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold install --only-upgrade $pkgs ;;
    dnf|yum) # shellcheck disable=SC2086
         "$PKG" -y -q upgrade $pkgs ;;
    *) log "host: no supported package manager"; return 1 ;;
  esac || { log "host: package upgrade FAILED"; return 1; }
}

REPO_ADDED=""
HELD=""
host_sury_repo_present() {
  apt-cache policy | grep -Eq 'https?://(packages|deb)\.sury\.org/php/?[[:space:]]'
}

host_sury_source_conflict() {
  grep -Erqs --include='*.list' --include='*.sources' \
    'https?://(packages|deb)\.sury\.org/php(/|[[:space:]]|$)' /etc/apt
}

host_sury_source_available() { [ ! -e "$1" ] && [ ! -L "$1" ]; }

host_write_sury_source() {   # never overwrite an existing administrator-owned source
  ( set -o noclobber
    cat > "$1" <<EOF
Types: deb
URIs: https://packages.sury.org/php/
Suites: $2
Components: main
Signed-By: /usr/share/keyrings/debsuryorg-archive-keyring.gpg
EOF
  )
}

host_install_sury_keyring() {
  local key_deb
  key_deb="$(mktemp)" || { log "host: could not create keyring download file"; return 1; }
  if ! curl --fail --silent --show-error --location \
      -o "$key_deb" https://packages.sury.org/debsuryorg-archive-keyring.deb; then
    rm -f "$key_deb"; log "host: Surý keyring download FAILED"; return 1
  fi
  if ! dpkg -i "$key_deb"; then
    rm -f "$key_deb"; log "host: Surý keyring installation FAILED"; return 1
  fi
  rm -f "$key_deb"
  [ -r "$1" ] || { log "host: Surý keyring is missing after installation"; return 1; }
}

host_add_repo() {
  local os codename source_file=/etc/apt/sources.list.d/php-sury-php2shell.sources
  os="$(sed -n 's/^ID=//p' /etc/os-release 2>/dev/null | tr -d '"')"
  codename="$(sed -n 's/^VERSION_CODENAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
  if [ "$PKG" != apt ] || [ "$os" != ubuntu ]; then
    log "host: Surý fallback only supports Ubuntu with apt (got '${os:-?}'/$PKG)"; return 1
  fi
  case "$codename" in
    jammy|noble|resolute) ;;
    *) log "host: Surý fallback does not support Ubuntu '${codename:-unknown}'"; return 1 ;;
  esac
  apt-get -q -o DPkg::Lock::Timeout=600 update >/dev/null \
    || { log "host: apt-get update failed; cannot check Surý repository"; return 1; }
  if host_sury_repo_present; then
    log "host: Surý PHP repository is already enabled"
    return 0
  fi
  if host_sury_source_conflict; then
    log "host: a Surý PHP source already exists but is not active; inspect it manually"; return 1
  fi
  host_sury_source_available "$source_file" \
    || { log "host: $source_file already exists; refusing to overwrite it"; return 1; }
  apt-get -y -q -o DPkg::Lock::Timeout=600 install ca-certificates curl \
    || { log "host: could not install ca-certificates and curl"; return 1; }
  host_install_sury_keyring /usr/share/keyrings/debsuryorg-archive-keyring.gpg || return 1

  # Generic packages follow the repository's newest branch. php-common stays free for upgrades.
  HELD="$(dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' 'php*' 'libapache2-mod-php*' 2>/dev/null \
          | awk '$1 ~ /^ii/ {print $2}' \
          | grep -vE '^(php[0-9]+\.[0-9]+(-.+)?|libapache2-mod-php[0-9]+\.[0-9]+|php-common)$' | tr '\n' ' ')"
  if [ -n "${HELD// }" ]; then
    # shellcheck disable=SC2086
    apt-mark hold $HELD >/dev/null || { log "host: could not hold generic PHP packages"; return 1; }
    log "host: held generic packages: $HELD"
  fi
  host_write_sury_source "$source_file" "$codename" \
    || { log "host: could not create $source_file without overwriting an existing file"; return 1; }
  REPO_ADDED="packages.sury.org/php"
  log "host: added $REPO_ADDED in $source_file"
  apt-get -q -o DPkg::Lock::Timeout=600 update >/dev/null \
    || { log "host: apt-get update failed after adding $REPO_ADDED"; return 1; }
  host_sury_repo_present || { log "host: $REPO_ADDED is not active after apt-get update"; return 1; }
}

host_any_vulnerable() {   # host_any_vulnerable <bins> -> 0 if any binary or mod_php package is vulnerable
  local b line
  for b in $1; do line="$(host_bin_status "$b")"; [ "$(cut -d' ' -f2 <<< "$line")" = vulnerable ] && return 0; done
  for b in $(host_modphp_pkgs); do line="$(host_modphp_status "$b")"; [ "$(cut -d' ' -f2 <<< "$line")" = vulnerable ] && return 0; done
  return 1
}

host_report_pkg_changes() {   # host_report_pkg_changes <before snapshot of host_pkg_versions>
  local p v0 v1 n=0 names="" pairs=""
  while read -r p v1; do
    [ -z "$p" ] && continue
    v0="$(awk -v p="$p" '$1==p {print $2}' <<< "$1")"
    [ "$v0" = "$v1" ] && continue
    n=$((n + 1)); names+="$p "
    [[ "$pairs" == *"${v0:-new} -> $v1"* ]] || pairs+="${pairs:+, }${v0:-new} -> $v1"
  done <<< "$(host_pkg_versions)"
  if [ "$n" = 0 ]; then add "HOST  no package changes${REPO_ADDED:+ (even with $REPO_ADDED)}"
  else add "HOST  upgraded $n packages${REPO_ADDED:+ via $REPO_ADDED} ($pairs): $names"; fi
}

host_mitigate_dirs() {
  local d n=0 failed=0
  for d in "$@"; do
    [ -d "$d" ] || continue
    if printf '; php2shell stop-gap %s - remove after patching\n%s\n' "$RUN_ID" "$INI_LINE" > "$d/$INI_NAME"; then
      n=$((n + 1))
    else
      log "host: could not write $d/$INI_NAME"
      failed=1
    fi
  done
  log "host: wrote $INI_NAME into $n conf.d directories"
  [ "$n" -gt 0 ] || { log "host: no matching PHP conf.d directories"; failed=1; }
  return "$failed"
}

host_mitigate() {
  local failed=0
  host_mitigate_dirs /etc/php/*/*/conf.d /etc/php.d /opt/plesk/php/*/etc/php.d /usr/local/etc/php/conf.d \
    /opt/remi/*/root/etc/php.d /opt/cpanel/ea-php*/root/etc/php.d || failed=1
  host_restart_php_services || failed=1
  return "$failed"
}

do_host() {
  local bins modules b line v s how pkgs_before
  declare -A before=()
  bins="$(host_php_bins)"
  modules="$(host_modphp_pkgs)"
  if [ -z "$bins" ] && [ -z "$modules" ]; then log "host: no PHP installed on the VM"; add "HOST  no PHP"; return; fi
  log "host: PHP binaries: $(echo "$bins" | tr '\n' ' ')"
  for b in $bins; do
    line="$(host_bin_status "$b")"; before["$b"]="${line%% *}"
    log "host: before  $b $line"
  done
  for b in $modules; do
    line="$(host_modphp_status "$b")"; before["$b"]="${line%% *}"
    log "host: before  $b $line"
  done
  pkgs_before="$(host_pkg_versions)"

  if [ "$MODE" = apply ]; then
    if [ "$HOST_REPO" = always ]; then
      host_add_repo || flag "HOST  FAILED to enable the Surý PHP repository - see log"
    fi
    host_upgrade || flag "HOST  PHP package upgrade FAILED - see log"
    if [ "$HOST_REPO" = auto ] && host_any_vulnerable "$bins"; then
      log "host: still vulnerable after the configured-repository upgrade - trying packages.sury.org/php"
      if host_add_repo; then
        host_upgrade || flag "HOST  PHP package upgrade FAILED - see log"
      else
        flag "HOST  FAILED to enable the Surý PHP repository - see log"
      fi
    fi
    # restart only when a PHP package actually changed: re-runs (fleet, retries) don't interrupt sites
    if [ "$(host_pkg_versions)" != "$pkgs_before" ]; then
      host_restart_php_services
    else
      log "host: no PHP package changed - services not restarted"
    fi
    host_report_pkg_changes "$pkgs_before"
    [ -n "$REPO_ADDED" ] && add "HOST  NOTE $REPO_ADDED is now in this VM's apt sources${HELD:+; held: $HELD}"
    [ -n "$HELD" ] && [ -z "$REPO_ADDED" ] && add "HOST  NOTE generic PHP packages held: $HELD"
  fi
  if [ "$MODE" = mitigate ]; then
    if host_mitigate; then add "HOST  php2shell stop-gap written; verify effective PHP settings"
    else flag "HOST  php2shell stop-gap FAILED - see log"; fi
  fi

  local still=0
  for b in $bins; do
    line="$(host_bin_status "$b")"; read -r v s how <<< "$line"
    log "host: now     $b $line"
    [ "${before[$b]}" != "$v" ] && v="${before[$b]} -> $v"
    case "$s" in
      patched) add "HOST  $b $v PATCHED ($how)" ;;
      unknown) add "HOST  $b $v UNKNOWN (set FIXED_VERSIONS to judge)"; [ "$MODE" = apply ] && still=1 ;;
      eol)     flag "HOST  $b $v EOL BRANCH - no upstream fix and no distro backport found: upgrade to PHP >= 8.2 or isolate"; still=1 ;;
      *)       flag "HOST  $b $v VULNERABLE ($how)"; still=1 ;;
    esac
  done
  for b in $modules; do
    line="$(host_modphp_status "$b")"; read -r v s how <<< "$line"
    log "host: now     $b $line"
    [ "${before[$b]}" != "$v" ] && v="${before[$b]} -> $v"
    case "$s" in
      patched) add "HOST  $b $v PATCHED ($how)" ;;
      unknown) flag "HOST  $b $v UNKNOWN - cannot verify mod_php package"; still=1 ;;
      eol) flag "HOST  $b $v EOL BRANCH - no upstream fix and no distro backport found"; still=1 ;;
      *) flag "HOST  $b $v VULNERABLE ($how)"; still=1 ;;
    esac
  done
  if [ "$MODE" = apply ] && [ "$still" = 1 ] && [ "$MITIGATE" = 1 ]; then
    if host_mitigate; then add "HOST  php2shell stop-gap written; verify effective PHP settings"
    else flag "HOST  php2shell stop-gap FAILED - see log"; fi
  fi
  [ -n "$RESTARTED" ] && add "HOST  restarted: $RESTARTED"
  return 0
}

# ======================================================================
# CONTAINERS
# ======================================================================
cx() {   # docker exec that returns output ONLY on success (docker prints exec errors on stdout)
  local o; o="$(docker exec "$@" 2>/dev/null)" || return 1; printf '%s\n' "$o"
}
is_ver() { [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]; }
img_env() { docker image inspect "$1" -f '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null; }
img_env_get() { img_env "$1" | sed -n "s/^$2=//p" | head -n1; }
app_versions() { img_env "$1" | grep -E '^[A-Z0-9_]+_VERSION=' | grep -vE '^(PHP|GPG|PHPIZE)_' | sort; }
img_php_version() { local v; v="$(docker run --rm --entrypoint php "$1" -r 'echo PHP_VERSION;' 2>/dev/null)" && is_ver "$v" && echo "$v"; }
img_has() { docker run --rm --entrypoint sh "$1" -c "test -e '$2'" >/dev/null 2>&1; }
ctr_php_version() { local v; v="$(cx "$1" php -r 'echo PHP_VERSION;')" && is_ver "$v" && echo "$v"; }
label() { docker inspect "$1" -f "{{index .Config.Labels \"$2\"}}" 2>/dev/null; }

free_kb_ok() {
  local root free
  root="$(docker info -f '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)"
  free="$(df -k --output=avail "$root" 2>/dev/null | tail -n1 | tr -d ' ')"
  [ -n "$free" ] && [ "$free" -ge "$MIN_FREE_KB" ]
}

ctr_mitigate() {
  local c="$1" dir pid1 val
  dir="$(cx "$c" php --ini | sed -n 's/^Scan for additional .ini files in: //p' | cut -d: -f1)"
  if [ -z "$dir" ] || [ "$dir" = "(none)" ]; then log "$c: no conf.d scan dir, cannot mitigate"; return 1; fi
  docker exec -u 0 "$c" sh -c "printf '; php2shell stop-gap $RUN_ID - lost when the container is recreated\n$INI_LINE\n' > '$dir/$INI_NAME'" \
    || { log "$c: could not write $dir/$INI_NAME"; return 1; }
  # Every PHP worker must re-read php.ini (php.net advisory): a CLI check alone proves nothing.
  # Signals go through `docker kill` from the host, because slim images have no `kill` binary.
  pid1="$(cx "$c" cat /proc/1/comm)"
  case "$pid1" in
    php-fpm*) docker kill -s USR2 "$c" >/dev/null || { log "$c: php-fpm reload (USR2) FAILED"; return 1; } ;;
    apache2|httpd) docker kill -s USR1 "$c" >/dev/null || { log "$c: apache graceful reload (USR1) FAILED"; return 1; } ;;
    *) docker restart "$c" >/dev/null || { log "$c: restart FAILED"; return 1; } ;;
  esac
  sleep 3
  [ "$(docker inspect "$c" -f '{{.State.Running}}' 2>/dev/null)" = true ] || { log "$c: NOT RUNNING after reload"; return 1; }
  val="$(cx "$c" php -r 'echo var_export((bool)ini_get("session.upload_progress.enabled"), true);')"
  [ "$val" = false ] && { log "$c: upload_progress Off in php.ini and ${pid1:-container} reloaded"; return 0; }
  log "$c: WARNING upload_progress still reads '$val'"; return 1
}

site_code() {   # HTTP status of the given path on the published site ('' if none)
  local proj="$1" path="${2:-/}" ngx host port
  [ -z "$proj" ] && return 0
  for port in 443 80; do
    ngx="$(docker ps -q --filter "label=com.docker.compose.project=$proj" --filter "publish=$port" | head -n1)"
    [ -z "$ngx" ] && continue
    host="$(docker inspect "$ngx" -f '{{range .Config.Env}}{{println .}}{{end}}' | sed -n 's/^NGINX_HOST=//p' | head -n1)"
    if [ "$port" = 443 ]; then
      curl -sk -o /dev/null -w '%{http_code}' --max-time 20 ${host:+--resolve "$host:443:127.0.0.1"} "https://${host:-127.0.0.1}$path" || true
    else
      curl -s -o /dev/null -w '%{http_code}' --max-time 20 ${host:+-H "Host: $host"} "http://127.0.0.1$path" || true
    fi
    return 0
  done
}

web_ctr() {   # the container of this compose project that publishes 443/80 (nginx/apache front end)
  local proj="$1" port id
  for port in 443 80; do
    id="$(docker ps -q --filter "label=com.docker.compose.project=$proj" --filter "publish=$port" | head -n1)"
    [ -n "$id" ] && { echo "$id"; return 0; }
  done
  return 1
}
web_reload() {   # graceful reload so nginx re-resolves the recreated PHP container's (possibly new) IP
  local proj="$1" w
  w="$(web_ctr "$proj")" || return 0
  if cx "$w" nginx -t >/dev/null 2>&1; then
    cx "$w" nginx -s reload >/dev/null && log "$proj: reloaded nginx ($w) so it picks up the recreated container"
  else
    docker kill -s HUP "$w" >/dev/null 2>&1 && log "$proj: sent HUP to the web container ($w)"
  fi
  return 0
}
SITE_AFTER=""
site_settles() {   # site_settles <project> <path> <code before>
  local proj="$1" path="$2" before="$3" i code=""
  SITE_AFTER=""
  [[ "$before" =~ ^[1-4] ]] || return 0          # site wasn't answering before: nothing to compare
  for i in $(seq 1 "${SITE_TRIES:-18}"); do
    code="$(site_code "$proj" "$path")"
    if [ "$code" = "$before" ]; then SITE_AFTER="$code"; return 0; fi
    log "$proj: $path answered ${code:-nothing}, expected $before (try $i/${SITE_TRIES:-18}), waiting"
    [ "$i" = 6 ] && web_reload "$proj"           # still failing after ~30 s: reload the front end once more
    sleep "${SITE_SLEEP:-5}"
  done
  SITE_AFTER="$code"; return 1
}

backup_name() { echo "php2shell-backup/$(echo "${1%%@*}" | tr 'A-Z' 'a-z' | tr '/:' '__' | tr -cd 'a-z0-9_.-')"; }

CARGS=(); CPROJ=""; CSVC=""; CWD=""; CCONFIG=""
# BEGIN SHARED COMPOSE OPERATIONS
compose_context_args() {
  local strict="$1" f files=()
  CARGS=(-p "$CPROJ")
  if [ "$strict" = 1 ] || [ -n "$CWD" ]; then
    CARGS+=(--project-directory "$CWD")
  fi
  IFS=',' read -ra files <<< "$CCONFIG"
  for f in "${files[@]}"; do
    if [ "$strict" = 1 ]; then
      [ -f "$f" ] || return 1
    else
      [ -n "$f" ] || continue
    fi
    CARGS+=(-f "$f")
  done
  return 0
}

compose_recreate_service() {
  docker compose "${CARGS[@]}" up -d --no-deps --no-build --force-recreate --pull never "$CSVC"
}
# END SHARED COMPOSE OPERATIONS

compose_set() {   # restore a saved Compose context without reading a container
  compose_context_args 0
}
compose_info() {   # compose_info <container> -> sets CARGS/CPROJ/CSVC (read BEFORE recreating), 1 if not compose
  local c="$1"
  CPROJ="$(label "$c" com.docker.compose.project)"; CSVC="$(label "$c" com.docker.compose.service)"
  CWD="$(label "$c" com.docker.compose.project.working_dir)"; CCONFIG="$(label "$c" com.docker.compose.project.config_files)"
  { [ -z "$CPROJ" ] || [ -z "$CSVC" ]; } && return 1
  compose_set
}
compose_up() {   # recreate CSVC from the locally tagged image, never pulling or building
  compose_recreate_service >&2
}

wait_service() {   # wait_service <project> <service> <expected php version> <expected image ID>
  local proj="$1" svc="$2" want="$3" image="$4" i id st="" v="" actual=""
  for i in $(seq 1 "${WAIT_TRIES:-36}"); do
    sleep "${WAIT_SLEEP:-5}"
    id="$(docker ps -q --filter "label=com.docker.compose.project=$proj" --filter "label=com.docker.compose.service=$svc" | head -n1)"
    [ -z "$id" ] && continue
    st="$(docker inspect "$id" -f '{{.State.Status}}/{{.State.Restarting}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}')"
    case "$st" in
      running/false/healthy|running/false/none)
        v="$(ctr_php_version "$id")"
        actual="$(docker inspect "$id" -f '{{.Image}}' 2>/dev/null)"
        [ "$actual" = "$image" ] && [ "$(upstream "$v")" = "$(upstream "$want")" ] && return 0 ;;
    esac
  done
  log "$proj/$svc: not healthy on image $image and PHP $want after $(( ${WAIT_TRIES:-36} * ${WAIT_SLEEP:-5} ))s (state '$st', image '${actual:-?}', php '${v:-?}')"
  return 1
}

build_patched() {   # build_patched <image ref> <old image id> <backup tag of old> -> echoes new image id
  local ref="$1" old="$2" tag="$3" pv b fx osr id codename vid variant base basev tmp files=() f
  : > "$WHY_FILE"
  bfail() { log "$ref: $*"; echo "$*" > "$WHY_FILE"; }
  pv="$(img_env_get "$old" PHP_VERSION)"
  if [ -z "$pv" ] || ! img_has "$old" /usr/local/bin/php; then
    bfail "not built on the official php image (no PHP_VERSION / /usr/local/bin/php) - cannot rebuild"; return 1
  fi
  b="$(branch "$pv")"; fx="$(fixed_for "$pv")"
  [ -z "$fx" ] && { bfail "PHP $b is end of life - no patched build exists"; return 1; }
  osr="$(docker run --rm --entrypoint cat "$old" /etc/os-release 2>/dev/null)"
  id="$(sed -n 's/^ID=//p' <<< "$osr" | tr -d '"')"
  codename="$(sed -n 's/^VERSION_CODENAME=//p' <<< "$osr" | tr -d '"')"
  vid="$(sed -n 's/^VERSION_ID=//p' <<< "$osr" | tr -d '"')"
  if img_has "$old" /usr/local/sbin/php-fpm; then variant=fpm
  elif img_has "$old" /usr/lib/apache2/modules/libphp.so; then variant=apache
  else variant=cli; fi
  case "$id" in
    debian) [ -z "$codename" ] && { bfail "unknown Debian release"; return 1; }; base="php:$b-$variant-$codename" ;;
    alpine) base="php:$b-$variant-alpine${vid%.*}" ;;
    *) bfail "unsupported base distro '$id'"; return 1 ;;
  esac
  log "$ref: rebuilding PHP $pv -> patched $b from $base (app layer untouched)"
  docker pull -q "$base" >/dev/null || { bfail "cannot pull $base (patched base not published for this distro?)"; return 1; }
  basev="$(img_env_get "$base" PHP_VERSION)"
  ver_ge "$basev" "$fx" || { bfail "$base still ships PHP $basev (< $fx) - patched base not published yet"; return 1; }
  for f in /usr/local/bin/php /usr/local/sbin/php-fpm /usr/local/bin/php-cgi /usr/local/bin/phpdbg /usr/lib/apache2/modules/libphp.so; do
    img_has "$old" "$f" && img_has "$base" "$f" && files+=("$f")
  done
  tmp="$(mktemp -d)"
  {
    echo "FROM $base AS patched"
    echo "FROM $tag"
    for f in "${files[@]}"; do echo "COPY --from=patched $f $f"; done
    echo "ENV PHP_VERSION=$basev"
    echo "LABEL php2shell.patched-php=\"$basev\" php2shell.original-image=\"$old\""
  } > "$tmp/Dockerfile"
  local new
  new="$(docker build -q "$tmp" 2>&1 | tail -n1)"; rm -rf "$tmp"
  [[ "$new" == sha256:* ]] || { bfail "build failed: $new"; return 1; }
  # verify: patched version, identical extension list, SAPI starts
  [ "$(img_php_version "$new")" = "$basev" ] || { bfail "rebuilt image does not report PHP $basev"; return 1; }
  if ! diff <(docker run --rm --entrypoint php "$old" -m 2>&1 | sort) <(docker run --rm --entrypoint php "$new" -m 2>&1 | sort) >/dev/null; then
    bfail "extension list differs after the swap - not using the rebuild"; return 1
  fi
  if [ "$variant" = fpm ] && ! docker run --rm --entrypoint php-fpm "$new" -t >/dev/null 2>&1; then
    bfail "php-fpm -t fails on the rebuild - not using it"; return 1
  fi
  echo "$new"
}

patch_image_group() {   # patch_image_group <ref> <old id> <containers...>
  local ref="$1" old="$2"; shift 2
  local ctrs=("$@") pre="" new="" nv why="" c bk
  local want oldv before after settings i18n probe is_espo=0 failed i j rollback_failed
  local projects=() services=() workdirs=() configs=() baselines=() settings_codes=() i18n_codes=() probe_codes=()
  if [[ "$ref" == *@sha256:* ]]; then
    for c in "${ctrs[@]}"; do
      flag "CTR   $c ($ref) MANUAL: digest-pinned image requires a Compose image-reference update"
    done
    return 1
  fi
  app_versions "$old" | grep -q '^ESPOCRM_VERSION=' && is_espo=1
  for c in "${ctrs[@]}"; do
    if ! compose_info "$c"; then
      flag "CTR   $c ($ref) MANUAL: not a compose container - update it with your usual docker run"
      return 1
    fi
    if cx "$c" sh -c "grep -qE \"'maintenanceMode' => true\" data/config.php 2>/dev/null"; then
      flag "CTR   $c SKIPPED: EspoCRM maintenance mode is on (upgrade in progress?)"; return 1
    fi
    before="$(site_code "$CPROJ")"
    settings=""; i18n=""; probe=""
    if [ "$is_espo" = 1 ]; then
      settings="$(site_code "$CPROJ" /api/v1/Settings)"
      i18n="$(site_code "$CPROJ" /api/v1/I18n)"
      if [ "$settings" != 200 ] || [ "$i18n" != 200 ]; then
        flag "CTR   $c SKIPPED: EspoCRM API baseline failed (Settings ${settings:-none}, I18n ${i18n:-none})"; return 1
      fi
    fi
    if [ -n "$SITE_PROBE_PATH" ]; then
      probe="$(site_code "$CPROJ" "$SITE_PROBE_PATH")"
      if ! [[ "$probe" =~ ^[1-4][0-9][0-9]$ ]]; then
        flag "CTR   $c SKIPPED: $SITE_PROBE_PATH baseline failed (${probe:-none})"; return 1
      fi
    fi
    if ! [[ "$before" =~ ^[1-4][0-9][0-9]$ ]]; then
      flag "CTR   $c SKIPPED: site baseline unavailable (${before:-none})"; return 1
    fi
    projects+=("$CPROJ"); services+=("$CSVC"); workdirs+=("$CWD"); configs+=("$CCONFIG")
    baselines+=("$before"); settings_codes+=("$settings"); i18n_codes+=("$i18n"); probe_codes+=("$probe")
  done
  if ! free_kb_ok; then flag "CTR   $ref: less than 3 GB free for Docker - not pulling/building"; return 1; fi
  bk="$(backup_name "$ref"):orig-$RUN_ID"
  docker tag "$old" "$bk" || { flag "CTR   $ref: could not tag a backup of the original image"; return 1; }
  log "$ref: original image kept as $bk"

  # 1) same tag, re-pulled
  if [[ "$ref" != *@sha256:* ]]; then
    pre="$(docker image inspect "$ref" -f '{{.Id}}' 2>/dev/null)"
    if docker pull -q "$ref" >/dev/null 2>&1; then
      new="$(docker image inspect "$ref" -f '{{.Id}}' 2>/dev/null)"
      if [ -n "$new" ] && [ "$new" != "$old" ]; then
        nv="$(img_php_version "$new")"
        if [ "$(branch "$nv")" != "$(branch "$(img_php_version "$old")")" ]; then
          why="pulled $ref moved to PHP branch $(branch "$nv") (app may not support it)"
        elif [ "$(judge "$nv")" != patched ]; then why="pulled $ref still has PHP $nv"
        elif [ "$(app_versions "$old")" != "$(app_versions "$new")" ]; then
          why="pulled $ref would also change $(diff <(app_versions "$old") <(app_versions "$new") | sed -n 's/^> //p' | tr '\n' ' ')"
        fi
        if [ -n "$why" ]; then
          log "$ref: not using the re-pulled image: $why"
          [ -n "$pre" ] && docker tag "$pre" "$ref"   # put the tag back so nothing upgrades by accident
          new=""
        else
          log "$ref: re-pulled image has patched PHP $nv and the same app version"
        fi
      else
        why="no newer image published for $ref"; new=""
        log "$ref: $why"
      fi
    else
      why="pull of $ref failed"; log "$ref: $why"; new=""
    fi
  else
    why="pinned by digest"
  fi

  # 2) local rebuild
  if [ -z "$new" ] && [ "$REBUILD" = 1 ]; then
    new="$(build_patched "$ref" "$old" "$bk")" || new=""
    [ -z "$new" ] && [ -s "$WHY_FILE" ] && why="$(cat "$WHY_FILE")"
  fi
  if [ -z "$new" ]; then
    for c in "${ctrs[@]}"; do
      if [[ "$why" == *"not published yet"* ]]; then
        flag "CTR   $c ($ref) WAITING: $why - re-run later"
      else
        flag "CTR   $c ($ref) STILL VULNERABLE: ${why:-no patched image} - see log"
      fi
    done
    return 1
  fi
  docker tag "$new" "$ref" || { flag "CTR   $ref: could not tag patched image"; return 1; }

  # 3) recreate each container on the patched image, verify, roll back on failure
  want="$(img_php_version "$new")"
  oldv="$(img_php_version "$old")"
  for ((i=0; i<${#ctrs[@]}; i++)); do
    c="${ctrs[$i]}"; CPROJ="${projects[$i]}"; CSVC="${services[$i]}"; CWD="${workdirs[$i]}"; CCONFIG="${configs[$i]}"
    before="${baselines[$i]}"; settings="${settings_codes[$i]}"; i18n="${i18n_codes[$i]}"; probe="${probe_codes[$i]}"
    compose_set
    log "$c: recreating $CPROJ/$CSVC on PHP $want (site answered ${before:-n/a} before)"
    if compose_up && wait_service "$CPROJ" "$CSVC" "$want" "$new"; then
      web_reload "$CPROJ"
      failed=0
      site_settles "$CPROJ" / "$before" || failed=1
      after="$SITE_AFTER"
      [ -z "$settings" ] || site_settles "$CPROJ" /api/v1/Settings "$settings" || failed=1
      [ -z "$i18n" ] || site_settles "$CPROJ" /api/v1/I18n "$i18n" || failed=1
      [ -z "$probe" ] || site_settles "$CPROJ" "$SITE_PROBE_PATH" "$probe" || failed=1
      if [ "$failed" = 0 ]; then
        log "$c: OK on PHP $(upstream "$want") (site ${before:-n/a} -> ${after:-n/a})"
        continue
      fi
    fi
    # one service failed: put the WHOLE group back on the original image (no mixed versions)
    log "$c: FAILED - rolling back recreated services to the original image"
    if ! docker tag "$old" "$ref"; then
      flag "CTR   ${ctrs[*]} ($ref) FAILED on $c; rollback image tag failed - manual recovery required"
      return 1
    fi
    rollback_failed=0
    for ((j=0; j<=i; j++)); do
      CPROJ="${projects[$j]}"; CSVC="${services[$j]}"; CWD="${workdirs[$j]}"; CCONFIG="${configs[$j]}"
      compose_set
      if ! compose_up || ! wait_service "$CPROJ" "$CSVC" "$oldv" "$old"; then
        log "${ctrs[$j]}: rollback recreation or version verification failed"
        rollback_failed=1; continue
      fi
      web_reload "$CPROJ"
      site_settles "$CPROJ" / "${baselines[$j]}" || rollback_failed=1
      [ -z "${settings_codes[$j]}" ] || site_settles "$CPROJ" /api/v1/Settings "${settings_codes[$j]}" || rollback_failed=1
      [ -z "${i18n_codes[$j]}" ] || site_settles "$CPROJ" /api/v1/I18n "${i18n_codes[$j]}" || rollback_failed=1
      [ -z "${probe_codes[$j]}" ] || site_settles "$CPROJ" "$SITE_PROBE_PATH" "${probe_codes[$j]}" || rollback_failed=1
    done
    if [ "$rollback_failed" = 1 ]; then
      flag "CTR   ${ctrs[*]} ($ref) FAILED on $c; rollback NOT VERIFIED - manual recovery required"
    else
      flag "CTR   ${ctrs[*]} ($ref) FAILED on $c; original services restored and verified"
    fi
    return 1
  done
  for c in "${ctrs[@]}"; do add "CTR   $c ($ref) $(upstream "$want") PATCHED"; done
  return 0
}

do_containers() {
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    log "containers: Docker not installed or not running"; add "CTR   no Docker"; return
  fi
  declare -A GROUP_CTRS=() GROUP_OLD=()
  local id name ref img v s
  while read -r id name; do
    [ -z "$id" ] && continue
    [[ ",$SKIP_CONTAINERS," == *",$name,"* ]] && { add "CTR   $name skipped (SKIP_CONTAINERS)"; continue; }
    v="$(ctr_php_version "$id")"
    [ -z "$v" ] && continue
    ref="$(docker inspect "$id" -f '{{.Config.Image}}')"; img="$(docker inspect "$id" -f '{{.Image}}')"
    s="$(judge "$v")"
    log "containers: $name image=$ref php=$v status=$s"
    case "$s" in
      patched) add "CTR   $name ($ref) $v PATCHED" ;;
      *) GROUP_CTRS["$ref|$img"]+="$name "; GROUP_OLD["$ref|$img"]="$img" ;;
    esac
    if [ "$s" = unknown ]; then add "CTR   $name ($ref) $v UNKNOWN (set FIXED_VERSIONS to judge)"; fi
    if [ "$s" = eol ]; then flag "CTR   $name ($ref) $v EOL BRANCH - no fix will be published: move to PHP >= 8.2 or isolate"; fi
  done < <(docker ps --format '{{.ID}} {{.Names}}')

  local key c ok
  for key in "${!GROUP_CTRS[@]}"; do
    ref="${key%|*}"
    read -ra names <<< "${GROUP_CTRS[$key]}"
    v="$(ctr_php_version "${names[0]}")"; s="$(judge "$v")"
    ok=0
    if [ "$MODE" = apply ] && [ "$s" = vulnerable ]; then
      patch_image_group "$ref" "${GROUP_OLD[$key]}" "${names[@]}" && ok=1
    elif [ "$s" = vulnerable ]; then
      for c in "${names[@]}"; do flag "CTR   $c ($ref) $v VULNERABLE"; done
    fi
    if [ "$ok" = 0 ] && { [ "$MODE" = mitigate ] || { [ "$MODE" = apply ] && [ "$MITIGATE" = 1 ]; }; }; then
      for c in "${names[@]}"; do
        # after a partial rollback the original container name may now be a new container; re-resolve
        docker inspect "$c" >/dev/null 2>&1 || continue
        [ "$(judge "$(ctr_php_version "$c")")" = patched ] && continue
        if ctr_mitigate "$c"; then add "CTR   $c php2shell-only stop-gap applied: $INI_LINE (lost on recreate)"
        else flag "CTR   $c stop-gap FAILED - see log"; fi
      done
    fi
  done
}

# ======================================================================
log "start mode=$MODE fixed='${FIXED_VERSIONS:-<not set>}' rebuild=$REBUILD mitigate=$MITIGATE host_repo=$HOST_REPO host=$(hostname)"
log "coverage: CVE-2026-151113, CVE-2026-129289 and php2shell (CVE-2026-109618 / CVE-2026-109619); version checks apply to all PHP SAPIs"
[ "$MODE" = apply ] && [ -z "$FIXED_VERSIONS" ] && log "FIXED_VERSIONS not set: only host packages will be upgraded; containers are reported"
if [ "$SKIP_HOST" = 1 ]; then add "HOST  skipped (SKIP_HOST=1)"; else do_host; fi
do_containers

echo
echo "=== php2shell SUMMARY host=$(hostname) mode=$MODE fixed='${FIXED_VERSIONS:-not set}' $(date -u +%FT%TZ) ==="
printf '%s\n' "${SUMMARY[@]}"
if [ "$NEED_ACTION" = 1 ]; then echo "RESULT: ACTION NEEDED"; exit 1; fi
if [ "$NO_VERDICT" = 1 ]; then echo "RESULT: NO VERDICT - PHP found, set FIXED_VERSIONS from the PHP advisory to judge it"; exit 0; fi
echo "RESULT: OK"
exit 0
