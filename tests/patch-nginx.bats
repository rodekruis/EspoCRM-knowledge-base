#!/usr/bin/env bats

setup() {
  source "$BATS_TEST_DIRNAME/../scripts/security/patch-nginx.sh"
}

@test "Debian nginx requires the newer HTTP/2 backport as well as the rewrite fix" {
  [ "$(package_status debian bookworm '1.22.1-9+deb12u7')" = vulnerable ]
  [ "$(package_status debian bookworm '1.22.1-9+deb12u11')" = patched ]
  [ "$(package_status debian trixie '1.26.3-3+deb13u10')" = vulnerable ]
  [ "$(package_status debian trixie '1.26.3-3+deb13u11')" = patched ]
}

@test "nginx stable fix does not falsely accept an older mainline build" {
  [ "$(package_status other other '1.30.7-1')" = patched ]
  [ "$(package_status other other '1.31.8-1')" = vulnerable ]
  [ "$(package_status debian bookworm '1.31.8-1~bookworm')" = vulnerable ]
  [ "$(package_status other other '1.31.9-1')" = patched ]
}

@test "Ubuntu nginx backports are checked independently of upstream version" {
  [ "$(package_status ubuntu noble '1.24.0-2ubuntu7.8')" = vulnerable ]
  [ "$(package_status ubuntu noble '1.24.0-2ubuntu7.20')" = patched ]
}

@test "an unmanaged nginx executable is not accepted" {
  run_target() {
    case "$2" in
      sh) echo /usr/local/sbin/nginx ;;
      readlink) echo /usr/local/sbin/nginx ;;
      dpkg-query) return 1 ;;
    esac
  }
  run binary_owner_ok host
  [ "$status" -ne 0 ]
}
