#!/usr/bin/env bats

setup() {
  source "$BATS_TEST_DIRNAME/../scripts/security/patch-brotli.sh"
  log() { :; }
  flag() { echo "$*" >> "$BATS_TEST_TMPDIR/flags"; }
  add() { echo "$*" >> "$BATS_TEST_TMPDIR/summary"; }
}

@test "each patcher can be sourced after copying only that script" {
  for component in brotli nginx openssl; do
    case "$component" in
      brotli) version='1.0.9-2+deb12u1' ;;
      nginx) version='1.22.1-9+deb12u11' ;;
      openssl) version='3.0.18-1~deb12u2' ;;
    esac
    script="$BATS_TEST_TMPDIR/patch-$component.sh"
    cp "$BATS_TEST_DIRNAME/../scripts/security/patch-$component.sh" "$script"
    run bash -eu -c 'source "$1"; declare -F patch_main >/dev/null; [ "$(package_status debian bookworm "$2")" = patched ]' _ "$script" "$version"
    [ "$status" -eq 0 ]
  done
}

@test "settings can be edited before the functions and overridden by the environment" {
  for component in brotli nginx openssl; do
    script="$BATS_TEST_TMPDIR/settings-$component.sh"
    awk '
      /^[a-zA-Z_][a-zA-Z0-9_]*\(\)/ { functions_started=1 }
      /^(MODE|SKIP_HOST|SKIP_CONTAINERS|SITE_URL|COMPOSE_PROJECT|CHECK_ESPO_API|WAIT_TRIES|WAIT_SLEEP|LOG_FILE)=/ {
        if (functions_started) exit 1
        count++
      }
      /^MODE=/ { sub(/:-apply/, ":-report"); edited++ }
      { print }
      END { if (count != 9 || edited != 1) exit 1 }
    ' "$BATS_TEST_DIRNAME/../scripts/security/patch-$component.sh" > "$script"
    run env -u MODE -u SKIP_HOST -u SKIP_CONTAINERS -u SITE_URL -u COMPOSE_PROJECT \
      -u CHECK_ESPO_API -u WAIT_TRIES -u WAIT_SLEEP -u LOG_FILE \
      bash -u -c 'source "$1"; printf "%s|%s|%s|%s|%s|%s|%s|%s|%s\n" "$MODE" "$SKIP_HOST" "$SKIP_CONTAINERS" "$SITE_URL" "$COMPOSE_PROJECT" "$CHECK_ESPO_API" "$WAIT_TRIES" "$WAIT_SLEEP" "$LOG_FILE"' _ "$script"
    [ "$status" -eq 0 ]
    [ "$output" = "report|0||||1|36|5|/var/log/$component-patch.log" ]

    run env MODE=apply SKIP_HOST=1 SKIP_CONTAINERS=first,second SITE_URL=http://localhost \
      COMPOSE_PROJECT=project CHECK_ESPO_API=0 WAIT_TRIES=2 WAIT_SLEEP=0 LOG_FILE=/tmp/patch-test.log \
      bash -u -c 'source "$1"; printf "%s|%s|%s|%s|%s|%s|%s|%s|%s\n" "$MODE" "$SKIP_HOST" "$SKIP_CONTAINERS" "$SITE_URL" "$COMPOSE_PROJECT" "$CHECK_ESPO_API" "$WAIT_TRIES" "$WAIT_SLEEP" "$LOG_FILE"' _ "$script"
    [ "$status" -eq 0 ]
    [ "$output" = 'apply|1|first,second|http://localhost|project|0|2|0|/tmp/patch-test.log' ]
  done
}

@test "the embedded package patching logic remains consistent across scripts" {
  for component in brotli nginx openssl; do
    awk '
      /^# BEGIN SHARED PACKAGE PATCHER$/ { begin++; inside=1; next }
      /^# END SHARED PACKAGE PATCHER$/ { end++; inside=0; next }
      inside { print }
      END { if (begin != 1 || end != 1 || inside) exit 1 }
    ' "$BATS_TEST_DIRNAME/../scripts/security/patch-$component.sh" > "$BATS_TEST_TMPDIR/$component.common"
    [ -s "$BATS_TEST_TMPDIR/$component.common" ]
  done
  cmp "$BATS_TEST_TMPDIR/brotli.common" "$BATS_TEST_TMPDIR/nginx.common"
  cmp "$BATS_TEST_TMPDIR/brotli.common" "$BATS_TEST_TMPDIR/openssl.common"
}

