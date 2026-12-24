#!/usr/bin/env bats

setup() {
  script="$BATS_TEST_DIRNAME/../scripts/security/patch-php.sh"
  functions_file="$BATS_TEST_TMPDIR/patch-php-functions"

  awk '
    /^(upstream|branch|ver_ge|fixed_for|judge|is_ver|ubuntu_fixed_version|pkg_covers_all_cves|host_modphp_status|host_any_vulnerable|restarted_add|host_restart_php_services|host_mitigate_dirs|host_mitigate|host_sury_repo_present|host_sury_source_conflict|host_sury_source_available|host_write_sury_source|host_install_sury_keyring|host_add_repo|site_settles|compose_context_args|compose_recreate_service|compose_set|compose_up|wait_service|patch_image_group|do_host)\(\)/ {
      printing=1
      print
      if ($0 ~ /}[[:space:]]*(#.*)?$/) printing=0
      next
    }
    printing { print; if ($0 ~ /^}/) printing=0 }
  ' "$script" > "$functions_file"
  source "$functions_file"
  FIXED_VERSIONS="$(awk -F '"' '/^MIN_FIXED_VERSIONS=/ {print $2; exit}' "$script")"
}

@test "Surý apt source is signed and cannot overwrite an existing file" {
  source_file="$BATS_TEST_TMPDIR/php.sources"
  host_write_sury_source "$source_file" jammy
  grep -Fx 'URIs: https://packages.sury.org/php/' "$source_file"
  grep -Fx 'Suites: jammy' "$source_file"
  grep -Fx 'Signed-By: /usr/share/keyrings/debsuryorg-archive-keyring.gpg' "$source_file"
  run host_write_sury_source "$source_file" noble
  [ "$status" -ne 0 ]
  grep -Fx 'Suites: jammy' "$source_file"
}

@test "Surý source detection uses the active apt policy" {
  apt-cache() { printf '%s\n' ' 500 https://packages.sury.org/php jammy/main amd64 Packages'; }
  host_sury_repo_present
  apt-cache() { printf '%s\n' ' 500 http://archive.ubuntu.com/ubuntu jammy/main amd64 Packages'; }
  run host_sury_repo_present
  [ "$status" -ne 0 ]
}

@test "keyring download failure prevents package installation" {
  log() { :; }
  curl() { return 1; }
  dpkg() { touch "$BATS_TEST_TMPDIR/dpkg-called"; }
  run host_install_sury_keyring "$BATS_TEST_TMPDIR/keyring.gpg"
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/dpkg-called" ]
}

mock_sury_commands() {
  PKG=apt
  REPO_ADDED=''
  HELD=''
  REPO_CHECKS=0
  log() { :; }
  sed() {
    case "$*" in
      *VERSION_CODENAME*) printf '%s\n' "${MOCK_CODENAME:-jammy}" ;;
      *) printf '%s\n' ubuntu ;;
    esac
  }
  apt-get() { printf 'apt-get %s\n' "$*" >> "$BATS_TEST_TMPDIR/calls"; }
  host_sury_repo_present() {
    REPO_CHECKS=$((REPO_CHECKS + 1))
    [ "${MOCK_ACTIVE:-0}" = 1 ] || [ "$REPO_CHECKS" -gt 1 ]
  }
  host_sury_source_conflict() { [ "${MOCK_CONFLICT:-0}" = 1 ]; }
  host_sury_source_available() { return 0; }
  host_install_sury_keyring() { printf 'keyring %s\n' "$*" >> "$BATS_TEST_TMPDIR/calls"; }
  host_write_sury_source() { printf 'source %s\n' "$*" >> "$BATS_TEST_TMPDIR/calls"; }
  dpkg-query() { printf 'ii php8.5-cli\nii php-common\nii php-cli\n'; }
  apt-mark() { printf 'apt-mark %s\n' "$*" >> "$BATS_TEST_TMPDIR/calls"; }
}

@test "Surý fallback adds a signed source and holds generic packages" {
  mock_sury_commands
  host_add_repo
  [ "$REPO_ADDED" = packages.sury.org/php ]
  [ "$HELD" = 'php-cli ' ]
  grep -Fx 'keyring /usr/share/keyrings/debsuryorg-archive-keyring.gpg' "$BATS_TEST_TMPDIR/calls"
  grep -Fx 'apt-mark hold php-cli' "$BATS_TEST_TMPDIR/calls"
  grep -Fx 'source /etc/apt/sources.list.d/php-sury-php2shell.sources jammy' "$BATS_TEST_TMPDIR/calls"
}

