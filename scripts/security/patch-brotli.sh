#!/usr/bin/env bash
[ -z "${BASH_VERSION:-}" ] && exec /bin/bash "$0" "$@"

# CVE-2026-111497. Run with MODE=report before MODE=apply.
COMPONENT=brotli
PACKAGES=(libbrotli1 brotli)

# ===================== SETTINGS - edit before using Azure Run Command =====================
MODE="${MODE:-apply}"                    # apply | report | mitigate (inventory only)
SKIP_HOST="${SKIP_HOST:-0}"              # 1 = containers only
SKIP_CONTAINERS="${SKIP_CONTAINERS:-}"   # comma-separated container names
SITE_URL="${SITE_URL:-}"                 # optional site origin override, without a path
COMPOSE_PROJECT="${COMPOSE_PROJECT:-}"   # optional project filter for container apply
CHECK_ESPO_API="${CHECK_ESPO_API:-1}"    # 0 = skip EspoCRM API checks for non-EspoCRM sites
WAIT_TRIES="${WAIT_TRIES:-36}"           # service and site verification attempts
WAIT_SLEEP="${WAIT_SLEEP:-5}"            # seconds between verification attempts
LOG_FILE="${LOG_FILE:-/var/log/${COMPONENT}-patch.log}"
# ==========================================================================================

vendor_fixed_version() {
  case "$1/$2" in
    debian/bookworm) echo '1.0.9-2+deb12u1' ;;
    debian/trixie) echo '1.1.0-2+deb13u1' ;;
    ubuntu/stonking) echo '1.2.0-4ubuntu0.1' ;;
    ubuntu/resolute) echo '1.2.0-3ubuntu0.1' ;;
    ubuntu/noble) echo '1.1.0-2ubuntu0.1' ;;
    ubuntu/jammy) echo '1.0.9-2ubuntu0.1' ;;
    ubuntu/focal) echo '1.0.7-6ubuntu0.1+esm1' ;;
    ubuntu/bionic) echo '1.0.3-1ubuntu1.3+esm1' ;;
    ubuntu/xenial) echo '1.0.3-1ubuntu1~16.04.2+esm1' ;;
  esac
}

upstream_fixed() {
  local v="$1"
  if dpkg --compare-versions "$v" lt 1.0.3; then return 0; fi
  case "$v" in
    1.0.*) dpkg --compare-versions "$v" ge 1.0.10 ;;
    1.1.*) dpkg --compare-versions "$v" ge 1.1.1 ;;
    *) dpkg --compare-versions "$v" ge 1.2.1 ;;
  esac
}

upstream_affected() {
  case "$1" in
    1.0.*|1.1.*|1.2.*)
      dpkg --compare-versions "$1" ge 1.0.3 && ! upstream_fixed "$1" ;;
    *) return 1 ;;
  esac
}

# BEGIN SHARED PACKAGE PATCHER
# Shared implementation for the package-specific security patchers.

unverified_status() {
  if upstream_affected "$1"; then echo vulnerable; else echo unknown; fi
}