@test "shared Compose operations remain consistent across all four patchers" {
  for component in brotli nginx openssl php; do
    awk '
      /^# BEGIN SHARED COMPOSE OPERATIONS$/ { begin++; inside=1; next }
      /^# END SHARED COMPOSE OPERATIONS$/ { end++; inside=0; next }
      inside { print }
      END { if (begin != 1 || end != 1 || inside) exit 1 }
    ' "$BATS_TEST_DIRNAME/../scripts/security/patch-$component.sh" > "$BATS_TEST_TMPDIR/$component.compose"
    [ -s "$BATS_TEST_TMPDIR/$component.compose" ]
  done
  for component in nginx openssl php; do
    cmp "$BATS_TEST_TMPDIR/brotli.compose" "$BATS_TEST_TMPDIR/$component.compose"
  done
}

@test "image references normalize Docker Hub aliases and default tags" {
  for ref in nginx nginx:latest docker.io/nginx library/nginx:latest \
    docker.io/library/nginx index.docker.io/library/nginx:latest; do
    [ "$(normalize_image_reference "$ref")" = docker.io/library/nginx:latest ]
  done
  [ "$(normalize_image_reference nginx:stable)" = docker.io/library/nginx:stable ]
  [ "$(normalize_image_reference team/app)" = docker.io/team/app:latest ]
  [ "$(normalize_image_reference localhost:5000/team/app)" = localhost:5000/team/app:latest ]
  [ "$(normalize_image_reference registry.example/team/app:v1)" = registry.example/team/app:v1 ]
  [ "$(normalize_image_reference '[::1]:5000/team/app')" = '[::1]:5000/team/app:latest' ]
  run normalize_image_reference 'nginx@sha256:abc'
  [ "$status" -ne 0 ]
}

@test "Compose image comparison accepts aliases but not different tags" {
  CARGS=(); CSVC=app
  docker() { printf '{"services":{"app":{"image":"%s"}}}\n' "$COMPOSE_IMAGE"; }
  COMPOSE_IMAGE=index.docker.io/library/nginx:stable
  compose_image_matches nginx:stable
  run compose_image_matches nginx:latest
  [ "$status" -ne 0 ]
}

@test "running containers using equivalent image names are grouped together" {
  MODE=apply; SKIP_CONTAINERS=''; SUMMARY=()
  docker() {
    case "$1 $2" in
      'info ') return 0 ;;
      'ps --no-trunc') printf 'first one\nsecond two\n' ;;
      'inspect first')
        if [ "$4" = '{{.Config.Image}}' ]; then echo example:tag; else echo sha256:old; fi ;;
      'inspect second')
        if [ "$4" = '{{.Config.Image}}' ]; then echo docker.io/library/example:tag; else echo sha256:old; fi ;;
      *) return 1 ;;
    esac
  }
  target_os() { echo 'debian bookworm'; }
  target_packages() { echo 'libbrotli1|1.0.9-2'; }
  inspect_packages() { PACKAGE_NAMES=(libbrotli1); BAD_PACKAGES=1; UNKNOWN_PACKAGES=0; }
  binary_owner_ok() { return 0; }
  patch_image_group() { echo "$*" >> "$BATS_TEST_TMPDIR/groups"; }
  do_containers
  [ "$(wc -l < "$BATS_TEST_TMPDIR/groups" | tr -d ' ')" = 1 ]
  grep -Fx 'docker.io/library/example:tag sha256:old first second' "$BATS_TEST_TMPDIR/groups"
}

@test "package patchers require Compose configuration files to exist" {
  CPROJ=project
  CWD="$BATS_TEST_TMPDIR"
  CCONFIG="$BATS_TEST_TMPDIR/compose.yml"
  run compose_set
  [ "$status" -ne 0 ]
  touch "$CCONFIG"
  compose_set
  [ "${CARGS[*]}" = "-p project --project-directory $CWD -f $CCONFIG" ]
}

