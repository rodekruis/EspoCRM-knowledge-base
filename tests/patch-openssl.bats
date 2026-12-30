#!/usr/bin/env bats

setup() {
  source "$BATS_TEST_DIRNAME/../scripts/security/patch-openssl.sh"
}

@test "OpenSSL Debian and Ubuntu backports meet the CVE-2025-15467 floor" {
  [ "$(package_status debian bookworm '3.0.18-1~deb12u1')" = vulnerable ]
  [ "$(package_status debian bookworm '3.0.18-1~deb12u2')" = patched ]
  [ "$(package_status debian trixie '3.5.4-1~deb13u2')" = patched ]
  [ "$(package_status ubuntu jammy '3.0.2-0ubuntu1.20')" = vulnerable ]
  [ "$(package_status ubuntu jammy '3.0.2-0ubuntu1.21')" = patched ]
}

@test "OpenSSL upstream fixes are checked per release branch" {
  [ "$(package_status other other '3.0.18-1')" = vulnerable ]
  [ "$(package_status other other '3.0.19-1')" = patched ]
  [ "$(package_status other other '3.5.4-1')" = vulnerable ]
  [ "$(package_status other other '3.5.5-1')" = patched ]
  [ "$(package_status other other '3.6.0-1')" = vulnerable ]
  [ "$(package_status other other '3.6.1-1')" = patched ]
}

@test "unaffected legacy OpenSSL is distinguished from unknown branches" {
  [ "$(package_status other other '1.1.1w-1')" = patched ]
  [ "$(package_status other other '4.0.0-1')" = unknown ]
  [ "$(package_status debian bookworm 'not-a-version')" = unknown ]
}
