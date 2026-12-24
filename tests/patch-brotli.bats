#!/usr/bin/env bats

setup() {
  source "$BATS_TEST_DIRNAME/../scripts/security/patch-brotli.sh"
  log() { :; }
}

@test "Debian and Ubuntu Brotli backports use their full package versions" {
  [ "$(package_status debian bookworm '1.0.9-2')" = vulnerable ]
  [ "$(package_status debian bookworm '1.0.9-2+deb12u1')" = patched ]
  [ "$(package_status ubuntu noble '1.1.0-2ubuntu0.0')" = vulnerable ]
  [ "$(package_status ubuntu noble '1.1.0-2ubuntu0.1')" = patched ]
}

@test "upstream Brotli fixes are branch-specific" {
  [ "$(package_status other other '1.0.9-1')" = vulnerable ]
  [ "$(package_status other other '1.0.10-1')" = patched ]
  [ "$(package_status other other '1.1.0-1')" = vulnerable ]
  [ "$(package_status other other '1.1.1-1')" = patched ]
  [ "$(package_status other other '1.2.0-1')" = vulnerable ]
  [ "$(package_status other other '1.2.1-1')" = patched ]
}

@test "host apply upgrades installed packages and flags other library users" {
  MODE=apply
  SUMMARY=(); NEED_ACTION=0
  target_os() { echo 'debian bookworm'; }
  target_packages() {
    if [ -e "$BATS_TEST_TMPDIR/upgraded" ]; then
      echo 'libbrotli1|1.0.9-2+deb12u1'
    else
      echo 'libbrotli1|1.0.9-2'
    fi
  }
  binary_owner_ok() { :; }
  apt-get() {
    echo "$*" >> "$BATS_TEST_TMPDIR/apt"
    [[ " $* " != *' install '* ]] || touch "$BATS_TEST_TMPDIR/upgraded"
  }
  host_restart_services() { :; }
  host_check_running() { flag 'HOST  ACTION: restart other processes'; }
  do_host
  [ -e "$BATS_TEST_TMPDIR/upgraded" ]
  grep -F -- '--only-upgrade libbrotli1' "$BATS_TEST_TMPDIR/apt"
  [ "$NEED_ACTION" = 1 ]
  [[ "${SUMMARY[*]}" == *'restart other processes'* ]]
}

@test "mitigate mode reports vulnerable packages without modifying the host" {
  MODE=mitigate
  SUMMARY=(); NEED_ACTION=0
  target_os() { echo 'debian bookworm'; }
  target_packages() { echo 'libbrotli1|1.0.9-2'; }
  binary_owner_ok() { :; }
  apt-get() { touch "$BATS_TEST_TMPDIR/apt-called"; }
  do_host
  [ "$NEED_ACTION" = 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/apt-called" ]
}

@test "report does not call apt for a vulnerable host" {
  MODE=report
  SUMMARY=(); NEED_ACTION=0
  target_os() { echo 'debian bookworm'; }
  target_packages() { echo 'libbrotli1|1.0.9-2'; }
  binary_owner_ok() { :; }
  apt-get() { touch "$BATS_TEST_TMPDIR/apt-called"; }
  do_host
  [ "$NEED_ACTION" = 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/apt-called" ]
}