@test "an enabled Surý repository is reused without installing or overwriting anything" {
  mock_sury_commands
  MOCK_ACTIVE=1
  host_add_repo
  [ -z "$REPO_ADDED" ]
  ! grep -Eq '^(keyring|source|apt-mark) ' "$BATS_TEST_TMPDIR/calls"
}

@test "inactive Surý configuration and unsupported Ubuntu are not overwritten" {
  mock_sury_commands
  MOCK_CONFLICT=1
  run host_add_repo
  [ "$status" -ne 0 ]
  ! grep -Eq '^(keyring|source|apt-mark) ' "$BATS_TEST_TMPDIR/calls"
  MOCK_CODENAME=focal
  run host_add_repo
  [ "$status" -ne 0 ]
  ! grep -Eq '^(keyring|source|apt-mark) ' "$BATS_TEST_TMPDIR/calls"
}

@test "repository setup stops if the keyring cannot be installed" {
  mock_sury_commands
  host_install_sury_keyring() { return 1; }
  run host_add_repo
  [ "$status" -ne 0 ]
  ! grep -Eq '^(source|apt-mark) ' "$BATS_TEST_TMPDIR/calls"
}

@test "versions below each fixed release are vulnerable" {
  for pair in '8.2.36 8.2.37' '8.3.37 8.3.38' '8.4.28 8.4.29' '8.5.13 8.5.14' '8.6.0 8.6.1'; do
    read -r old fixed <<< "$pair"
    [ "$(judge "$old")" = vulnerable ]
    [ "$(judge "$fixed")" = patched ]
  done
}

@test "Ubuntu php2shell backport is not treated as a mod_php CVE fix" {
  sed() { printf '%s\n' jammy; }
  [ "$(ubuntu_fixed_version php8.1 CVE-2026-109618)" = '8.1.2-1ubuntu2.28' ]
  [ -z "$(ubuntu_fixed_version php8.1 CVE-2026-151113)" ]
}

@test "backport verification requires the mod_php CVE fix" {
  pkg_ubuntu_fixed() { return 1; }
  pkg_has_cve_fix() { [ "$2" != CVE-2026-151113 ]; }
  run pkg_covers_all_cves php8.5-cli
  [ "$status" -ne 0 ]

  pkg_has_cve_fix() { return 0; }
  run pkg_covers_all_cves php8.5-cli
  [ "$status" -eq 0 ]
}

@test "mod_php package status uses the installed module version" {
  dpkg-query() { printf '%s\n' "$MODULE_VERSION"; }
  pkg_covers_all_cves() { return 1; }
  MODULE_VERSION='8.5.13-3+debsuryorg22.04.1+1'
  [ "$(host_modphp_status libapache2-mod-php8.5)" = "$MODULE_VERSION vulnerable libapache2-mod-php8.5" ]
  MODULE_VERSION='8.5.14-1+debsuryorg22.04.1+1'
  [ "$(host_modphp_status libapache2-mod-php8.5)" = "$MODULE_VERSION patched libapache2-mod-php8.5" ]
  MODULE_VERSION='invalid'
  [ "$(host_modphp_status libapache2-mod-php8.5)" = '? unknown no-version' ]
}

@test "an outdated mod_php package is vulnerable even with a patched CLI" {
  host_bin_status() { echo '8.5.14 patched php8.5-cli'; }
  host_modphp_pkgs() { echo libapache2-mod-php8.5; }
  dpkg-query() { printf '%s\n' "$MODULE_VERSION"; }
  pkg_covers_all_cves() { return 1; }
  MODULE_VERSION='8.5.13-3+debsuryorg22.04.1+1'
  run host_any_vulnerable /usr/bin/php8.5
  [ "$status" -eq 0 ]
  MODULE_VERSION='8.5.14-1+debsuryorg22.04.1+1'
  run host_any_vulnerable /usr/bin/php8.5
  [ "$status" -ne 0 ]
}

