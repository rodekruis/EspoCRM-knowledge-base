# Security scripts

Scripts for checking and maintaining the security of EspoCRM installations.
Each script's section describes its purpose, prerequisites, usage and results.

## Available scripts

| Script | Purpose | Documentation |
|---|---|---|
| [mfa-enforced-diag.sh](./mfa-enforced-diag.sh) | Read-only triage for the password-recovery advisory, including 2FA enforcement checks. | [Usage and results](#mfa-enforced-diagsh) |

## mfa-enforced-diag.sh

### Purpose and prerequisites

Run [mfa-enforced-diag.sh](./mfa-enforced-diag.sh) using **Bash** on each VM.
It checks the installed application version, database platform, password recovery,
2FA policy and OIDC fallback. It does not upgrade, change settings, connect to the
database, or print credentials. Docker mode needs permission to execute Docker
commands; native mode needs PHP CLI and read access to the application.

The vendor's fixed releases are **9.3.12, 10.0.13 and 10.1.6**. Numeric patch
comparisons apply only within those release lines; other lines and prereleases
are unknown, not assumed fixed.

### Azure management API / Run Command

Submit the script's **contents**, not a workstation path, as the `script` payload
for `RunShellScript`. With no arguments, the script uses the running `espocrm`
container and application root `/var/www/html`. If that container is not running
or Docker is unavailable, it looks for a native installation in
`/var/www/espocrm`, `/var/www/espocrm/EspoCRM-*`, and `/var/www/html`.
It re-executes under Bash if the management agent invokes it with `/bin/sh`.

For example, from a workstation with Azure CLI:

```bash
az vm run-command invoke \
  --resource-group YOUR_RESOURCE_GROUP \
  --name YOUR_VM \
  --command-id RunShellScript \
  --scripts "$(cat scripts/security/mfa-enforced-diag.sh)" \
  --query 'value[].message' -o tsv
```

For a different container/path, upload the script and invoke it with explicit
arguments (or append that invocation to your management API payload):

```bash
bash mfa-enforced-diag.sh --container espocrm --root /var/www/html
bash mfa-enforced-diag.sh --local --root /var/www/espocrm
bash mfa-enforced-diag.sh --local --root /var/www/espocrm/EspoCRM-9.3.4
```

`--root` is the application root containing `data/config.php` and
`vendor/autoload.php`, **inside the container** unless `--local` is used.
For compatibility, `--root` alone still selects container mode.
In local mode, a parent directory containing one `EspoCRM-*` installation also
works. Multiple matching native installations return `UNKNOWN`; select the
active application's exact root rather than assuming the newest directory is
the one being served. Symlinks to the same installation count only once.
The host's espocrm-installer directory is usually not the application root.
Local mode requires PHP compatible with that EspoCRM installation.

### Results

| Status | Exit | Meaning |
|---|---|---|
| `FIXED` | 0 | Installed version meets its release-line fix. |
| `MITIGATED` | 0 | PostgreSQL, or password recovery globally disabled. Maintain the mitigation until upgraded. |
| `ACTION_REQUIRED` | 1 | Unpatched known release line, MySQL/MariaDB, recovery enabled, password login available, and 2FA not enforced. Upgrade or disable recovery immediately. |
| `UNKNOWN` | 2 | Protection could not be established. Investigate immediately; do not treat as safe. |

Use the emitted `STATUS=` and `ACTION=` lines when collecting Azure results:
an Azure API/extension success does not necessarily mean diagnostic exit code 0.
Each invocation checks one application/container; run separately for other instances.

2FA **enabled** (`auth2FA=true`) is not 2FA **enforced**
(`auth2FAForced=true` with enabled 2FA and a nonempty method list).
`MFA_POLICY=enforced` reports configuration policy only. The vendor identifies
enforced 2FA as protection, but this quick config-only check cannot prove every
user is enrolled or that portals/custom authentication paths are covered.
It therefore returns `UNKNOWN`, not a clean bill of health, for that case.
OIDC with disabled fallback is likewise a vendor mitigation only when no
administrator/portal exceptions permit password login; this script flags it for
verification. No login or reset requests are attempted.

Only the global `passwordRecoveryDisabled=true` is accepted as disabling recovery.
Admin-only/internal-user-only recovery restrictions and
`passwordRecoveryNoExposure` do not establish global protection.

The diagnostic uses EspoCRM's configuration reader without bootstrapping the app,
honoring internal, override and state config precedence. Missing or non-boolean
flags are reported as unknown, not as proof of protection. Config files and the
application autoloader must be trusted PHP code. Unexpected PHP/config errors are
reported with their phase but without exception details, which may contain secrets.
Database credentials are never changed or copied.

Upgrade instructions: <https://docs.espocrm.com/administration/upgrading/>.

### Validation

Run `bats --recursive tests` from the repository root with Bats and PHP CLI
installed. The [Bats tests](../../tests/mfa-enforced-diag.bats) use fixtures to
cover decision logic, version boundaries, secret
redaction and Docker transport failures; they do not audit a live database or
replace testing on the target VM.