@test "package inventory includes held installed packages but not removed ones" {
  result="$(printf '%s\n' 'ii |libbrotli1:amd64|1.0.9-2' \
    'hi |brotli|1.0.9-2' 'rc |brotli|1.0.9-1' | filter_packages)"
  [[ "$result" == *'libbrotli1:amd64|1.0.9-2'* ]]
  [[ "$result" == *'brotli|1.0.9-2'* ]]
  [[ "$result" != *'brotli|1.0.9-1'* ]]
}

@test "package inventory rejects a partially configured or broken target package" {
  run filter_packages <<< 'iF |libbrotli1|1.0.9-2'
  [ "$status" -ne 0 ]
  run filter_packages <<< 'iiR|libbrotli1|1.0.9-2'
  [ "$status" -ne 0 ]
}

@test "invalid nginx configuration prevents host restart for every component" {
  systemctl() {
    case "$1" in
      list-units) printf '%s\n' 'nginx.service loaded active running' 'apache2.service loaded active running' ;;
      restart) echo "restart $2" >> "$BATS_TEST_TMPDIR/restarts" ;;
      *) return 1 ;;
    esac
  }
  nginx() { [ "$1" = -t ] && return 1; }
  pgrep() { return 1; }
  log() { echo "$*"; }
  for COMPONENT in brotli nginx openssl; do
    : > "$BATS_TEST_TMPDIR/restarts"
    run host_restart_services
    [ "$status" -ne 0 ]
    [[ "$output" == *'nginx configuration test failed; not restarting nginx'* ]]
    ! grep -Fx 'restart nginx.service' "$BATS_TEST_TMPDIR/restarts"
    if [ "$COMPONENT" = nginx ]; then
      [ ! -s "$BATS_TEST_TMPDIR/restarts" ]
    else
      grep -Fx 'restart apache2.service' "$BATS_TEST_TMPDIR/restarts"
    fi
  done
}

@test "valid nginx configuration is tested before host restart for every component" {
  systemctl() {
    case "$1" in
      list-units) printf '%s\n' 'nginx.service loaded active running' ;;
      restart) echo "restart $2" >> "$BATS_TEST_TMPDIR/nginx-calls" ;;
      *) return 1 ;;
    esac
  }
  nginx() { echo "nginx $*" >> "$BATS_TEST_TMPDIR/nginx-calls"; }
  for COMPONENT in brotli nginx openssl; do
    : > "$BATS_TEST_TMPDIR/nginx-calls"
    run host_restart_services
    [ "$status" -eq 0 ]
    [ "$(cat "$BATS_TEST_TMPDIR/nginx-calls")" = "$(printf 'nginx -t\nrestart nginx.service')" ]
  done
}

@test "site discovery uses the project's published port and nginx hostname" {
  SITE_URL=''
  CHECK_ESPO_API=1
  docker() {
    case "$1 $2" in
      'ps -q') echo front ;;
      'inspect front')
        printf '%s\n' '{"Config":{"Env":["NGINX_HOST=crm.example.test"],"Labels":{"com.docker.compose.service":"front"}},"NetworkSettings":{"Ports":{"443/tcp":[{"HostIp":"0.0.0.0","HostPort":"8443"}]}}}' ;;
      *) return 1 ;;
    esac
  }
  http_code() {
    [ "$PROBE_URL" = 'https://crm.example.test:8443' ] &&
      [ "$PROBE_RESOLVE" = 'crm.example.test:8443:127.0.0.1' ] || return 1
    echo 200
  }
  select_project_site project
  [ "$PROBE_URL" = 'https://crm.example.test:8443' ]
  [ "$PROBE_RESOLVE" = 'crm.example.test:8443:127.0.0.1' ]
  [ "$PROBE_SERVICE" = front ]
  [ "$BASE_ROOT" = 200 ]
}

@test "site discovery tries other project endpoints when the API baseline fails" {
  SITE_URL=''
  CHECK_ESPO_API=1
  docker() {
    case "$1 $2" in
      'ps -q') echo front ;;
      'inspect front')
        printf '%s\n' '{"Config":{"Env":[]},"NetworkSettings":{"Ports":{"443/tcp":[{"HostIp":"127.0.0.1","HostPort":"8443"}],"80/tcp":[{"HostIp":"127.0.0.1","HostPort":"8080"}]}}}' ;;
      *) return 1 ;;
    esac
  }
  http_code() {
    case "$PROBE_URL" in
      http://127.0.0.1:8080) echo 200 ;;
      *) echo 404 ;;
    esac
  }
  select_project_site project
  [ "$PROBE_URL" = 'http://127.0.0.1:8080' ]
  [ -z "$PROBE_RESOLVE" ]
  [ "$BASE_ROOT" = 200 ]
}