@test "host reporting checks mod_php even when no PHP CLI is installed" {
  if [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    skip "requires Bash 4+; see README for macOS setup"
  fi
  host_php_bins() { :; }
  host_modphp_pkgs() { echo libapache2-mod-php8.5; }
  host_pkg_versions() { :; }
  dpkg-query() { printf '%s\n' "$MODULE_VERSION"; }
  pkg_covers_all_cves() { return 1; }
  log() { :; }
  add() { summary+="$*"$'\n'; }
  flag() { add "$@"; }
  MODE=report
  RESTARTED=''
  summary=''
  MODULE_VERSION='8.5.13-3+debsuryorg22.04.1+1'
  do_host
  [[ "$summary" == *'libapache2-mod-php8.5 8.5.13-3+debsuryorg22.04.1+1 VULNERABLE'* ]]
  summary=''
  MODULE_VERSION='8.5.14-1+debsuryorg22.04.1+1'
  do_host
  [[ "$summary" == *'libapache2-mod-php8.5 8.5.14-1+debsuryorg22.04.1+1 PATCHED'* ]]
}

@test "Apache restart is recorded and restart failure is flagged" {
  host_php_pkgs() { echo libapache2-mod-php8.5; }
  log() { :; }
  flag() { failure="$*"; }
  systemctl() {
    case "$1" in
      list-units) return 0 ;;
      is-active) [ "$3" = apache2 ] ;;
      restart) [ "$2" = apache2 ] && [ "$restart_succeeds" = 1 ] ;;
      *) return 1 ;;
    esac
  }
  RESTARTED=''
  restart_succeeds=1
  failure=''
  host_restart_php_services
  [ "$RESTARTED" = apache2 ]
  restart_succeeds=0
  host_restart_php_services || true
  [ "$failure" = 'HOST  FAILED to restart apache2' ]
}

@test "mitigation fails for missing directories and failed writes" {
  log() { :; }
  RUN_ID=test
  INI_NAME=mitigation.ini
  INI_LINE='session.upload_progress.enabled = Off'
  run host_mitigate_dirs "$BATS_TEST_TMPDIR/missing"
  [ "$status" -ne 0 ]
  mkdir "$BATS_TEST_TMPDIR/ok" "$BATS_TEST_TMPDIR/fail"
  mkdir "$BATS_TEST_TMPDIR/fail/mitigation.ini"
  run host_mitigate_dirs "$BATS_TEST_TMPDIR/ok" "$BATS_TEST_TMPDIR/fail"
  [ "$status" -ne 0 ]
  grep -Fx "$INI_LINE" "$BATS_TEST_TMPDIR/ok/mitigation.ini"
}

@test "mitigation failure is reported rather than claimed as applied" {
  [ "${BASH_VERSINFO[0]}" -ge 4 ] || skip "requires Bash 4+"
  host_php_bins() { echo /usr/bin/php8.5; }
  host_modphp_pkgs() { :; }
  host_bin_status() { echo '8.5.13 vulnerable php8.5-cli'; }
  host_pkg_versions() { :; }
  host_mitigate() { return 1; }
  log() { :; }
  add() { summary+="$*"$'\n'; }
  flag() { add "$@"; }
  MODE=mitigate
  RESTARTED=''
  summary=''
  do_host
  [[ "$summary" == *'php2shell stop-gap FAILED'* ]]
  [[ "$summary" != *'stop-gap written'* ]]
}

@test "Remi FPM services are restarted" {
  log() { :; }
  flag() { :; }
  host_php_pkgs() { :; }
  systemctl() {
    case "$1" in
      list-units) echo 'php82-php-fpm.service loaded active running PHP' ;;
      restart) echo "$2" >> "$BATS_TEST_TMPDIR/restarts" ;;
    esac
  }
  RESTARTED=''
  host_restart_php_services
  grep -Fx php82-php-fpm.service "$BATS_TEST_TMPDIR/restarts"
}

@test "site status must match the baseline" {
  log() { :; }
  site_code() { echo 404; }
  SITE_TRIES=1
  SITE_SLEEP=0
  run site_settles project / 200
  [ "$status" -ne 0 ]
  run site_settles project / 404
  [ "$status" -eq 0 ]
}

@test "PHP Compose context still permits missing optional paths" {
  CPROJ=project
  CWD=''
  CCONFIG=''
  compose_set
  [ "${CARGS[*]}" = '-p project' ]

  CWD="$BATS_TEST_TMPDIR"
  CCONFIG="$BATS_TEST_TMPDIR/first.yml,,$BATS_TEST_TMPDIR/second.yml"
  compose_set
  [ "${CARGS[*]}" = "-p project --project-directory $CWD -f $BATS_TEST_TMPDIR/first.yml -f $BATS_TEST_TMPDIR/second.yml" ]
}

@test "compose failure is not retried without pull protection" {
  docker() { printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/compose"; return 1; }
  CARGS=(-p project)
  CSVC=web
  run compose_up
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/compose" | tr -d ' ')" = 1 ]
  grep -F -- '--pull never' "$BATS_TEST_TMPDIR/compose"
}

