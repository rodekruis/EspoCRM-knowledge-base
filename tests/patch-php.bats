#!/usr/bin/env bats

setup() {
  script="$BATS_TEST_DIRNAME/../scripts/security/patch-php.sh"
  functions_file="$BATS_TEST_TMPDIR/patch-php-functions"

  awk '
    /^(upstream|branch|ver_ge|fixed_for|judge|is_ver|ubuntu_fixed_version|pkg_covers_all_cves|host_modphp_status|host_any_vulnerable|restarted_add|host_restart_php_services|host_sury_repo_present|host_sury_source_conflict|host_sury_source_available|host_write_sury_source|host_install_sury_keyring|host_add_repo|do_host)\(\)/ {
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
  host_restart_php_services
  [ "$failure" = 'HOST  FAILED to restart apache2' ]
}