@test "nginx reload finds a recreated front service on a nonstandard port" {
  PROBE_SERVICE=front
  docker() {
    case "$1 $2" in
      'ps -q')
        [[ "$*" != *'com.docker.compose.service=front'* ]] || echo new-front ;;
      'exec new-front') echo "$*" >> "$BATS_TEST_TMPDIR/nginx-calls" ;;
      *) return 1 ;;
    esac
  }
  reload_project_nginx project
  grep -Fx 'exec new-front nginx -s reload' "$BATS_TEST_TMPDIR/nginx-calls"
}

mock_group() {
  SITE_URL=http://127.0.0.1
  COMPOSE_PROJECT=project
  RUN_ID=test
  GROUP_SEQUENCE=0
  GROUP_PACKAGES=(libbrotli1)
  docker() {
    case "$1 $2" in
      'image inspect')
        case "$3" in
          example:tag)
            if [ -e "$BATS_TEST_TMPDIR/current-tag" ]; then
              cat "$BATS_TEST_TMPDIR/current-tag"
            else
              echo sha256:old
            fi ;;
          local/security-backup:*) return 1 ;;
          local/security-patch:*)
            [ -e "$BATS_TEST_TMPDIR/built" ] || return 1
            echo sha256:new ;;
        esac ;;
      'ps -aq') printf 'first\nsecond\n' ;;
      'ps -q') echo one ;;
      'inspect first'|'inspect second')
        case "$4" in
          '{{.State.Status}}/{{.State.Restarting}}/{{.Image}}')
            [ "${ORIGINAL_RUNNING:-0}" = 1 ] || return 1
            echo 'running/false/sha256:old' ;;
          *)
            if [ "$2" = second ] && [ -n "${SECOND_IMAGE_REF:-}" ]; then
              echo "$SECOND_IMAGE_REF"
            else
              echo example:tag
            fi ;;
        esac ;;
      'run --rm') echo 'debian bookworm' ;;
      'tag '*)
        if [ "$2" = sha256:new ] && [ "$3" = example:tag ] &&
           [ "${SIGNAL_STAGE:-}" = before-tag ]; then
          kill -s "$INJECT_SIGNAL" "$BASHPID"
        fi
        if [ "$2" = sha256:old ] && [ "$3" = example:tag ] &&
           [ "${FAIL_ROLLBACK_TAG:-0}" = 1 ]; then
          return 1
        fi
        echo "$*" >> "$BATS_TEST_TMPDIR/tags"
        if [ "$3" = example:tag ]; then
          printf '%s\n' "$2" > "$BATS_TEST_TMPDIR/current-tag"
          if [ "$2" = sha256:new ] && [ "${SIGNAL_STAGE:-}" = after-tag ]; then
            kill -s "$INJECT_SIGNAL" "$BASHPID"
          fi
        fi ;;
      *) return 1 ;;
    esac
  }
  image_packages() { echo 'libbrotli1|1.0.9-2'; }
  target_packages() { echo 'libbrotli1|1.0.9-2'; }
  target_os() { echo 'debian bookworm'; }
  compose_info() {
    CPROJ=project; CSVC="$1"; CWD="$BATS_TEST_TMPDIR"; CCONFIG=config
  }
  compose_set() { :; }
  compose_image_matches() { :; }
  compose_config_matches() { CONFIG_HASH=fixture; }
  compose_current_hash() { echo fixture; }
  site_baseline() { BASE_ROOT=200; }
  build_image() { touch "$BATS_TEST_TMPDIR/built"; }
  compose_up() { echo "$CSVC" >> "$BATS_TEST_TMPDIR/recreations"; }
  wait_service() { :; }
  reload_project_nginx() { :; }
  site_verified() {
    if [ ! -e "$BATS_TEST_TMPDIR/first-check" ]; then
      touch "$BATS_TEST_TMPDIR/first-check"
      return 0
    fi
    if [ ! -e "$BATS_TEST_TMPDIR/failure" ]; then
      touch "$BATS_TEST_TMPDIR/failure"
      return 1
    fi
    return 0
  }
}