package_status() {
  local os="$1" codename="$2" version="${3#*:}" floor upstream base
  dpkg --validate-version "$version" >/dev/null 2>&1 || { echo unknown; return; }
  upstream="${version%%-*}"
  if upstream_fixed "$upstream"; then echo patched; return; fi
  floor="$(vendor_fixed_version "$os" "$codename")"
  [ -n "$floor" ] || { unverified_status "$upstream"; return; }
  base="${floor%%+deb*}"; base="${base%%~deb*}"
  case "$os/$codename" in
    debian/bookworm)
      case "$version" in *+deb12u*|*~deb12u*|"$base") ;; *) unverified_status "$upstream"; return ;; esac ;;
    debian/trixie)
      case "$version" in *+deb13u*|*~deb13u*|"$base") ;; *) unverified_status "$upstream"; return ;; esac ;;
    ubuntu/*)
      base="${floor%%ubuntu*}"
      case "$version" in *ubuntu*|"$base"|"$base"build[0-9]*) ;; *) unverified_status "$upstream"; return ;; esac ;;
    *) unverified_status "$upstream"; return ;;
  esac
  if dpkg --compare-versions "$version" lt "$floor"; then
    echo vulnerable
  elif [ "$upstream" = "${floor%%-*}" ]; then
    echo patched
  else
    unverified_status "$upstream"
  fi
}

run_target() {
  local target="$1"
  shift
  if [ "$target" = host ]; then "$@"; else docker exec "$target" "$@"; fi
}

target_os() {
  local text id codename
  text="$(run_target "$1" cat /etc/os-release)" || return 1
  id="$(sed -n 's/^ID=["'\'']\{0,1\}\([^"'\'']*\)["'\'']\{0,1\}$/\1/p' <<< "$text" | head -n1)"
  codename="$(sed -n 's/^VERSION_CODENAME=["'\'']\{0,1\}\([^"'\'']*\)["'\'']\{0,1\}$/\1/p' <<< "$text" | head -n1)"
  [ -n "$id" ] && [ -n "$codename" ] || return 1
  printf '%s %s\n' "$id" "$codename"
}

filter_packages() {
  local status name version base p
  while IFS='|' read -r status name version; do
    base="${name%%:*}"
    for p in "${PACKAGES[@]}"; do
      [ "$base" = "$p" ] || continue
      if [ "${status:1:1}" = i ] && [ "${status:2:1}" = ' ' ]; then
        printf '%s|%s\n' "$name" "$version"
      elif [[ "${status:0:1}" =~ ^[rup]$ && "${status:1:1}" =~ ^[nc]$ && "${status:2:1}" = ' ' ]]; then
        :
      else
        log "$name has incomplete or invalid dpkg status '$status'"
        return 1
      fi
    done
  done
  return 0
}

target_packages() {
  local all
  all="$(run_target "$1" dpkg-query -W -f='${db:Status-Abbrev}|${binary:Package}|${Version}\n')" || return 1
  filter_packages <<< "$all"
}

image_packages() {
  local all
  all="$(docker run --rm --network none --entrypoint dpkg-query "$1" \
    -W -f='${db:Status-Abbrev}|${binary:Package}|${Version}\n')" || return 1
  filter_packages <<< "$all"
}

binary_owner_ok() {
  local target="$1" path owner p
  if ! path="$(run_target "$target" sh -c 'command -v "$1"' sh "$COMPONENT" 2>/dev/null)"; then
    [ "$COMPONENT" != nginx ]
    return
  fi
  path="$(run_target "$target" readlink -f "$path")" || return 1
  owner="$(run_target "$target" dpkg-query -S "$path")" || return 1
  owner="${owner%%:*}"
  for p in "${PACKAGES[@]}"; do [ "$owner" = "$p" ] && return 0; done
  return 1
}

inspect_packages() {
  local os="$1" codename="$2" snapshot="$3" name version status
  PACKAGE_NAMES=()
  BAD_PACKAGES=0
  UNKNOWN_PACKAGES=0
  while IFS='|' read -r name version; do
    [ -n "$name" ] || continue
    [[ "$name" =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9-]+)?$ ]] || return 1
    PACKAGE_NAMES+=("$name")
    status="$(package_status "$os" "$codename" "$version")"
    log "$name $version $status"
    case "$status" in
      vulnerable) BAD_PACKAGES=1 ;;
      unknown) UNKNOWN_PACKAGES=1 ;;
    esac
  done <<< "$snapshot"
}

log() { echo "[$COMPONENT $(date -u +%H:%M:%S)] $*" >&2; }
add() { SUMMARY+=("$*"); }
flag() { NEED_ACTION=1; add "$*"; }

host_restart_services() {
  local units unit failed=0 nginx_restarted=0
  if ! command -v systemctl >/dev/null 2>&1; then
    log "systemctl unavailable; restart affected services manually"
    return 1
  fi
  units="$(systemctl list-units --type=service --state=active --no-legend --plain)" || return 1
  while read -r unit _; do
    case "$unit" in
      nginx.service)
        if ! nginx -t; then
          log "nginx configuration test failed; not restarting nginx"
          failed=1; continue
        fi
        ;;
      apache2.service|httpd.service|php*-fpm.service) ;;
      *) continue ;;
    esac
    if [ "$COMPONENT" = nginx ] && [ "$unit" != nginx.service ]; then continue; fi
    log "restarting $unit"
    if systemctl restart "$unit"; then
      [ "$unit" != nginx.service ] || nginx_restarted=1
    else
      failed=1
    fi
  done <<< "$units"
  if [ "$COMPONENT" = nginx ] && [ "$nginx_restarted" = 0 ]; then
    if ! command -v pgrep >/dev/null 2>&1; then
      log "cannot inspect running nginx processes"
      failed=1
    elif pgrep -x nginx >/dev/null; then
      log "nginx may be running outside systemd; verify it is restarted"
      failed=1
    elif [ "$?" -ne 1 ]; then
      log "cannot inspect running nginx processes"
      failed=1
    fi
  fi
  return "$failed"
}

host_check_running() {
  local maps pid pids path result pattern
  if [ "$COMPONENT" = nginx ]; then
    command -v pgrep >/dev/null 2>&1 || { flag "HOST  UNKNOWN: cannot inspect running nginx"; return; }
    if pids="$(pgrep -x nginx)"; then
      :
    else
      result=$?
      [ "$result" = 1 ] || flag "HOST  UNKNOWN: cannot inspect running nginx"
      return
    fi
    for pid in $pids; do
      path="$(readlink "/proc/$pid/exe" 2>/dev/null)" || {
        [ ! -e "/proc/$pid" ] || flag "HOST  UNKNOWN: cannot inspect nginx process $pid"
        continue
      }
      [[ "$path" != *' (deleted)' ]] || flag "HOST  ACTION: restart nginx process $pid using the old executable"
    done
    return
  fi
  [ -d /proc ] || { flag "HOST  UNKNOWN: cannot inspect running processes"; return; }
  case "$COMPONENT" in
    brotli) pattern='/libbrotli(dec|enc|common)\.so[^ ]* .*\(deleted\)' ;;
    openssl) pattern='/lib(ssl|crypto)\.so[^ ]* .*\(deleted\)' ;;
    *) return ;;
  esac
  for maps in /proc/[0-9]*/maps; do
    [ -e "$maps" ] || continue
    if grep -Eq "$pattern" "$maps" 2>/dev/null; then
      pid="${maps#/proc/}"; pid="${pid%/maps}"
      flag "HOST  ACTION: restart process $pid using an old $COMPONENT library"
    else
      result=$?
      if [ "$result" -gt 1 ] && [ -e "$maps" ]; then
        flag "HOST  UNKNOWN: cannot inspect $maps"
      fi
    fi
  done
}