@test "service verification rejects a different image with the same PHP version" {
  log() { :; }
  sleep() { :; }
  ctr_php_version() { echo 8.5.14; }
  docker() {
    case "$1 $2" in
      'ps -q') echo container ;;
      'inspect container')
        case "$4" in
          '{{.Image}}') echo sha256:other ;;
          *) echo running/false/none ;;
        esac ;;
    esac
  }
  WAIT_TRIES=1
  WAIT_SLEEP=0
  run wait_service project web 8.5.14 sha256:original
  [ "$status" -ne 0 ]
  run wait_service project web 8.5.14 sha256:other
  [ "$status" -eq 0 ]
}

@test "digest-pinned containers are reported for manual updates" {
  flag() { echo "$*" >> "$BATS_TEST_TMPDIR/flags"; }
  run patch_image_group 'example@sha256:abc' old container
  [ "$status" -ne 0 ]
  grep -F 'MANUAL: digest-pinned' "$BATS_TEST_TMPDIR/flags"
}

mock_container_patch() {
  log() { :; }
  flag() { echo "$*" >> "$BATS_TEST_TMPDIR/flags"; }
  add() { echo "$*" >> "$BATS_TEST_TMPDIR/summary"; }
  free_kb_ok() { :; }
  backup_name() { echo backup; }
  docker() {
    case "$1 $2" in
      'image inspect') echo new ;;
      'pull -q'|'tag old'|'tag new') return 0 ;;
      *) return 1 ;;
    esac
  }
  img_php_version() { case "$1" in old) echo 8.5.13 ;; *) echo 8.5.14 ;; esac; }
  app_versions() { echo ESPOCRM_VERSION=10.1.6; }
  cx() { return 1; }
  compose_info() {
    [ ! -e "$BATS_TEST_TMPDIR/recreated" ] || return 1
    CPROJ=project; CSVC=web; CWD=/project; CCONFIG=/project/compose.yml
    compose_set
  }
  compose_up() {
    echo "$CPROJ $CSVC $CWD $CCONFIG" >> "$BATS_TEST_TMPDIR/compose"
    if [ ! -e "$BATS_TEST_TMPDIR/recreated" ]; then
      touch "$BATS_TEST_TMPDIR/recreated"
      return 1
    fi
    [ "${ROLLBACK_FAIL:-0}" = 0 ]
  }
  wait_service() { :; }
  web_reload() { :; }
  site_code() { echo 200; }
  site_settles() { SITE_AFTER="$3"; return 0; }
  SITE_PROBE_PATH=''
  SITE_AFTER=''
  RUN_ID=test
  REBUILD=0
}

@test "failed recreation uses saved Compose context and verifies rollback" {
  mock_container_patch
  run patch_image_group example:tag old container
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/compose" | tr -d ' ')" = 2 ]
  grep -Fx 'project web /project /project/compose.yml' "$BATS_TEST_TMPDIR/compose"
  grep -F 'original services restored and verified' "$BATS_TEST_TMPDIR/flags"
}

@test "failed rollback is not reported as restored" {
  mock_container_patch
  ROLLBACK_FAIL=1
  run patch_image_group example:tag old container
  [ "$status" -ne 0 ]
  grep -F 'rollback NOT VERIFIED' "$BATS_TEST_TMPDIR/flags"
}

@test "EspoCRM API failure prevents recreation" {
  mock_container_patch
  site_code() { [ "${2:-/}" = /api/v1/I18n ] && echo 500 || echo 200; }
  run patch_image_group example:tag old container
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/compose" ]
  grep -F 'EspoCRM API baseline failed' "$BATS_TEST_TMPDIR/flags"
}

@test "EspoCRM API regression triggers verified rollback" {
  mock_container_patch
  compose_up() { echo "$CSVC" >> "$BATS_TEST_TMPDIR/compose"; }
  site_settles() {
    if [ "$2" = /api/v1/I18n ] && [ ! -e "$BATS_TEST_TMPDIR/api-failed" ]; then
      touch "$BATS_TEST_TMPDIR/api-failed"
      return 1
    fi
    SITE_AFTER="$3"
  }
  run patch_image_group example:tag old container
  [ "$status" -ne 0 ]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/compose" | tr -d ' ')" = 2 ]
  grep -F 'original services restored and verified' "$BATS_TEST_TMPDIR/flags"
}

@test "preflight failure does not retag or recreate any container" {
  mock_container_patch
  docker() { echo "$*" >> "$BATS_TEST_TMPDIR/docker"; return 0; }
  site_code() { echo 500; }
  run patch_image_group example:tag old container
  [ "$status" -ne 0 ]
  [ ! -e "$BATS_TEST_TMPDIR/docker" ]
  [ ! -e "$BATS_TEST_TMPDIR/compose" ]
}
