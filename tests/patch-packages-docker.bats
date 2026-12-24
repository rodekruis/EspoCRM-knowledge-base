#!/usr/bin/env bats

setup() {
  fixture_owned=0
  [ "${RUN_DOCKER_TESTS:-0}" = 1 ] || skip "set RUN_DOCKER_TESTS=1 to run the isolated Docker integration test"
  command -v docker >/dev/null
  docker info >/dev/null
  docker image inspect python:3.11-slim >/dev/null 2>&1 ||
    skip "the local python:3.11-slim image is required"
  source "$BATS_TEST_DIRNAME/../scripts/security/patch-openssl.sh"
  nonce="$(date +%s)-$$-$BATS_TEST_NUMBER"
  project="espopatch-test-$nonce"
  ref="espopatch-test-$nonce:original"
  RUN_ID="$nonce"
  backup="local/security-backup:openssl-${RUN_ID}-1"
  patched="local/security-patch:openssl-${RUN_ID}-1"
  compose="$BATS_TEST_TMPDIR/compose.yml"
  for image in "$ref" "$backup" "$patched"; do
    if docker image inspect "$image" >/dev/null 2>&1; then
      echo "Fixture image already exists: $image" >&2
      return 1
    fi
  done
  existing="$(docker ps -aq --filter "label=com.docker.compose.project=$project")" || return 1
  if [ -n "$existing" ]; then
    echo "Fixture Compose project already exists: $project" >&2
    return 1
  fi
  fixture_owned=1
  cat > "$compose" <<EOF
services:
  app:
    image: $ref
    command: ["sleep", "infinity"]
  daemon:
    image: $ref
    command: ["sleep", "infinity"]
  front:
    image: python:3.11-slim
    command: ["python", "-m", "http.server", "--bind", "0.0.0.0", "8000"]
    ports:
      - "127.0.0.1::8000"
EOF
}

teardown() {
  [ "${fixture_owned:-0}" = 1 ] || return 0
  docker compose -p "$project" -f "$compose" down --remove-orphans
  for image in "$ref" "$backup" "$patched"; do
    if docker image inspect "$image" >/dev/null 2>&1; then docker image rm "$image"; fi
  done
}

prepare_fixture() {
  docker tag python:3.11-slim "$ref"
  old="$(docker image inspect "$ref" -f '{{.Id}}')"
  docker compose -p "$project" -f "$compose" up -d --pull never
  app="$(docker compose -p "$project" -f "$compose" ps -q app)"
  daemon="$(docker compose -p "$project" -f "$compose" ps -q daemon)"
  SITE_URL=''
  COMPOSE_PROJECT=''
  CHECK_ESPO_API=0
  WAIT_TRIES=10
  WAIT_SLEEP=1
  GROUP_SEQUENCE=0
  SUMMARY=(); NEED_ACTION=0; ROLLBACK_IMAGE=''
  snapshot="$(target_packages "$app")"
  os_text="$(target_os "$app")"
  read -r os codename <<< "$os_text"
  inspect_packages "$os" "$codename" "$snapshot"
  GROUP_PACKAGES=("${PACKAGE_NAMES[@]}")
  [ "${#GROUP_PACKAGES[@]}" -gt 0 ]
  for i in 1 2 3 4 5; do
    select_project_site "$project" >/dev/null 2>&1 && break
    sleep 1
  done
  select_project_site "$project"
  [ "$(http_code /)" = 200 ]
}

@test "fixture setup refuses to claim an existing image" {
  fixture_owned=0
  docker() {
    case "${1:-} ${2:-}" in
      'info '| 'image inspect') return 0 ;;
      *) echo "$*" >> "$BATS_TEST_TMPDIR/unexpected-docker"; return 1 ;;
    esac
  }
  attempt_setup() {
    fixture_owned=0
    if setup; then return 99; fi
    [ "$fixture_owned" = 0 ] || return 98
    return 7
  }
  run attempt_setup
  [ "$status" -eq 7 ]
  [[ "$output" == *'Fixture image already exists:'* ]]
  [ ! -e "$BATS_TEST_TMPDIR/unexpected-docker" ]
}