do_host() {
  local os codename os_text snapshot before after original_names
  if ! os_text="$(target_os host)"; then
    flag "HOST  UNKNOWN: cannot determine distribution"; return
  fi
  read -r os codename <<< "$os_text"
  if ! snapshot="$(target_packages host)"; then
    flag "HOST  UNKNOWN: dpkg package inventory failed or is unsupported"; return
  fi
  inspect_packages "$os" "$codename" "$snapshot" || { flag "HOST  UNKNOWN: invalid package name"; return; }
  if [ "${#PACKAGE_NAMES[@]}" = 0 ]; then
    if command -v "$COMPONENT" >/dev/null 2>&1; then
      flag "HOST  UNKNOWN: $COMPONENT executable is not in the supported package inventory"
    else
      add "HOST  no supported $COMPONENT packages found"
    fi
    return
  fi
  if ! binary_owner_ok host; then
    flag "HOST  UNKNOWN: $COMPONENT executable is missing or not owned by a supported package"; return
  fi
  if [ "$UNKNOWN_PACKAGES" = 1 ]; then
    flag "HOST  UNKNOWN: verify unsupported versions or vendor backports manually"
    return
  fi
  if [ "$BAD_PACKAGES" = 0 ]; then
    add "HOST  packages PATCHED"
    host_check_running
    return
  fi
  if [ "$MODE" != apply ]; then flag "HOST  VULNERABLE"; return; fi
  command -v apt-get >/dev/null 2>&1 || { flag "HOST  MANUAL: apt-get unavailable"; return; }
  before="$snapshot"
  original_names="$(printf '%s\n' "${PACKAGE_NAMES[@]}" | sort)"
  if ! apt-get -q -o DPkg::Lock::Timeout=600 update ||
     ! apt-get -y -q -o DPkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confold \
       install --no-install-recommends --only-upgrade "${PACKAGE_NAMES[@]}"; then
    flag "HOST  FAILED: apt update or upgrade; inspect package state and affected services"; return
  fi
  after="$(target_packages host)" || { flag "HOST  FAILED: package verification"; return; }
  inspect_packages "$os" "$codename" "$after" || { flag "HOST  FAILED: invalid package name"; return; }
  if [ "$(printf '%s\n' "${PACKAGE_NAMES[@]}" | sort)" != "$original_names" ]; then
    flag "HOST  FAILED: installed package set changed unexpectedly"; return
  fi
  if [ "$before" != "$after" ]; then
    host_restart_services || flag "HOST  FAILED: one or more service restarts need attention"
  fi
  if [ "$BAD_PACKAGES" = 1 ] || [ "$UNKNOWN_PACKAGES" = 1 ] || ! binary_owner_ok host; then
    flag "HOST  FAILED: installed packages are not all verified fixed"
  else
    add "HOST  packages PATCHED"
  fi
  host_check_running
}

label() { docker inspect "$1" -f "{{index .Config.Labels \"$2\"}}"; }

normalize_image_reference() {
  local ref="$1" domain remote first last
  [[ -n "$ref" && "$ref" != *[[:space:]]* && "$ref" != *'|'* && "$ref" != *@* ]] || return 1
  if [[ "$ref" != */* ]]; then
    domain=docker.io
    remote="library/$ref"
  else
    first="${ref%%/*}"
    case "$first" in
      index.docker.io) domain=docker.io; remote="${ref#*/}" ;;
      localhost|*.*|*:*|*[A-Z]*) domain="$first"; remote="${ref#*/}" ;;
      *) domain=docker.io; remote="$ref" ;;
    esac
    if [ "$domain" = docker.io ] && [[ "$remote" != */* ]]; then
      remote="library/$remote"
    fi
  fi
  [ -n "$remote" ] || return 1
  last="${remote##*/}"
  [[ "$last" == *:* ]] || remote="$remote:latest"
  printf '%s/%s\n' "$domain" "$remote"
}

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

compose_info() {
  CPROJ="$(label "$1" com.docker.compose.project)" || return 1
  CSVC="$(label "$1" com.docker.compose.service)" || return 1
  CWD="$(label "$1" com.docker.compose.project.working_dir)" || return 1
  CCONFIG="$(label "$1" com.docker.compose.project.config_files)" || return 1
  [ -n "$CPROJ" ] && [ -n "$CSVC" ] && [ -n "$CWD" ] && [ -n "$CCONFIG" ] || return 1
  compose_set
}

compose_set() {
  compose_context_args 1
}

compose_image_matches() {
  local configured expected
  configured="$(docker compose "${CARGS[@]}" config --format json |
    python3 -c 'import json,sys; image=json.load(sys.stdin)["services"][sys.argv[1]].get("image"); print(image) if isinstance(image, str) and image else sys.exit(1)' "$CSVC")" || return 1
  configured="$(normalize_image_reference "$configured")" || return 1
  expected="$(normalize_image_reference "$1")" || return 1
  [ "$configured" = "$expected" ]
}

