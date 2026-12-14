#!/usr/bin/env bats
# Decision/transport tests with a minimal stand-in for EspoCRM's config reader.

setup() {
  diagnostic="$BATS_TEST_DIRNAME/../scripts/security/mfa-enforced-diag.sh"
  work="$BATS_TEST_TMPDIR"
  mkdir -p "$work/app/vendor" "$work/app/data" "$work/bin"
  cat > "$work/app/vendor/autoload.php" <<'PHP'
<?php
namespace Espo\Core\Utils\Config {
    class ConfigFileManager {}
}
namespace Espo\Core\Utils {
    class Config {
        private array $data;
        public function __construct($manager) {
            $this->data = require 'data/config.php';
        }
        public function get(string $key) {
            $value = $this->data;
            foreach (explode('.', $key) as $part) {
                if (!is_array($value) || !array_key_exists($part, $value)) {
                    return null;
                }
                $value = $value[$part];
            }
            return $value;
        }
    }
}
PHP
  write_config '{}'
}

write_config() {
  php -r '
    $base = [
        "version" => "10.0.12", "database" => ["platform" => "Mysql"],
        "passwordRecoveryDisabled" => false, "auth2FA" => true,
        "auth2FAForced" => false, "auth2FAMethodList" => ["Totp"],
        "auth2FAInPortal" => false, "authenticationMethod" => "Espo",
        "oidcFallback" => true,
    ];
    $overrides = json_decode($argv[2], true, 512, JSON_THROW_ON_ERROR);
    file_put_contents($argv[1], "<?php return " . var_export(array_replace($base, $overrides), true) . ";");
  ' "$work/app/data/config.php" "$1"
}

assert_result() {
  [ "$status" -eq "$1" ]
  grep -qx "STATUS=$2" <<< "$output"
}

check() {
  write_config "$3"
  run bash "$diagnostic" --local --root "$work/app"
  assert_result "$1" "$2"
}

@test "9.3 fix boundary distinguishes unpatched and fixed versions" {
  check 1 ACTION_REQUIRED '{"version":"9.3.11"}'
  check 0 FIXED '{"version":"9.3.12"}'
}

@test "10.0 fix boundary distinguishes unpatched and fixed versions" {
  check 1 ACTION_REQUIRED '{"version":"10.0.12"}'
  check 0 FIXED '{"version":"10.0.13"}'
}

@test "10.1 fix boundary distinguishes unpatched and fixed versions" {
  check 1 ACTION_REQUIRED '{"version":"10.1.5"}'
  check 0 FIXED '{"version":"10.1.6"}'
}

@test "patch versions are compared numerically" {
  check 0 FIXED '{"version":"10.1.10"}'
}

@test "unrecognized release lines are unknown" {
  check 2 UNKNOWN '{"version":"10.2.0"}'
}

@test "prerelease versions are unknown" {
  check 2 UNKNOWN '{"version":"10.1.6-rc.1"}'
}

@test "missing versions are unknown" {
  check 2 UNKNOWN '{"version":null}'
}

@test "PostgreSQL mitigates even with an unknown version" {
  check 0 MITIGATED '{"database":{"platform":"Postgresql"},"version":null}'
}

@test "globally disabled recovery mitigates even with an unknown database" {
  check 0 MITIGATED '{"passwordRecoveryDisabled":true,"database":null}'
}

@test "partial recovery restrictions do not establish global protection" {
  check 1 ACTION_REQUIRED '{"passwordRecoveryForAdminDisabled":true,"passwordRecoveryForInternalUsersDisabled":true,"passwordRecoveryNoExposure":true}'
}

@test "non-boolean recovery flags are unknown" {
  check 2 UNKNOWN '{"passwordRecoveryDisabled":"true"}'
}

@test "missing database settings are unknown" {
  check 2 UNKNOWN '{"database":null}'
}

@test "missing enforcement flags are unknown" {
  check 2 UNKNOWN '{"auth2FAForced":null}'
}

@test "enforced MFA policy requires enrollment verification" {
  check 2 UNKNOWN '{"auth2FAForced":true}'
}