@test "a regression restores both services and the original image tag" {
  mock_group
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/recreations" | tr -d ' ')" = 4 ]
  grep -Fx 'tag sha256:old example:tag' "$BATS_TEST_TMPDIR/tags"
  grep -F 'original services restored and verified' "$BATS_TEST_TMPDIR/flags"
}

@test "termination signals after retag restore the original tag before exiting" {
  for signal in HUP INT QUIT TERM; do
    rm -f "$BATS_TEST_TMPDIR/tags" "$BATS_TEST_TMPDIR/current-tag" \
      "$BATS_TEST_TMPDIR/flags" "$BATS_TEST_TMPDIR/built"
    mock_group
    SIGNAL_STAGE=after-tag
    INJECT_SIGNAL="$signal"
    case "$signal" in HUP) expected=129 ;; INT) expected=130 ;; QUIT) expected=131 ;; TERM) expected=143 ;; esac
    run patch_image_group example:tag sha256:old first second
    [ "$status" -eq "$expected" ]
    [ "$(cat "$BATS_TEST_TMPDIR/current-tag")" = sha256:old ]
    [ ! -e "$BATS_TEST_TMPDIR/recreations" ]
    grep -F 'no service recreation attempted' "$BATS_TEST_TMPDIR/flags"
  done
}

@test "a signal before retag does not recreate untouched services" {
  mock_group
  SIGNAL_STAGE=before-tag
  INJECT_SIGNAL=TERM
  run patch_image_group example:tag sha256:old first second
  [ "$status" -eq 143 ]
  [ ! -e "$BATS_TEST_TMPDIR/current-tag" ]
  [ ! -e "$BATS_TEST_TMPDIR/recreations" ]
  grep -F 'no service recreation attempted' "$BATS_TEST_TMPDIR/flags"
}

@test "an interrupted recreation leaves an unchanged original container intact" {
  mock_group
  ORIGINAL_RUNNING=1
  site_verified() { :; }
  compose_up() {
    if [ ! -e "$BATS_TEST_TMPDIR/signal-sent" ]; then
      touch "$BATS_TEST_TMPDIR/signal-sent"
      kill -TERM "$BASHPID"
    fi
    echo "$CSVC" >> "$BATS_TEST_TMPDIR/recreations"
  }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -eq 143 ]
  [ "$(cat "$BATS_TEST_TMPDIR/current-tag")" = sha256:old ]
  [ ! -e "$BATS_TEST_TMPDIR/recreations" ]
  grep -F 'original services restored and verified' "$BATS_TEST_TMPDIR/flags"
}

@test "a signal during recreation restores every attempted service despite a second signal" {
  mock_group
  compose_up() {
    echo "$CSVC" >> "$BATS_TEST_TMPDIR/recreations"
    if [ "$CSVC" = second ] && [ ! -e "$BATS_TEST_TMPDIR/signal-sent" ]; then
      touch "$BATS_TEST_TMPDIR/signal-sent"
      bash -c 'kill -TERM "$1"' _ "$BASHPID"
    elif [ -e "$BATS_TEST_TMPDIR/signal-sent" ]; then
      kill -TERM "$BASHPID"
    fi
  }
  site_verified() { :; }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -eq 143 ]
  [ "$(cat "$BATS_TEST_TMPDIR/current-tag")" = sha256:old ]
  [ "$(tr '\n' ' ' < "$BATS_TEST_TMPDIR/recreations")" = 'first second first second ' ]
  grep -F 'original services restored and verified' "$BATS_TEST_TMPDIR/flags"
}

@test "successful rollout removes its temporary signal handlers" {
  mock_group
  site_verified() { :; }
  signal_after_rollout() {
    patch_image_group example:tag sha256:old first second || return
    kill -TERM "$BASHPID"
  }
  run signal_after_rollout
  [ "$status" -eq 143 ]
  [ "$(cat "$BATS_TEST_TMPDIR/current-tag")" = sha256:new ]
  [ "$(tr '\n' ' ' < "$BATS_TEST_TMPDIR/recreations")" = 'first second ' ]
  [ ! -e "$BATS_TEST_TMPDIR/flags" ]
}