compose_current_hash() {
  local output service hash extra
  output="$(docker compose "${CARGS[@]}" config --hash "$CSVC")" || return 1
  read -r service hash extra <<< "$output"
  [ "$service" = "$CSVC" ] && [[ "$hash" =~ ^[0-9a-f]{64}$ ]] && [ -z "$extra" ] || return 1
  printf '%s\n' "$hash"
}

compose_config_matches() {
  local running
  CONFIG_HASH="$(compose_current_hash)" || return 1
  running="$(label "$1" com.docker.compose.config-hash)" || return 1
  [ "$CONFIG_HASH" = "$running" ]
}

compose_up() {
  compose_recreate_service
}

http_code() {
  local -a resolve=()
  [ -z "$PROBE_RESOLVE" ] || resolve=(--resolve "$PROBE_RESOLVE")
  curl -ksS --noproxy '*' --connect-timeout 3 --max-time 10 "${resolve[@]}" -o /dev/null -w '%{http_code}' "$PROBE_URL$1"
}

project_endpoints() {
  local project="$1" ids id
  ids="$(docker ps -q --filter "label=com.docker.compose.project=$project")" || return 1
  for id in $ids; do
    docker inspect "$id" -f '{{json .}}' | python3 -c '
import ipaddress, json, re, sys

container = json.load(sys.stdin)
ports = container.get("NetworkSettings", {}).get("Ports") or {}
if not any(key.endswith("/tcp") and value for key, value in ports.items()):
    sys.exit(0)
service = (container.get("Config", {}).get("Labels") or {}).get("com.docker.compose.service") or "-"
if service != "-" and not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", service):
    sys.exit("Invalid Compose service label on published container")
env = container.get("Config", {}).get("Env") or []
names = [item.split("=", 1)[1] for item in env if item.startswith("NGINX_HOST=")]
host = names[0] if names else ""
if host and not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.-]{0,252}", host):
    sys.exit("Invalid NGINX_HOST in published container; cannot discover a site safely")
for container_port, bindings in sorted(ports.items(), key=lambda item: (item[0] not in ("443/tcp", "80/tcp"), item[0])):
    if not container_port.endswith("/tcp") or not bindings:
        continue
    for binding in bindings:
        ip = ipaddress.ip_address(binding.get("HostIp") or "0.0.0.0")
        if ip.is_unspecified:
            ip = ipaddress.ip_address("127.0.0.1" if ip.version == 4 else "::1")
        port = binding.get("HostPort", "")
        if not port.isdecimal() or not 1 <= int(port) <= 65535:
            sys.exit("Invalid published Docker port")
        address = f"[{ip}]" if ip.version == 6 else str(ip)
        name = host or address
        resolve = f"{host}:{port}:{address}" if host else "-"
        schemes = ("https", "http") if container_port.split("/", 1)[0] in ("443", "8443") else ("http", "https")
        for scheme in schemes:
            print(f"{scheme}://{name}:{port}\t{resolve}\t{service}")
' || return 1
  done
}

site_baseline() {
  BASE_ROOT="$(http_code /)" || return 1
  [[ "$BASE_ROOT" =~ ^[1-4][0-9][0-9]$ ]] || return 1
  if [ "$CHECK_ESPO_API" = 1 ]; then
    [ "$(http_code /api/v1/Settings)" = 200 ] &&
      [ "$(http_code /api/v1/I18n)" = 200 ] || return 1
  fi
}

select_project_site() {
  local project="$1" endpoints url resolve service
  PROBE_URL=''; PROBE_RESOLVE=''; PROBE_SERVICE=''
  if [ -n "$SITE_URL" ]; then
    PROBE_URL="$SITE_URL"
    site_baseline
    return
  fi
  endpoints="$(project_endpoints "$project")" || return 1
  while IFS=$'\t' read -r url resolve service; do
    [ -n "$url" ] || continue
    [ "$resolve" != - ] || resolve=''
    [ "$service" != - ] || service=''
    PROBE_URL="$url"; PROBE_RESOLVE="$resolve"; PROBE_SERVICE="$service"
    if site_baseline; then
      log "$project: discovered site $PROBE_URL"
      return 0
    fi
  done <<< "$endpoints"
  return 1
}

site_verified() {
  local i code
  for ((i=1; i<=WAIT_TRIES; i++)); do
    code="$(http_code /)" || code=''
    if [ "$code" = "$BASE_ROOT" ]; then
      if [ "$CHECK_ESPO_API" = 0 ] ||
         { [ "$(http_code /api/v1/Settings)" = 200 ] &&
           [ "$(http_code /api/v1/I18n)" = 200 ]; }; then
        return 0
      fi
    fi
    [ "$i" = "$WAIT_TRIES" ] || sleep "$WAIT_SLEEP"
  done
  return 1
}

reload_project_nginx() {
  local project="$1" port ids id seen='' candidates=''
  if [ -n "${PROBE_SERVICE:-}" ]; then
    candidates="$(docker ps -q --filter "label=com.docker.compose.project=$project" \
      --filter "label=com.docker.compose.service=$PROBE_SERVICE")" || return 1
  fi
  for port in 80 443; do
    ids="$(docker ps -q --filter "label=com.docker.compose.project=$project" --filter "publish=$port")" || return 1
    candidates+=" $ids"
  done
  for id in $candidates; do
    [[ " $seen " == *" $id "* ]] && continue
    seen+=" $id"
    if docker exec "$id" sh -c 'command -v nginx >/dev/null 2>&1'; then
      docker exec "$id" nginx -t && docker exec "$id" nginx -s reload || return 1
    fi
  done
}

