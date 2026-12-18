# Security scripts

The scripts here can be used to patch critical vulnerabilities in Espo CRM installations.

## patch-php.sh

[`patch-php.sh`](patch-php.sh) inventories and updates PHP on one Linux VM and in its running
Docker containers, targeting the php2shell vulnerabilities (CVE-2026-109618 and CVE-2026-109619),
CVE-2026-129289 and CVE-2026-151113. It attempts to stay on each installed PHP branch, checks
installed Apache PHP packages separately, and reports containers that require manual intervention.
Run it as root on the target VM or through Azure Run Command. From the repository root, preview
the results first:

```sh
sudo env MODE=report bash scripts/security/patch-php.sh
```

Report mode does not upgrade PHP, but it does write a log and acquire locks. Review the summary
before applying changes:

```sh
sudo env MODE=apply bash scripts/security/patch-php.sh
```

**Apply is the default mode.** It can upgrade host packages, restart active PHP-FPM or Apache
services, pull or rebuild container images, and recreate Compose services. By default, it may add
[Surý's PHP repository](https://packages.sury.org/php/) on supported Ubuntu LTS releases if
configured repositories do not supply a fix; set `HOST_REPO=never` to disable this fallback.
The [old `ppa:ondrej/php` is frozen](https://launchpad.net/~ondrej/+archive/ubuntu/php) and is
not added or removed. Existing Surý sources are not overwritten; an inactive existing source
requires manual review. Adding the repository installs its keyring and holds generic PHP
metapackages to reduce the risk of a later branch upgrade. Plan for service interruption and test first.
`MODE=mitigate` only disables PHP session upload progress as a temporary php2shell stop-gap; it
does not fix the other CVEs. Verify the effective setting for each web-serving PHP configuration.
For containers, an HTTP baseline is required before recreation; EspoCRM images additionally
require working Settings and I18n API endpoints. For other applications, set `SITE_PROBE_PATH`
to a PHP-backed URL path to check it before and after recreation. Digest-pinned images and
non-Compose containers require manual updates. See the settings at the top of the script for
additional options.
The full log is `/var/log/php2shell-patch.log`; check the final summary for actions or an
inconclusive verdict. Container version checks use the PHP CLI, so custom images with a different
web-serving PHP build need separate verification.