@test "interrupted rollback reports failure when the original tag cannot be restored" {
  mock_group
  SIGNAL_STAGE=after-tag
  INJECT_SIGNAL=TERM
  FAIL_ROLLBACK_TAG=1
  run patch_image_group example:tag sha256:old first second
  [ "$status" -eq 143 ]
  [ "$(cat "$BATS_TEST_TMPDIR/current-tag")" = sha256:new ]
  [ ! -e "$BATS_TEST_TMPDIR/recreations" ]
  grep -F 'rollback tag failed; manual recovery required' "$BATS_TEST_TMPDIR/flags"
}

@test "rollback does not overwrite an image tag changed by another process" {
  mock_group
  site_verified() {
    echo sha256:other > "$BATS_TEST_TMPDIR/current-tag"
    return 1
  }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/current-tag")" = sha256:other ]
  grep -F 'image tag changed; manual recovery required' "$BATS_TEST_TMPDIR/flags"
}

@test "baseline failure prevents image tagging and recreation" {
  mock_group
  site_baseline() { return 1; }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/tags" ]
  [ ! -e "$BATS_TEST_TMPDIR/recreations" ]
  grep -F 'baseline' "$BATS_TEST_TMPDIR/flags"
}

@test "automatic discovery failure leaves the image and services unchanged" {
  mock_group
  SITE_URL=''
  COMPOSE_PROJECT=''
  select_project_site() { return 1; }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/tags" ]
  [ ! -e "$BATS_TEST_TMPDIR/recreations" ]
  grep -F 'no usable site or EspoCRM API baseline' "$BATS_TEST_TMPDIR/flags"
}

@test "automatic project selection verifies each project and rollback against its own site" {
  mock_group
  SITE_URL=''
  COMPOSE_PROJECT=''
  compose_info() {
    CPROJ="project-$1"; CSVC="$1"; CWD="$BATS_TEST_TMPDIR"; CCONFIG=config
  }
  select_project_site() {
    PROBE_URL="http://$1"; PROBE_RESOLVE="resolve-$1"; PROBE_SERVICE="front-$1"
    BASE_ROOT="$1"
  }
  site_verified() {
    echo "$CSVC|$PROBE_URL|$PROBE_RESOLVE|$PROBE_SERVICE|$BASE_ROOT" >> "$BATS_TEST_TMPDIR/sites"
    [ "$PROBE_URL" = "http://project-$CSVC" ] &&
      [ "$PROBE_RESOLVE" = "resolve-project-$CSVC" ] &&
      [ "$PROBE_SERVICE" = "front-project-$CSVC" ] &&
      [ "$BASE_ROOT" = "project-$CSVC" ] || return 1
    [ "$(wc -l < "$BATS_TEST_TMPDIR/sites" | tr -d ' ')" != 2 ]
  }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/sites" | tr -d ' ')" = 4 ]
  grep -F 'original services restored and verified' "$BATS_TEST_TMPDIR/flags"
}

@test "an explicit project filter rejects other projects before tagging" {
  mock_group
  compose_info() { CPROJ=other; CSVC="$1"; CWD="$BATS_TEST_TMPDIR"; CCONFIG=config; }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/tags" ]
  grep -F 'project is other' "$BATS_TEST_TMPDIR/flags"
}

@test "a custom site requires an explicit project filter" {
  mock_group
  COMPOSE_PROJECT=''
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/tags" ]
  grep -F 'set COMPOSE_PROJECT when overriding SITE_URL' "$BATS_TEST_TMPDIR/flags"
}

@test "an extra container sharing the tag prevents retagging" {
  mock_group
  run patch_image_group example:tag sha256:old first
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/tags" ]
  grep -F 'another container uses this image reference' "$BATS_TEST_TMPDIR/flags"
}

@test "an excluded container using an image alias prevents retagging" {
  mock_group
  SECOND_IMAGE_REF=docker.io/library/example:tag
  run patch_image_group example:tag sha256:old first
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/tags" ]
  grep -F 'another container uses this image reference' "$BATS_TEST_TMPDIR/flags"
}

@test "an excluded container using a different tag does not block retagging" {
  mock_group
  SECOND_IMAGE_REF=docker.io/library/example:other
  run patch_image_group example:tag sha256:old first
  [ "$status" -eq 0 ]
  grep -Fx 'tag sha256:new example:tag' "$BATS_TEST_TMPDIR/tags"
}