wait_service() {
  local project="$1" service="$2" image="$3" i id state actual snapshot os codename os_text
  for ((i=1; i<=WAIT_TRIES; i++)); do
    id="$(docker ps -q --filter "label=com.docker.compose.project=$project" \
      --filter "label=com.docker.compose.service=$service")" || return 1
    if [ -n "$id" ] && [ "$(printf '%s\n' "$id" | wc -l | tr -d ' ')" = 1 ]; then
      state="$(docker inspect "$id" -f '{{.State.Status}}/{{.State.Restarting}}/{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}')" || return 1
      actual="$(docker inspect "$id" -f '{{.Image}}')" || return 1
      case "$state" in
        running/false/healthy|running/false/none)
          if [ "$actual" = "$image" ]; then
            os_text="$(target_os "$id")" || return 1
            read -r os codename <<< "$os_text"
            snapshot="$(target_packages "$id")" || return 1
            if [ "$image" = "$ROLLBACK_IMAGE" ]; then
              [ "$os_text" = "$ROLLBACK_OS" ] && [ "$snapshot" = "$ROLLBACK_SNAPSHOT" ] &&
                binary_owner_ok "$id" && return 0
              return 1
            fi
            inspect_packages "$os" "$codename" "$snapshot" || return 1
            [ "${#PACKAGE_NAMES[@]}" -gt 0 ] && [ "$BAD_PACKAGES" = 0 ] &&
              [ "$UNKNOWN_PACKAGES" = 0 ] &&
              [ "$(printf '%s\n' "${PACKAGE_NAMES[@]}" | sort)" = "$(printf '%s\n' "${GROUP_PACKAGES[@]}" | sort)" ] &&
              binary_owner_ok "$id" && return 0
          fi
          ;;
      esac
    fi
    [ "$i" = "$WAIT_TRIES" ] || sleep "$WAIT_SLEEP"
  done
  return 1
}