@test "each standalone script runs from a file and from standard input" {
  for component in brotli nginx openssl; do
    script="$(cd "$BATS_TEST_DIRNAME/../scripts/security" && pwd)/patch-$component.sh"
    for mode in report apply mitigate; do
      run docker run --rm --network none --entrypoint sh \
        --mount "type=bind,source=$script,target=/patch.sh,readonly" \
        -e "MODE=$mode" -e SKIP_HOST=1 -e LOG_FILE=/tmp/patch.log \
        python:3.11-slim /patch.sh
      [ "$status" -eq 0 ]
      [[ "$output" == *"=== $component SUMMARY mode=$mode ==="* ]]
    done
    run docker run --rm -i --network none --entrypoint bash \
      -e MODE=report -e SKIP_HOST=1 -e LOG_FILE=/tmp/patch.log \
      python:3.11-slim -s < "$script"
    [ "$status" -eq 0 ]
    [[ "$output" == *"=== $component SUMMARY mode=report ==="* ]]
  done
}

@test "the standalone PHP patcher runs from a file and standard input" {
  script="$(cd "$BATS_TEST_DIRNAME/../scripts/security" && pwd)/patch-php.sh"
  run docker run --rm --network none --entrypoint sh \
    --mount "type=bind,source=$script,target=/patch.sh,readonly" \
    -e MODE=report -e SKIP_HOST=1 -e LOG_FILE=/tmp/patch.log \
    python:3.11-slim /patch.sh
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== php2shell SUMMARY"* ]]

  run docker run --rm -i --network none --entrypoint bash \
    -e MODE=report -e SKIP_HOST=1 -e LOG_FILE=/tmp/patch.log \
    python:3.11-slim -s < "$script"
  [ "$status" -eq 0 ]
  [[ "$output" == *"=== php2shell SUMMARY"* ]]
}

@test "PHP shared Compose operations recreate an isolated service without pulling" {
  prepare_fixture
  functions_file="$BATS_TEST_TMPDIR/php-compose-functions"
  awk '
    /^(compose_context_args|compose_recreate_service|compose_set|compose_up)\(\)/ {
      printing=1
      print
      if ($0 ~ /}[[:space:]]*(#.*)?$/) printing=0
      next
    }
    printing { print; if ($0 ~ /^}/) printing=0 }
  ' "$BATS_TEST_DIRNAME/../scripts/security/patch-php.sh" > "$functions_file"
  source "$functions_file"
  CPROJ="$project"
  CSVC=app
  CWD="$BATS_TEST_TMPDIR"
  CCONFIG="$compose"
  compose_set
  compose_up
  recreated="$(docker compose -p "$project" -f "$compose" ps -q app)"
  [ -n "$recreated" ]
  [ "$recreated" != "$app" ]
  [ "$(docker inspect "$recreated" -f '{{.Image}}')" = "$old" ]
  [ "$(docker compose -p "$project" -f "$compose" ps -q daemon)" = "$daemon" ]
}

@test "a stopped container with an equivalent image reference prevents retagging" {
  docker tag python:3.11-slim "$ref"
  old="$(docker image inspect "$ref" -f '{{.Id}}')"
  cat > "$compose" <<EOF
services:
  app:
    image: $ref
    command: ["sleep", "infinity"]
  daemon:
    image: docker.io/library/$ref
    command: ["sleep", "infinity"]
EOF
  docker compose -p "$project" -f "$compose" up -d --pull never
  app="$(docker compose -p "$project" -f "$compose" ps -q app)"
  daemon="$(docker compose -p "$project" -f "$compose" ps -q daemon)"
  docker compose -p "$project" -f "$compose" stop daemon
  [ "$(docker inspect "$app" -f '{{.Config.Image}}')" = "$ref" ]
  [ "$(docker inspect "$daemon" -f '{{.Config.Image}}')" = "docker.io/library/$ref" ]
  flag() { echo "$*"; }
  run patch_image_group "$ref" "$old" "$app"
  [ "$status" -ne 0 ]
  [[ "$output" == *'another container uses this image reference'* ]]
  [ "$(docker image inspect "$ref" -f '{{.Id}}')" = "$old" ]
  [ "$(docker compose -p "$project" -f "$compose" ps -q app)" = "$app" ]
  ! docker image inspect "$backup" >/dev/null 2>&1
}