@test "digest-pinned images are left for manual handling" {
  mock_group
  run patch_image_group example@sha256:abc sha256:old first
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/tags" ]
  grep -F 'digest-pinned' "$BATS_TEST_TMPDIR/flags"
}

@test "rollback failures are explicitly reported" {
  mock_group
  compose_up() {
    if [ -e "$BATS_TEST_TMPDIR/failure" ]; then return 1; fi
    echo "$CSVC" >> "$BATS_TEST_TMPDIR/recreations"
  }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  grep -F 'rollback NOT VERIFIED' "$BATS_TEST_TMPDIR/flags"
}

@test "a tag moved since container creation is not overwritten" {
  mock_group
  docker() {
    if [ "$1 $2 $3" = 'image inspect example:tag' ]; then echo sha256:other; else return 1; fi
  }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  grep -F 'image tag differs from running image' "$BATS_TEST_TMPDIR/flags"
}

@test "changed Compose configuration prevents retagging" {
  mock_group
  compose_config_matches() { return 1; }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/tags" ]
  grep -F 'Compose configuration differs' "$BATS_TEST_TMPDIR/flags"
}

@test "Compose changes during rollback are not applied to containers" {
  mock_group
  compose_current_hash() {
    if [ -e "$BATS_TEST_TMPDIR/failure" ]; then echo changed; else echo fixture; fi
  }
  run patch_image_group example:tag sha256:old first second
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/recreations" | tr -d ' ')" = 2 ]
  grep -F 'rollback NOT VERIFIED' "$BATS_TEST_TMPDIR/flags"
}

@test "Dockerfile builds from the preserved local tag and keeps modified conffiles" {
  old="sha256:$(printf '%064d' 0)"
  docker() {
    case "$1 $2" in
      'image inspect')
        if [ "$3" = local/security-backup:brotli-test-1 ]; then
          echo "$old"
        elif [[ "$5" == *Architecture* ]]; then
          echo linux/amd64
        fi ;;
      'build --pull=false')
        for last in "$@"; do :; done
        cp "$last/Dockerfile" "$BATS_TEST_TMPDIR/Dockerfile"
        return 1 ;;
      *) return 1 ;;
    esac
  }
  run build_image "$old" local/security-patch:brotli-test-1 \
    local/security-backup:brotli-test-1 libbrotli1
  [ "$status" -ne 0 ]
  grep -Fx 'FROM local/security-backup:brotli-test-1' "$BATS_TEST_TMPDIR/Dockerfile"
  grep -Fx 'RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y -o Dpkg::Options::=--force-confold --no-install-recommends --only-upgrade libbrotli1' "$BATS_TEST_TMPDIR/Dockerfile"
}

@test "running container verification rejects missing target packages" {
  GROUP_PACKAGES=(libbrotli1 brotli)
  ROLLBACK_IMAGE=old
  WAIT_TRIES=1
  WAIT_SLEEP=0
  docker() {
    case "$1 $2" in
      'ps -q') echo container ;;
      'inspect container')
        case "$4" in
          '{{.Image}}') echo new ;;
          *) echo running/false/none ;;
        esac ;;
    esac
  }
  target_os() { echo 'debian bookworm'; }
  target_packages() { echo 'libbrotli1|1.0.9-2+deb12u1'; }
  binary_owner_ok() { :; }
  run wait_service project app new
  [ "$status" -ne 0 ]
}

@test "rollback verification rejects changed package state on the original image" {
  ROLLBACK_IMAGE=old
  ROLLBACK_OS='debian bookworm'
  ROLLBACK_SNAPSHOT='libbrotli1|1.0.9-2'
  WAIT_TRIES=1
  WAIT_SLEEP=0
  docker() {
    case "$1 $2" in
      'ps -q') echo container ;;
      'inspect container')
        case "$4" in
          '{{.Image}}') echo old ;;
          *) echo running/false/none ;;
        esac ;;
    esac
  }
  target_os() { echo 'debian bookworm'; }
  target_packages() { echo 'libbrotli1|1.0.9-2+deb12u1'; }
  binary_owner_ok() { :; }
  run wait_service project app old
  [ "$status" -ne 0 ]
}