build_image() {
  local old="$1" image_tag="$2" source_tag="$3" user platform tmp snapshot os codename os_text new expected
  shift 3
  expected="$(printf '%s\n' "$@" | sort)"
  [[ "$old" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  [[ "$source_tag" =~ ^local/security-backup:[a-z0-9.-]+$ ]] || return 1
  [ "$(docker image inspect "$source_tag" -f '{{.Id}}')" = "$old" ] || return 1
  user="$(docker image inspect "$old" -f '{{.Config.User}}')" || return 1
  [[ -z "$user" || "$user" =~ ^[a-zA-Z0-9_.:-]+$ ]] || return 1
  platform="$(docker image inspect "$old" -f '{{.Os}}/{{.Architecture}}{{if .Variant}}/{{.Variant}}{{end}}')" || return 1
  [[ "$platform" =~ ^linux/[a-z0-9._-]+(/[a-z0-9._-]+)?$ ]] || return 1
  tmp="$(mktemp -d)" || return 1
  {
    printf 'FROM %s\nUSER root\n' "$source_tag"
    printf 'RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::=--force-confold --no-install-recommends --only-upgrade'
    printf ' %s' "$@"
    printf '\n'
    [ -z "$user" ] || printf 'USER %s\n' "$user"
  } > "$tmp/Dockerfile"
  if ! docker build --pull=false --no-cache --platform "$platform" -t "$image_tag" "$tmp"; then
    rm -f "$tmp/Dockerfile"; rmdir "$tmp"; return 1
  fi
  rm -f "$tmp/Dockerfile"; rmdir "$tmp"
  new="$(docker image inspect "$image_tag" -f '{{.Id}}')" || return 1
  os_text="$(docker run --rm --network none --entrypoint sh "$new" -c \
    '. /etc/os-release; printf "%s %s\\n" "$ID" "$VERSION_CODENAME"')" || return 1
  read -r os codename <<< "$os_text"
  snapshot="$(image_packages "$new")" || return 1
  inspect_packages "$os" "$codename" "$snapshot" || return 1
  [ "${#PACKAGE_NAMES[@]}" -gt 0 ] && [ "$BAD_PACKAGES" = 0 ] && [ "$UNKNOWN_PACKAGES" = 0 ] &&
    [ "$(printf '%s\n' "${PACKAGE_NAMES[@]}" | sort)" = "$expected" ]
}

rollback_image_group() {
  local current j original_state rollback_failed=0
  trap '' HUP INT QUIT TERM
  current="$(docker image inspect "$ref" -f '{{.Id}}')" || {
    log "$ref: cannot inspect image tag; manual recovery required ($backup)"
    flag "CTR   $ref FAILED: rollback tag cannot be inspected; manual recovery required ($backup)"
    return 1
  }
  if [ "$current" = "$new" ]; then
    if ! docker tag "$old" "$ref"; then
      log "$ref: rollback tag failed; manual recovery required ($backup)"
      flag "CTR   $ref FAILED: rollback tag failed; manual recovery required ($backup)"
      return 1
    fi
  elif [ "$current" != "$old" ]; then
    log "$ref: image tag changed during rollout; manual recovery required ($backup)"
    flag "CTR   $ref FAILED: image tag changed; manual recovery required ($backup)"
    return 1
  fi
  for ((j=0; j<=rollout_last; j++)); do
    CPROJ="${projects[$j]}"; CSVC="${services[$j]}"; CWD="${workdirs[$j]}"; CCONFIG="${configs[$j]}"
    PROBE_URL="${urls[$j]}"; PROBE_RESOLVE="${resolves[$j]}"; PROBE_SERVICE="${fronts[$j]}"; BASE_ROOT="${baselines[$j]}"
    if ! compose_set || [ "$(compose_current_hash)" != "${hashes[$j]}" ]; then
      rollback_failed=1
      continue
    fi
    original_state="$(docker inspect "${containers[$j]}" \
      -f '{{.State.Status}}/{{.State.Restarting}}/{{.Image}}' 2>/dev/null)" || original_state=''
    if [ "$original_state" != "running/false/$old" ]; then
      log "$ref: restoring $CPROJ/$CSVC"
      if ! compose_up; then
        rollback_failed=1
        continue
      fi
    fi
    if ! wait_service "$CPROJ" "$CSVC" "$old" || ! reload_project_nginx "$CPROJ" ||
       ! site_verified; then
      rollback_failed=1
    fi
  done
  if [ "$rollback_failed" = 1 ]; then
    log "$ref: rollback NOT VERIFIED; manual recovery required ($backup)"
    flag "CTR   $ref FAILED: rollback NOT VERIFIED; manual recovery required ($backup)"
    return 1
  fi
  if [ "$rollout_last" = -1 ]; then
    log "$ref: original image tag restored; no service recreation attempted ($backup)"
    flag "CTR   $ref FAILED: original image tag restored; no service recreation attempted ($backup)"
  else
    log "$ref: original services restored and verified ($backup)"
    flag "CTR   $ref FAILED: original services restored and verified ($backup)"
  fi
}

interrupt_image_group() {
  local signal="$1" status="$2"
  trap '' HUP INT QUIT TERM
  log "$ref: received $signal during rollout; attempting rollback ($backup)"
  if ! rollback_image_group; then
    log "$ref: interrupted rollback failed; manual recovery required ($backup)"
  fi
  exit "$status"
}

patch_image_group() {
  local ref="$1" old="$2"; shift 2
  local containers=("$@") c id configured normalized_ref count i backup newtag new snapshot initial_snapshot os initial_os codename initial_codename os_text current rollout_last
  local projects=() services=() workdirs=() configs=() hashes=() urls=() resolves=() fronts=() baselines=() allids
  local -a packages
  [[ "$ref" != *@* ]] || { flag "CTR   $ref MANUAL: digest-pinned image"; return 1; }
  normalized_ref="$(normalize_image_reference "$ref")" ||
    { flag "CTR   $ref MANUAL: cannot normalize image reference"; return 1; }
  [ -z "$SITE_URL" ] || [ -n "$COMPOSE_PROJECT" ] || {
    flag "CTR   $ref MANUAL: set COMPOSE_PROJECT when overriding SITE_URL"; return 1;
  }
  command -v python3 >/dev/null && command -v curl >/dev/null || {
    flag "CTR   $ref MANUAL: python3 and curl are required"; return 1;
  }
  current="$(docker image inspect "$ref" -f '{{.Id}}')" || { flag "CTR   $ref FAILED: image tag unavailable"; return 1; }
  [ "$current" = "$old" ] || { flag "CTR   $ref MANUAL: image tag differs from running image"; return 1; }
  initial_snapshot="$(image_packages "$old")" || { flag "CTR   $ref FAILED: original image inventory"; return 1; }
  os_text="$(docker run --rm --network none --entrypoint sh "$old" -c \
    '. /etc/os-release; printf "%s %s\\n" "$ID" "$VERSION_CODENAME"')" ||
    { flag "CTR   $ref FAILED: original image OS inventory"; return 1; }
  read -r initial_os initial_codename <<< "$os_text"
  allids="$(docker ps -aq --no-trunc)" || { flag "CTR   $ref FAILED: cannot list containers"; return 1; }
  for id in $allids; do
    configured="$(docker inspect "$id" -f '{{.Config.Image}}')" ||
      { flag "CTR   $ref FAILED: cannot inspect container $id"; return 1; }
    [[ "$configured" != *@* && ! "$configured" =~ ^(sha256:)?[a-f0-9]{64}$ ]] || continue
    configured="$(normalize_image_reference "$configured")" ||
      { flag "CTR   $ref MANUAL: cannot normalize image reference for container $id"; return 1; }
    [ "$configured" = "$normalized_ref" ] || continue
    count=0
    for c in "${containers[@]}"; do [ "$c" = "$id" ] && count=1; done
    [ "$count" = 1 ] || { flag "CTR   $ref MANUAL: another container uses this image reference"; return 1; }
  done
  for c in "${containers[@]}"; do
    snapshot="$(target_packages "$c")" || { flag "CTR   $c FAILED: package inventory"; return 1; }
    os_text="$(target_os "$c")" || { flag "CTR   $c FAILED: OS inventory"; return 1; }
    read -r os codename <<< "$os_text"
    [ "$snapshot" = "$initial_snapshot" ] && [ "$os/$codename" = "$initial_os/$initial_codename" ] ||
      { flag "CTR   $c MANUAL: running packages or OS differ from the image"; return 1; }
    compose_info "$c" || { flag "CTR   $c MANUAL: Compose context unavailable"; return 1; }
    [ -z "$COMPOSE_PROJECT" ] || [ "$CPROJ" = "$COMPOSE_PROJECT" ] ||
      { flag "CTR   $c MANUAL: project is $CPROJ"; return 1; }
    compose_image_matches "$ref" || { flag "CTR   $c MANUAL: Compose image differs from running image"; return 1; }
    compose_config_matches "$c" || { flag "CTR   $c MANUAL: Compose configuration differs from the running container"; return 1; }
    count="$(docker ps -q --filter "label=com.docker.compose.project=$CPROJ" \
      --filter "label=com.docker.compose.service=$CSVC" | wc -l | tr -d ' ')"
    [ "$count" = 1 ] || { flag "CTR   $c MANUAL: scaled services are not supported"; return 1; }
    select_project_site "$CPROJ" ||
      { flag "CTR   $c FAILED: no usable site or EspoCRM API baseline for project $CPROJ"; return 1; }
    projects+=("$CPROJ"); services+=("$CSVC"); workdirs+=("$CWD"); configs+=("$CCONFIG"); hashes+=("$CONFIG_HASH")
    urls+=("$PROBE_URL"); resolves+=("$PROBE_RESOLVE"); fronts+=("$PROBE_SERVICE"); baselines+=("$BASE_ROOT")
  done
  packages=("${GROUP_PACKAGES[@]}")
  GROUP_SEQUENCE=$((GROUP_SEQUENCE + 1))
  backup="local/security-backup:${COMPONENT}-${RUN_ID}-${GROUP_SEQUENCE}"
  newtag="local/security-patch:${COMPONENT}-${RUN_ID}-${GROUP_SEQUENCE}"
  if docker image inspect "$backup" >/dev/null 2>&1 || docker image inspect "$newtag" >/dev/null 2>&1; then
    flag "CTR   $ref FAILED: generated image tag already exists"; return 1
  fi
  docker tag "$old" "$backup" || { flag "CTR   $ref FAILED: could not retain original image"; return 1; }
  log "$ref: original image saved as $backup"
  if ! build_image "$old" "$newtag" "$backup" "${packages[@]}"; then
    flag "CTR   $ref FAILED: image build or package verification; original containers unchanged"; return 1
  fi
  new="$(docker image inspect "$newtag" -f '{{.Id}}')" || { flag "CTR   $ref FAILED: image inspection"; return 1; }
  ROLLBACK_IMAGE="$old"
  ROLLBACK_OS="$initial_os $initial_codename"
  ROLLBACK_SNAPSHOT="$initial_snapshot"
  rollout_last=-1
  for ((i=0; i<${#containers[@]}; i++)); do
    log "$ref: recovery context: backup=$backup project=${projects[$i]} service=${services[$i]} directory=${workdirs[$i]} files=${configs[$i]}"
  done
  trap 'interrupt_image_group HUP 129' HUP
  trap 'interrupt_image_group INT 130' INT
  trap 'interrupt_image_group QUIT 131' QUIT
  trap 'interrupt_image_group TERM 143' TERM
  if ! docker tag "$new" "$ref"; then
    log "$ref: retagging failed; checking original image"
    rollback_image_group
    trap - HUP INT QUIT TERM
    return 1
  fi
  for ((i=0; i<${#containers[@]}; i++)); do
    CPROJ="${projects[$i]}"; CSVC="${services[$i]}"; CWD="${workdirs[$i]}"; CCONFIG="${configs[$i]}"
    PROBE_URL="${urls[$i]}"; PROBE_RESOLVE="${resolves[$i]}"; PROBE_SERVICE="${fronts[$i]}"; BASE_ROOT="${baselines[$i]}"
    if compose_set && [ "$(compose_current_hash)" = "${hashes[$i]}" ]; then
      rollout_last="$i"
      log "$ref: recreating $CPROJ/$CSVC"
      if compose_up && wait_service "$CPROJ" "$CSVC" "$new" &&
         reload_project_nginx "$CPROJ" && site_verified; then
        log "$ref: $CPROJ/$CSVC recreated and verified"
        continue
      fi
    fi
    log "$ref: recreation or verification failed; restoring original image"
    rollback_image_group
    trap - HUP INT QUIT TERM
    return 1
  done
  trap - HUP INT QUIT TERM
  add "CTR   $ref PATCHED; original image retained as $backup"
}

do_containers() {
  local listing id name os codename os_text snapshot ref image key c summary_count
  local -a ids
  declare -A groups=() images=()
  if ! command -v docker >/dev/null 2>&1; then add "CTR   Docker not installed"; return; fi
  if ! docker info >/dev/null 2>&1; then flag "CTR   UNKNOWN: Docker daemon unavailable"; return; fi
  listing="$(docker ps --no-trunc --format '{{.ID}} {{.Names}}')" || { flag "CTR   FAILED: cannot list containers"; return; }
  while read -r id name; do
    [ -n "$id" ] || continue
    if [[ ",$SKIP_CONTAINERS," == *",$name,"* ]]; then add "CTR   $name skipped"; continue; fi
    if ! os_text="$(target_os "$id")" || ! snapshot="$(target_packages "$id")"; then
      flag "CTR   $name UNKNOWN: unsupported OS or package inventory"; continue
    fi
    read -r os codename <<< "$os_text"
    inspect_packages "$os" "$codename" "$snapshot" || { flag "CTR   $name UNKNOWN: invalid package name"; continue; }
    if [ "${#PACKAGE_NAMES[@]}" = 0 ]; then
      if run_target "$id" sh -c 'command -v "$1" >/dev/null' sh "$COMPONENT"; then
        flag "CTR   $name UNKNOWN: unmanaged executable"
      fi
      continue
    fi
    if ! binary_owner_ok "$id"; then
      flag "CTR   $name UNKNOWN: $COMPONENT executable is missing or unmanaged"; continue
    fi
    if [ "$UNKNOWN_PACKAGES" = 1 ]; then flag "CTR   $name UNKNOWN: vendor or version needs review"; continue; fi
    if [ "$BAD_PACKAGES" = 0 ]; then add "CTR   $name PATCHED"; continue; fi
    if [ "$MODE" != apply ]; then flag "CTR   $name VULNERABLE"; continue; fi
    ref="$(docker inspect "$id" -f '{{.Config.Image}}')" || { flag "CTR   $name FAILED: image reference"; continue; }
    if [[ "$ref" = *@* || "$ref" =~ ^(sha256:)?[a-f0-9]{64}$ ]]; then
      flag "CTR   $name MANUAL: digest-pinned image or image ID"; continue
    fi
    ref="$(normalize_image_reference "$ref")" || { flag "CTR   $name MANUAL: cannot normalize image reference"; continue; }
    image="$(docker inspect "$id" -f '{{.Image}}')" || { flag "CTR   $name FAILED: image ID"; continue; }
    key="$ref|$image"
    groups["$key"]+="$id "
    images["$key"]="$image"
  done <<< "$listing"
  for key in "${!groups[@]}"; do
    ref="${key%|*}"
    read -ra ids <<< "${groups[$key]}"
    snapshot="$(target_packages "${ids[0]}")" || { flag "CTR   $ref FAILED: package inventory"; continue; }
    os_text="$(target_os "${ids[0]}")" || { flag "CTR   $ref FAILED: OS inventory"; continue; }
    read -r os codename <<< "$os_text"
    inspect_packages "$os" "$codename" "$snapshot" || { flag "CTR   $ref FAILED: package inventory"; continue; }
    GROUP_PACKAGES=("${PACKAGE_NAMES[@]}")
    summary_count="${#SUMMARY[@]}"
    if ! patch_image_group "$ref" "${images[$key]}" "${ids[@]}"; then
      [ "${#SUMMARY[@]}" != "$summary_count" ] || flag "CTR   $ref FAILED: unexpected patch error"
    fi
  done
}

patch_main() {
  set -uo pipefail
  umask 077
  SUMMARY=(); NEED_ACTION=0; GROUP_SEQUENCE=0; RUN_ID="$(date -u +%Y%m%d%H%M%S)-$$"
  ROLLBACK_IMAGE=''
  export LC_ALL=C DEBIAN_FRONTEND=noninteractive
  export PATH="${PATH:+$PATH:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  [ "$#" = 0 ] || { echo "Use environment variables for settings; arguments are not supported" >&2; return 2; }
  case "$MODE" in report|apply|mitigate) ;; *) echo "Invalid MODE: $MODE" >&2; return 2 ;; esac
  case "$SKIP_HOST/$CHECK_ESPO_API" in [01]/[01]) ;; *) echo "Invalid boolean setting" >&2; return 2 ;; esac
  [[ "$WAIT_TRIES" =~ ^[1-9][0-9]*$ && "$WAIT_SLEEP" =~ ^[0-9]+$ ]] || { echo "Invalid wait settings" >&2; return 2; }
  [[ -z "$SITE_URL" || "$SITE_URL" =~ ^https?://[^/]+$ ]] || { echo "SITE_URL must be an HTTP(S) origin without a path" >&2; return 2; }
  [ "$(id -u)" = 0 ] || { echo "Run as root" >&2; return 2; }
  command -v dpkg >/dev/null && command -v flock >/dev/null || { echo "dpkg and flock are required" >&2; return 2; }
  mkdir -p "$(dirname "$LOG_FILE")" || return 2
  : >> "$LOG_FILE" || { echo "Cannot write log: $LOG_FILE" >&2; return 2; }
  exec > >(tee -a "$LOG_FILE") 2>&1
  exec 9>"/run/lock/${COMPONENT}-patch.lock" || { log "cannot open patch lock"; return 2; }
  flock -n 9 || { log "another $COMPONENT patch run is in progress"; return 2; }
  exec 8>/run/lock/espocrm-image-refresh.lock || { log "cannot open image refresh lock"; return 2; }
  flock -w 900 8 || { log "image refresh lock is busy"; return 2; }
  if [ "$MODE" = mitigate ]; then
    log "No automatic mitigation is provided; inventory only."
  fi
  [ "$SKIP_HOST" = 1 ] && add "HOST  skipped" || do_host
  do_containers
  echo "=== $COMPONENT SUMMARY mode=$MODE ==="
  printf '%s\n' "${SUMMARY[@]}"
  if [ "$NEED_ACTION" = 1 ]; then echo "RESULT: ACTION NEEDED"; return 1; fi
  echo "RESULT: OK"
}
# END SHARED PACKAGE PATCHER
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then patch_main "$@"; fi