@test "real image build and failed two-service rollout restore the original image" {
  prepare_fixture
  site_verified() {
    [ "$(http_code /)" = 200 ] || return 1
    if [ ! -e "$BATS_TEST_TMPDIR/first-check" ]; then
      touch "$BATS_TEST_TMPDIR/first-check"; return 0
    fi
    if [ ! -e "$BATS_TEST_TMPDIR/failure" ]; then
      touch "$BATS_TEST_TMPDIR/failure"; return 1
    fi
    return 0
  }
  run patch_image_group "$ref" "$old" "$app" "$daemon"
  [ "$status" -ne 0 ]
  [ -e "$BATS_TEST_TMPDIR/failure" ]
  [[ "$output" == *'restoring original image'* ]]
  [ "$(docker image inspect "$ref" -f '{{.Id}}')" = "$old" ]
  for service in app daemon; do
    id="$(docker compose -p "$project" -f "$compose" ps -q "$service")"
    [ "$(docker inspect "$id" -f '{{.Image}}')" = "$old" ]
    [ "$(docker inspect "$id" -f '{{.State.Running}}')" = true ]
  done
  [ "$(http_code /)" = 200 ]
}

@test "SIGTERM during a real rollout restores the original image and affected service" {
  prepare_fixture
  site_verified() {
    [ "$(http_code /)" = 200 ] || return 1
    if [ ! -e "$BATS_TEST_TMPDIR/signal-sent" ]; then
      touch "$BATS_TEST_TMPDIR/signal-sent"
      kill -TERM "$BASHPID"
    fi
    return 0
  }
  run patch_image_group "$ref" "$old" "$app" "$daemon"
  [ "$status" -eq 143 ]
  [[ "$output" == *'received TERM during rollout'* ]]
  [[ "$output" == *'original services restored and verified'* ]]
  [ "$(docker image inspect "$ref" -f '{{.Id}}')" = "$old" ]
  for service in app daemon; do
    id="$(docker compose -p "$project" -f "$compose" ps -q "$service")"
    [ "$(docker inspect "$id" -f '{{.Image}}')" = "$old" ]
    [ "$(docker inspect "$id" -f '{{.State.Running}}')" = true ]
  done
  [ "$(docker compose -p "$project" -f "$compose" ps -q daemon)" = "$daemon" ]
  [ "$(http_code /)" = 200 ]
}

@test "real image build deploys both services and retains the original image" {
  prepare_fixture
  run patch_image_group "docker.io/library/$ref" "$old" "$app" "$daemon"
  [ "$status" -eq 0 ]
  new="$(docker image inspect "$ref" -f '{{.Id}}')"
  [ "$new" != "$old" ]
  [ "$(docker image inspect "$backup" -f '{{.Id}}')" = "$old" ]
  for service in app daemon; do
    id="$(docker compose -p "$project" -f "$compose" ps -q "$service")"
    [ "$(docker inspect "$id" -f '{{.Image}}')" = "$new" ]
    [ "$(docker inspect "$id" -f '{{.State.Running}}')" = true ]
  done
  [ "$(http_code /)" = 200 ]
}

@test "Compose environment drift prevents any image or container change" {
  prepare_fixture
  cat > "$compose" <<EOF
services:
  app:
    image: $ref
    command: ["sleep", "infinity"]
    environment:
      ESPOCRM_DATABASE_HOST: changed.invalid
  daemon:
    image: $ref
    command: ["sleep", "infinity"]
  front:
    image: python:3.11-slim
    command: ["python", "-m", "http.server", "--bind", "0.0.0.0", "8000"]
    ports:
      - "127.0.0.1::8000"
EOF
  compose_info "$app"
  run compose_config_matches "$app"
  [ "$status" -ne 0 ]
  run patch_image_group "$ref" "$old" "$app" "$daemon"
  [ "$status" -ne 0 ]
  [ "$(docker image inspect "$ref" -f '{{.Id}}')" = "$old" ]
  [ "$(docker compose -p "$project" -f "$compose" ps -q app)" = "$app" ]
  ! docker image inspect "$backup" >/dev/null 2>&1
}