@test "forced MFA without enabled MFA is not protection" {
  check 1 ACTION_REQUIRED '{"auth2FAForced":true,"auth2FA":false}'
}

@test "forced MFA without allowed methods is not protection" {
  check 1 ACTION_REQUIRED '{"auth2FAForced":true,"auth2FAMethodList":[]}'
}

@test "OIDC without fallback requires login-exception verification" {
  check 2 UNKNOWN '{"authenticationMethod":"Oidc","oidcFallback":false}'
}

@test "OIDC with password fallback requires action" {
  check 1 ACTION_REQUIRED '{"authenticationMethod":"Oidc","oidcFallback":true}'
}

@test "sh invocation re-executes under Bash" {
  run sh "$diagnostic" --local --root "$work/app"
  assert_result 1 ACTION_REQUIRED
}

@test "broken config reports unknown without leaking output or exception details" {
  cat > "$work/app/data/config.php" <<'PHP'
<?php
echo 'secret-canary';
throw new RuntimeException('secret-canary');
PHP
  run bash "$diagnostic" --local --root "$work/app"
  assert_result 2 UNKNOWN
  [[ "$output" != *secret-canary* ]]
}

@test "Docker forwards the requested container and PHP arguments" {
  cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == exec && "$2" == -i && "$3" == custom-espo && "$4" == php ]]
shift 4
exec php "$@"
SH
  chmod +x "$work/bin/docker"
  run env PATH="$work/bin:$PATH" bash "$diagnostic" --container custom-espo --root "$work/app"
  assert_result 1 ACTION_REQUIRED
}

@test "Docker transport failures report unknown rather than application exposure" {
  cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
echo 'Container unavailable' >&2
exit 1
SH
  chmod +x "$work/bin/docker"
  run env PATH="$work/bin:$PATH" bash "$diagnostic" --container espocrm
  assert_result 2 UNKNOWN
}

@test "automatic mode selects the running default Docker container" {
  cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1" == inspect && "$4" == espocrm ]]; then
  echo true
else
  [[ "$1" == exec && "$2" == -i && "$3" == espocrm ]]
  echo STATUS=FIXED
fi
SH
  chmod +x "$work/bin/docker"
  run env PATH="$work/bin:$PATH" bash "$diagnostic"
  assert_result 0 FIXED
}

@test "local mode discovers a versioned native installation" {
  write_config '{"version":"9.3.4"}'
  mkdir -p "$work/native"
  mv "$work/app" "$work/native/EspoCRM-9.3.4"
  run bash "$diagnostic" --local --root "$work/native"
  assert_result 1 ACTION_REQUIRED
  grep -qx VERSION=9.3.4 <<< "$output"
}

@test "native discovery rejects multiple versioned installations" {
  mkdir -p "$work/native"
  cp -R "$work/app" "$work/native/EspoCRM-9.3.4"
  cp -R "$work/app" "$work/native/EspoCRM-9.3.12"
  run bash "$diagnostic" --local --root "$work/native"
  assert_result 2 UNKNOWN
  [[ "$output" == *"Multiple native installations found"* ]]
}

@test "an explicit native root selects one of multiple installations" {
  mkdir -p "$work/native"
  cp -R "$work/app" "$work/native/EspoCRM-9.3.4"
  cp -R "$work/app" "$work/native/EspoCRM-9.3.12"
  run bash "$diagnostic" --local --root "$work/native/EspoCRM-9.3.4"
  assert_result 1 ACTION_REQUIRED
}

@test "native discovery deduplicates symlinks to the same installation" {
  mkdir -p "$work/native"
  mv "$work/app" "$work/native/EspoCRM-9.3.4"
  ln -s "$work/native/EspoCRM-9.3.4" "$work/native/EspoCRM-current"
  run bash "$diagnostic" --local --root "$work/native"
  assert_result 1 ACTION_REQUIRED
}

@test "missing native installations report unknown" {
  run bash "$diagnostic" --local --root "$work/missing"
  assert_result 2 UNKNOWN
  [[ "$output" == *"No native installation found"* ]]
}

@test "missing root argument reports unknown" {
  run bash "$diagnostic" --root
  assert_result 2 UNKNOWN
}
