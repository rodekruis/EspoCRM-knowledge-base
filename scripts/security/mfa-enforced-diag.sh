#!/usr/bin/env bash
# Read-only password-recovery advisory triage, suitable for Azure RunShellScript.
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
set -euo pipefail

usage() {
  cat <<'HELP'
Usage: bash mfa-enforced-diag.sh [--container NAME | --local] [--root PATH]

Defaults: use the running espocrm container, otherwise detect a native install
in /var/www/espocrm, /var/www/espocrm/EspoCRM-* or /var/www/html.
--local uses the VM's PHP CLI. Its --root can be the application root or a
directory containing one EspoCRM-* installation. Multiple matches need an
explicit application root. Container roots default to /var/www/html.
--root without --local retains container mode; use --local for native paths.

Exit codes: 0 FIXED/MITIGATED; 1 ACTION_REQUIRED; 2 UNKNOWN/diagnostic error.
Only allowlisted settings are printed. No database queries or changes are made.
HELP
}

unknown() {
  printf 'STATUS=UNKNOWN\nACTION=Investigate immediately; protection is not established.\nERROR=%s\n' "$1" >&2
  exit 2
}

container=espocrm
root=
mode=auto
mode_set=false
while (($#)); do
  case "$1" in
    --container)
      (($# >= 2)) && [[ -n "$2" && "$2" != -* ]] || unknown "--container requires a name"
      [[ "$mode_set" == false ]] || unknown "Choose --container or --local only once"
      container=$2; mode=container; mode_set=true; shift 2 ;;
    --local)
      [[ "$mode_set" == false ]] || unknown "Choose --container or --local only once"
      mode=local; mode_set=true; shift ;;
    --root)
      (($# >= 2)) && [[ "$2" == /* ]] || unknown "--root requires an absolute path"
      root=$2; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) unknown "Unrecognized option; use --help" ;;
  esac
done

if [[ "$mode" == auto ]]; then
  if [[ -n "$root" ]]; then
    mode=container
  elif command -v docker >/dev/null 2>&1 &&
      [[ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null)" == true ]]; then
    mode=container
  else
    mode=local
  fi
fi

if [[ "$mode" == container ]]; then
  command -v docker >/dev/null 2>&1 || unknown "Docker CLI not found"
  root=${root:-/var/www/html}
  runner=(docker exec -i "$container" php)
else
  bases=("${root:-/var/www/espocrm}")
  if [[ -z "$root" ]]; then
    bases+=(/var/www/html)
  fi
  roots=()
  for base in "${bases[@]}"; do
    # An explicit application root selects that installation, not its siblings.
    candidates=("$base")
    if [[ ! -f "$base/data/config.php" ]]; then
      candidates+=("$base"/EspoCRM-*)
    fi
    for candidate in "${candidates[@]}"; do
      [[ -f "$candidate/data/config.php" ]] || continue
      resolved=$(cd -- "$candidate" && pwd -P) || unknown "Cannot resolve native application root"
      duplicate=false
      for existing in "${roots[@]-}"; do
        [[ "$existing" != "$resolved" ]] || duplicate=true
      done
      if [[ "$duplicate" == false ]]; then
        roots+=("$resolved")
      fi
    done
  done
  ((${#roots[@]} > 0)) || unknown "No native installation found; use --local --root /path/to/EspoCRM"
  ((${#roots[@]} == 1)) || unknown "Multiple native installations found; select one with --local --root"
  root=${roots[0]}
  command -v php >/dev/null 2>&1 || unknown "PHP CLI not found"
  runner=(php)
fi

# Do not bootstrap the application: constructing Config only reads its files,
# while retaining EspoCRM's own merge rules for internal/override/state settings.
result=0
report=$("${runner[@]}" -d display_errors=0 -d log_errors=0 /dev/stdin "$root" <<'PHP'
<?php
declare(strict_types=1);

set_error_handler(static function (int $severity): void {
    if (error_reporting() & $severity) {
        throw new RuntimeException('Configuration read failed.');
    }
});

function finish(string $status, string $reason, string $action, int $code): void
{
    echo "STATUS=$status\nREASON=$reason\nACTION=$action\n";
    exit($code);
}

function flag($value): string
{
    return $value === true ? 'true' : ($value === false ? 'false' : 'unknown');
}

$phase = 'locating application';
ob_start();
try {
    $root = $argv[1];
    if (!is_dir($root) || !chdir($root) || !is_readable('data/config.php')) {
        throw new RuntimeException('Application config not readable.');
    }
    $phase = 'loading effective configuration';
    require 'vendor/autoload.php';
    $config = new Espo\Core\Utils\Config(new Espo\Core\Utils\Config\ConfigFileManager());
    $version = $config->get('version');
    $platform = $config->get('database.platform');
    $recovery = $config->get('passwordRecoveryDisabled');
    $enabled = $config->get('auth2FA');
    $forced = $config->get('auth2FAForced');
    $methods = $config->get('auth2FAMethodList');
    $portal = $config->get('auth2FAInPortal');
    $method = $config->get('authenticationMethod');
    $fallback = $config->get('oidcFallback');
    ob_end_clean();
} catch (Throwable $e) {
    ob_end_clean();
    finish(
        'UNKNOWN',
        "Failed while $phase; exception details withheld to protect secrets.",
        'Check the application path, PHP compatibility and config file permissions.',
        2
    );
}

$validVersion = is_string($version) && preg_match('/^\d+\.\d+\.\d+$/D', $version);
$versionText = $validVersion ? $version : 'unknown';
$platformText = in_array($platform, ['Mysql', 'Postgresql'], true) ? $platform : 'unknown';
$methodText = in_array($method, ['Espo', 'Oidc', 'LDAP'], true) ? $method : 'unknown';
$mfaPolicy = $enabled === true && $forced === true && is_array($methods) && count($methods) > 0
    ? 'enforced'
    : (($enabled === false || $forced === false || $methods === []) ? 'not_enforced' : 'unknown');

echo "VERSION=$versionText\nDATABASE_PLATFORM=$platformText\n";
echo 'PASSWORD_RECOVERY_DISABLED=' . flag($recovery) . "\n";
echo 'MFA_ENABLED=' . flag($enabled) . "\nMFA_FORCED=" . flag($forced) . "\n";
echo "MFA_POLICY=$mfaPolicy\nMFA_ENROLLMENT=not_checked\n";
echo 'MFA_IN_PORTAL=' . flag($portal) . "\n";
echo "AUTHENTICATION_METHOD=$methodText\nOIDC_FALLBACK=" . flag($fallback) . "\n";

$fixed = null;
if ($validVersion) {
    [$major, $minor] = explode('.', $version);
    $minimum = ['9.3' => '9.3.12', '10.0' => '10.0.13', '10.1' => '10.1.6']["$major.$minor"] ?? null;
    if ($minimum !== null) {
        $fixed = version_compare($version, $minimum, '>=');
    }
}

if ($fixed === true) {
    finish('FIXED', 'Installed version meets the vendor fix for this release line.', 'No urgent action for this advisory.', 0);
}
if ($platform === 'Postgresql') {
    finish('MITIGATED', 'PostgreSQL is excluded by the vendor advisory.', 'Upgrade during regular maintenance.', 0);
}
if ($recovery === true) {
    finish('MITIGATED', 'Password recovery is globally disabled.', 'Keep it disabled until upgraded.', 0);
}
if ($mfaPolicy === 'enforced') {
    finish(
        'UNKNOWN',
        '2FA policy is enforced, but per-user enrollment and portal coverage are not verified.',
        'Verify 2FA coverage for all accounts or disable password recovery until upgraded.',
        2
    );
}
if ($method === 'Oidc' && $fallback === false) {
    finish(
        'UNKNOWN',
        'OIDC fallback is disabled, but administrator and portal password-login exceptions are not verified.',
        'Verify all password-login paths are blocked or disable password recovery until upgraded.',
        2
    );
}
if ($fixed === false && $platform === 'Mysql' && $recovery === false && $mfaPolicy === 'not_enforced'
    && ($method === 'Espo' || ($method === 'Oidc' && $fallback === true))) {
    finish(
        'ACTION_REQUIRED',
        'Unpatched release, MySQL/MariaDB, password recovery enabled, and no enforced 2FA.',
        'Upgrade now or disable password recovery in Administration > Authentication.',
        1
    );
}
finish(
    'UNKNOWN',
    'Version line or security settings could not establish protection.',
    'Investigate immediately; upgrade or disable password recovery if protection cannot be verified.',
    2
);
PHP
) || result=$?

case "$result:$report" in
  0:*STATUS=FIXED*|0:*STATUS=MITIGATED*|1:*STATUS=ACTION_REQUIRED*|2:*STATUS=UNKNOWN*)
    printf '%s\n' "$report"
    exit "$result" ;;
  *) unknown "PHP or Docker did not return a valid diagnostic result" ;;
esac