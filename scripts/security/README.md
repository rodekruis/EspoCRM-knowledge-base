# Security scripts

The scripts here can be used to patch critical vulnerabilities in Espo CRM installations.

## patch-php.sh

[`patch-php.sh`](patch-php.sh) inventories and updates PHP on one Linux VM and in its running
Docker containers. It attempts to stay on each installed PHP branch, checks installed Apache PHP
packages separately, and reports containers that require manual intervention.

The following CVEs were addressed in three PHP security releases.

**[php2shell — 21 October 2026](https://www.php.net/news/2026-10-21-5/security-advisory-critical-remote-code-execution-vulnerabilities-update-now)**

- CVE-2026-109618 — out-of-memory request cleanup corruption.
- CVE-2026-109619 — stale request-owned global state.

**[19 November 2026 security release](https://semgrep.dev/blog/2026/php-runtime-vulnerabilities-november-2026/)**

- CVE-2026-115560 — session serializer mismatch; first disclosed 23 October 2026.
- CVE-2026-126714 — partially overwritten session files.
- CVE-2026-129481 — interrupted session shutdown.
- CVE-2026-129474 — magic-method backtraces.
- CVE-2026-129182 — fatal-error backtrace state.
- CVE-2026-129496 — timezone cache.
- CVE-2026-129289 — PHP-FPM request smuggling.
- CVE-2026-129291 — PHP-FPM epoll use-after-free.
- CVE-2026-127960 — folded HTTP response headers.
- CVE-2026-128064 — mixed-case HTTPS and FTPS URLs.
- CVE-2026-128090 — Phar signature downgrade.
- CVE-2026-129538 — PHP-CGI path handling.
- CVE-2026-129501 — DOM XML serialization.
- CVE-2026-15353 — SOAP array dimensions.
- CVE-2026-129506 — SOAP DTD entity references.
- CVE-2026-129438 — oversized URI serialization.
- CVE-2026-129292 — PHP-FPM status-page XSS.
- CVE-2026-48841 — bundled uriparser dependency.

**[17 December 2026 security release](https://www.php.net/ChangeLog-8.php#8.6.1)**

- CVE-2026-151113 — Apache module internal redirects.
- CVE-2026-150630 — Apache module aborted includes.
- CVE-2024-8928 — temporary-file cleanup.
- CVE-2026-150739 — timezone transition processing.
- CVE-2026-150387 — PHP-FPM sample status-page XSS.
- CVE-2026-151070 — mysqlnd string escaping.
- CVE-2026-151083 — mysqlnd packet over-reads.
- CVE-2026-151112 — PDO Firebird BLOB handling.
- CVE-2026-150728 — session file-existence disclosure.
- CVE-2026-151055 — SOAP self-referencing attributes.
- CVE-2026-151056 — SOAP group-reference recursion.
- CVE-2026-128988 — shell escaping with legacy character sets.
- CVE-2026-150185 — shell escaping on threaded builds.
- CVE-2026-150690 — OPcache shared-cache type confusion.
- CVE-2026-150691 — OPcache JIT memory corruption.

**Azure portal:** Open the VM's **Run command** > **RunShellScript**, paste the complete script,
and set `MODE=report` in its settings block before running it. For containers, also set
`COMPOSE_PROJECT` and `SITE_URL`. Review the summary, then change to `MODE=apply` and run again.

**SSH:** Download the script and run a report:

```sh
curl -fsSL -o patch-php.sh https://raw.githubusercontent.com/rodekruis/EspoCRM-knowledge-base/main/scripts/security/patch-php.sh &&
  chmod +x patch-php.sh &&
  sudo env MODE=report ./patch-php.sh
```

Review the summary before applying:

```sh
sudo env MODE=apply ./patch-php.sh
```

By default, it may add
[Surý's PHP repository](https://packages.sury.org/php/) on supported Ubuntu LTS releases if
configured repositories do not supply a fix; set `HOST_REPO=never` to disable this fallback. Adding the repository installs its keyring and holds generic PHP
metapackages to reduce the risk of a later branch upgrade.

`MODE=mitigate` only disables PHP session upload progress as a temporary php2shell stop-gap; it
does not fix the other CVEs. Verify the effective setting for each web-serving PHP configuration.

For containers, an HTTP baseline is required before recreation; EspoCRM images additionally
require working Settings and I18n API endpoints. For other applications, set `SITE_PROBE_PATH`
to a PHP-backed URL path to check it before and after recreation.

## patch-brotli.sh

[`patch-brotli.sh`](patch-brotli.sh) inventories and patches Brotli packages for
[CVE-2026-111497](https://security-tracker.debian.org/tracker/CVE-2026-111497) on the VM and
in running containers.

**Azure portal:** Open the VM's **Run command** > **RunShellScript**, paste the complete script,
and set `MODE=report` in its settings block before running it. Review the summary, then change
to `MODE=apply` and run again.

**SSH:** Download the script and run a report:

```sh
curl -fsSL -o patch-brotli.sh https://raw.githubusercontent.com/rodekruis/EspoCRM-knowledge-base/main/scripts/security/patch-brotli.sh &&
  chmod +x patch-brotli.sh &&
  sudo env MODE=report ./patch-brotli.sh
```

Review the summary before applying:

```sh
sudo env MODE=apply ./patch-brotli.sh
```

## patch-nginx.sh

[`patch-nginx.sh`](patch-nginx.sh) inventories and patches nginx for
[CVE-2026-42945](https://security-tracker.debian.org/tracker/CVE-2026-42945) and
[CVE-2026-123007](https://security-tracker.debian.org/tracker/CVE-2026-123007) on the VM and
in running containers.

**Azure portal:** Open the VM's **Run command** > **RunShellScript**, paste the complete script,
and set `MODE=report` in its settings block before running it. Review the summary, then change
to `MODE=apply` and run again.

**SSH:** Download the script and run a report:

```sh
curl -fsSL -o patch-nginx.sh https://raw.githubusercontent.com/rodekruis/EspoCRM-knowledge-base/main/scripts/security/patch-nginx.sh &&
  chmod +x patch-nginx.sh &&
  sudo env MODE=report ./patch-nginx.sh
```

Review the summary before applying:

```sh
sudo env MODE=apply ./patch-nginx.sh
```

## patch-openssl.sh

[`patch-openssl.sh`](patch-openssl.sh) inventories and patches OpenSSL packages for
[CVE-2025-15467](https://security-tracker.debian.org/tracker/CVE-2025-15467) on the VM and
in running containers.

**Azure portal:** Open the VM's **Run command** > **RunShellScript**, paste the complete script,
and set `MODE=report` in its settings block before running it. Review the summary, then change
to `MODE=apply` and run again.

**SSH:** Download the script and run a report:

```sh
curl -fsSL -o patch-openssl.sh https://raw.githubusercontent.com/rodekruis/EspoCRM-knowledge-base/main/scripts/security/patch-openssl.sh &&
  chmod +x patch-openssl.sh &&
  sudo env MODE=report ./patch-openssl.sh
```

Review the summary before applying:

```sh
sudo env MODE=apply ./patch-openssl.sh
```

## Package patcher operating details

Each script is standalone and supports Debian/Ubuntu `dpkg`/`apt` hosts and containers, with
known Debian and Ubuntu backports and upstream fixed versions. Unknown versions, other package
managers, source-built binaries and unsupported container images require manual review. An
unrecognized vendor backport may be classified as vulnerable from its upstream version, triggering
an attempted upgrade; it is never assumed fixed without a recognized backport or upstream fix.
These checks cover distribution packages, not statically linked or vendored copies or other CVEs.

`MODE=apply` is the default. It upgrades only installed target packages and necessary
dependencies, and may restart active nginx, Apache or PHP-FPM services. Plan for downtime.
Before a script-initiated host nginx restart, the scripts test its configuration and report a
failure instead of restarting nginx if the test fails. Package upgrades may restart services
independently.
It checks for deleted nginx executables or mapped old libraries on the host; inaccessible
processes and processes still using old files require manual attention. Review other services
and static copies separately. `MODE=report` does not upgrade packages or recreate containers,
but writes a log and acquires locks. `MODE=mitigate` is inventory-only: no automatic mitigation
is provided for these CVEs.

Container apply requires Docker Compose, Python 3 and curl. By default, the scripts discover
Compose projects from container labels and probe published TCP ports in each project locally,
using `NGINX_HOST` when available. They record a separate site baseline for each project;
the root response must match before and after recreation, and the EspoCRM Settings and I18n
API endpoints must both return HTTP 200. If no suitable endpoint is reachable, the affected
image group is left unchanged for manual review. For a non-EspoCRM site, explicitly set
`CHECK_ESPO_API=0`. Discovery checks one reachable site per service's project, not every
virtual host; separately verify other sites if a project hosts more than one.

Optionally set `COMPOSE_PROJECT` to restrict container apply to one project. If discovery cannot
reach the correct site, set both `COMPOSE_PROJECT` and `SITE_URL`, using that project's locally
reachable site origin without a path (for example `https://crm.example.com`). Ensure the URL
reaches the correct virtual host. Set `SKIP_HOST=1` to leave host packages alone, or
`SKIP_CONTAINERS` to a comma-separated list of container names.

The scripts build from the existing image rather than pulling a newer application image.
Package upgrades preserve locally modified dpkg configuration files; review them for any
security-related configuration changes needed after the upgrade.
They retain an original-image backup tag, retag the existing image reference, and recreate
Compose services without pulling or building from Compose. On failure they attempt and verify
rollback of the affected group. During rollout, HUP, INT, QUIT and TERM trigger a rollback
attempt and a signal-specific exit status, unless inherited as ignored by the shell. Further
catchable signals are ignored during rollback. The log records the backup image and Compose
context before retagging. SIGKILL, host failure or power loss cannot be trapped; inspect the
log, image tag and services and recover manually if necessary. Digest-pinned, non-Compose,
scaled, mixed-image, stopped or otherwise shared references, changed Compose configurations,
and unavailable baselines require manual intervention. Compose's running configuration hash
must match the current configuration, including environment and mounts, before recreation.
Equivalent Docker image reference spellings are treated as the same shared tag.
Compose files are not edited. Check the summary and retained backup tag; the original Compose
configuration and image must be available for rollback. A future pull or build of the original
mutable tag can replace the patch; incorporate the update into your normal image build process.

>After the desired online images have been patched, edit the docker compose file and up -d to revert back to them.

Each script logs to `/var/log/<component>-patch.log` by default (`LOG_FILE` overrides this).
The result is `0` when no action is identified, `1` when action or verification is needed,
and `2` for invalid settings, missing prerequisites or lock contention; an interrupted rollout
exits with `128` plus the signal number. A successful package check does not establish that
embedded copies are fixed.

Run the BATS tests from the repository root with `bats tests/*.bats`. The optional Docker
integration tests create an isolated Compose project and build an image using apt; they require
a locally available `python:3.11-slim` image and network access to its apt repositories:

```sh
RUN_DOCKER_TESTS=1 bats tests/patch-packages-docker.bats
```

Shared Compose operations are embedded in all patchers, though the PHP-script retains its own PHP engine.
Update the relevant embedded copies together; the BATS suite checks that they remain identical.
