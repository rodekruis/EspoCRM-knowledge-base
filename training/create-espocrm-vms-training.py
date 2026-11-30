# /// script
# requires-python = ">=3.10"
# dependencies = ["openpyxl"]
# ///
r"""
Creates N Azure VMs in one resource group, attached to an existing VNET, opens HTTP (80)
to any source, installs EspoCRM with the official installer in HTTP mode (site URL =
public IP) and writes VM name, IPs, URL and EspoCRM admin credentials to an Excel file.
No public SSH rule is created; the install runs through `az vm run-command`.
For Bastion access over the private VNET, each VM gets a generated admin password,
saved in the Excel file; no SSH key is required or generated. Bastion must be able
to reach the VM's private SSH port (22). Extension packages
(e.g. Advanced Pack) passed with --extension are installed through the EspoCRM API.
In each instance, 2FA (TOTP) is enabled and required for all users, including admins (a small
custom app param overrides EspoCRM's regular-users-only rule), so the admin must set up 2FA at
first login. The users in TRAINING_USERS are created with
random passwords and 2FA set up; their passwords and TOTP secrets go to the "Users" sheet.
The system language is set with --language (EspoCRM code such as fr_FR; default en_US).
By default, adminUpgrade is enabled in data/config-internal.php; pass
--no-manual-upgrade to leave the installer configuration unchanged.
By default the installer uses the latest available EspoCRM FPM image. A specific
10.x.y version is pinned in Docker Compose; change the image tags before using
command.sh upgrade to move versions.

Requires the Azure CLI, signed in (`az login`) on the right subscription.

Azure requires MFA for create/update/delete operations. On Windows, `az login` uses the account
broker (WAM) by default, which can reuse your Windows sign-in without MFA: read-only commands
still work, but `az vm create` then fails with AADSTS50076 ("you must use multi-factor
authentication"). Sign in through the browser instead, completing the MFA prompt:

    az config set core.enable_broker_on_windows=false
    az account clear
    az login

Then run this script:

    uv run .\scripts\create-espocrm-vms-cmr-training.py -g my-rg --vnet my-vnet -n 3 --espo-version 10.0.11
    # or: pip install openpyxl; python .\scripts\create-espocrm-vms-cmr-training.py ...

The Excel file contains plain-text passwords: store it somewhere safe.
"""

import argparse
import base64
import hashlib
import hmac
import json
import os
import re
import secrets
import shlex
import struct
import shutil
import string
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
from pathlib import Path

from openpyxl import Workbook

AZ = shutil.which("az")
INSTALLER_URL = "https://github.com/espocrm/espocrm-installer/releases/latest/download/install.sh"
print_lock = threading.Lock()
TRAINING_USERS = [
    {"firstName": "Paul", "lastName": "Mbarga", "userName": "paulmbarga", "emailAddress": "paul.mbarga@ifrc.org"},
    {"firstName": "Fatou", "lastName": "Rakoto", "userName": "fatourakoto", "emailAddress": "fatou.rakoto@ifrc.org"},
]
# EspoCRM's "Force 2FA" setting only covers regular users; this overrides the auth2FARequired
# app param (which makes the UI demand 2FA setup at login) so it also covers admins.
ADMIN_2FA_PARAM_CLASS = "Espo\\Custom\\Classes\\AppParams\\Auth2FARequired"
ADMIN_2FA_PARAM_PHP = r"""<?php

namespace Espo\Custom\Classes\AppParams;

use Espo\Core\Utils\Config;
use Espo\Entities\User;
use Espo\Tools\App\AppParam;

class Auth2FARequired implements AppParam
{
    public function __construct(
        private User $user,
        private Config $config,
    ) {}

    public function get(): bool
    {
        return ($this->user->isRegular() || $this->user->isAdmin()) &&
            $this->config->get('auth2FA') &&
            $this->config->get('auth2FAForced') &&
            !$this->user->get('auth2FA');
    }
}
"""


def log(vm: str, msg: str) -> None:
    with print_lock:
        print(f"[{datetime.now():%H:%M:%S}] {vm}: {msg}", flush=True)


AZ_ENV = {**os.environ, "AZURE_CORE_DISPLAY_REGION_IDENTIFIED": "false"}
MFA_HINT = ("Azure requires MFA for create/update/delete operations and the cached az sign-in has no MFA claim. "
            "On Windows the default account broker (WAM) can reuse a non-MFA sign-in; run "
            "`az config set core.enable_broker_on_windows=false`, `az account clear`, `az login` "
            "(complete MFA in the browser), then rerun this script.")


def az(*args: str) -> str:
    with tempfile.TemporaryDirectory() as tmp:
        cmd = [AZ]
        for i, arg in enumerate(args):
            if "\n" in arg:
                # On Windows az is a .cmd file and cmd.exe truncates the command line at the first newline,
                # so multi-line values (e.g. --scripts) go through az's @file argument loading instead.
                path = Path(tmp) / f"arg{i}.txt"
                path.write_text(arg, encoding="utf-8", newline="\n")
                arg = f"@{path}"
            cmd.append(arg)
        result = subprocess.run([*cmd, "--only-show-errors"], capture_output=True, text=True, env=AZ_ENV)
    if result.returncode != 0:
        error = result.stderr.strip() or f"az {args[0]} failed"
        if "AADSTS50076" in error or "InteractionRequired" in error:
            error = f"{MFA_HINT}\n{error}"
        raise RuntimeError(error)
    return result.stdout.strip()


def new_password(length: int = 20) -> str:
    # Alphanumeric only: the password travels through shell command lines.
    alphabet = string.ascii_letters + string.digits
    while True:
        pw = "".join(secrets.choice(alphabet) for _ in range(length))
        if any(c.islower() for c in pw) and any(c.isupper() for c in pw) and any(c.isdigit() for c in pw):
            return pw


def parse_espo_version(value: str) -> str:
    if value == "latest" or re.fullmatch(r"10\.[0-9]+\.[0-9]+", value):
        return value
    raise argparse.ArgumentTypeError("must be 'latest' or a full EspoCRM 10.x.y version")


def parse_language(value: str) -> str:
    if re.fullmatch(r"[a-z]{2}_[A-Z]{2}", value):
        return value
    raise argparse.ArgumentTypeError("must be an EspoCRM language code such as en_US, fr_FR or es_ES")


def build_install_script(public_ip: str, username: str, password: str, version: str,
                         manual_upgrade: bool = True) -> str:
    lines = [
        "#!/bin/bash",
        "set -e",
        "cloud-init status --wait >/dev/null 2>&1 || true",
        "while fuser /var/lib/dpkg/lock-frontend >/dev/null 2>&1; do sleep 5; done",
        "cd /root",
        f"wget -qN {INSTALLER_URL}",
    ]
    if version != "latest":
        # The installer has no version option; pin its generated compose file before startup.
        lines.append(f"export ESPOCRM_IMAGE_TAG={version}-fpm")
        lines.append(r"""pinEspocrmImage() {
    local compose_file="${data[homeDirectory]}/docker-compose.yml"
    if [ "$(grep -c '^    image: espocrm/espocrm:fpm$' "$compose_file")" != "3" ]; then
        echo "Unexpected EspoCRM image configuration" >&2
        return 1
    fi
    sed -i "s|^    image: espocrm/espocrm:fpm$|    image: espocrm/espocrm:${ESPOCRM_IMAGE_TAG}|" "$compose_file"
}
export -f pinEspocrmImage
if [ "$(grep -c '^    runDocker$' install.sh)" != "1" ]; then
    echo "Unexpected EspoCRM installer: cannot select an image version" >&2
    exit 1
fi
sed -i '/^    runDocker$/i\    pinEspocrmImage' install.sh
bash -n install.sh""")
    lines.append(
        f"bash install.sh -y --domain={shlex.quote(public_ip)} "
        f"--admin-username={shlex.quote(username)} --admin-password={shlex.quote(password)}"
    )
    if manual_upgrade:
        lines.append(build_manual_upgrade_script())
    lines.append(build_admin_2fa_script())
    if manual_upgrade:
        lines.append("echo ESPOCRM_MANUAL_UPGRADE_CONFIGURED")
    if version != "latest":
        lines.append(f"echo ESPOCRM_INSTALLER_FINISHED={version}")
    return "\n".join(lines)


def build_manual_upgrade_script() -> str:
    return r"""docker exec -i -u root espocrm php <<'ESPO_EOF'
<?php
$path = '/var/www/html/data/config-internal.php';
$source = file_get_contents($path);
if ($source === false || !preg_match('/\A<\?php\s+return\s+(?:\[|array\s*\()/s', $source) ||
    !preg_match('/([\]\)])\s*;\s*\z/', $source, $end, PREG_OFFSET_CAPTURE)) {
    throw new RuntimeException('Unexpected internal config format');
}
$config = include $path;
if (!is_array($config)) {
    throw new RuntimeException('Internal config must return an array');
}
$separator = $config && !preg_match('/,\s*[\]\)]\s*;\s*\z/', $source) ? ',' : '';
$updated = substr_replace($source, $separator . "\n  'adminUpgrade' => true\n", $end[1][1], 0);
$tmp = tempnam(dirname($path), '.config-');
if ($tmp === false) {
    throw new RuntimeException('Could not create temporary internal config');
}
try {
    if (file_put_contents($tmp, $updated, LOCK_EX) !== strlen($updated)) {
        throw new RuntimeException('Could not write temporary internal config');
    }
    $config['adminUpgrade'] = true;
    if (serialize(include $tmp) !== serialize($config)) {
        throw new RuntimeException('Internal config verification failed');
    }
    if (!chmod($tmp, fileperms($path) & 07777) || !chown($tmp, fileowner($path)) ||
        !chgrp($tmp, filegroup($path)) || !rename($tmp, $path)) {
        throw new RuntimeException('Could not replace internal config');
    }
} finally {
    if (file_exists($tmp)) {
        unlink($tmp);
    }
}
ESPO_EOF"""


def build_admin_2fa_script() -> str:
    metadata = json.dumps({"auth2FARequired": {"className": ADMIN_2FA_PARAM_CLASS}}, indent=4)
    base = "/var/www/html/custom/Espo/Custom"
    # Written as www-data inside the container so ownership of custom/ stays writable for EspoCRM
    # (e.g. extension installs create custom/Espo/Modules).
    write = "docker exec -i -u www-data espocrm sh -c 'cat > \"$1\"' sh"
    return "\n".join([
        f"docker exec -u www-data espocrm mkdir -p {base}/Classes/AppParams {base}/Resources/metadata/app",
        f"{write} {base}/Classes/AppParams/Auth2FARequired.php <<'ESPO_EOF'",
        ADMIN_2FA_PARAM_PHP.rstrip("\n"),
        "ESPO_EOF",
        f"{write} {base}/Resources/metadata/app/appParams.json <<'ESPO_EOF'",
        metadata,
        "ESPO_EOF",
        "docker exec -u www-data espocrm bin/command clear-cache",
    ])


def wait_for_http(url: str, timeout: int = 600) -> bool:
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=10) as resp:
                if resp.status == 200:
                    return True
        except (urllib.error.URLError, TimeoutError, ConnectionError):
            pass
        time.sleep(10)
    return False


def espo_post(url: str, username: str, password: str, body: bytes | None, content_type: str,
              method: str = "POST") -> dict | bool:
    token = base64.b64encode(f"{username}:{password}".encode()).decode()
    req = urllib.request.Request(url, data=body, method=method, headers={
        "Espo-Authorization": token, "Content-Type": content_type})
    try:
        with urllib.request.urlopen(req, timeout=900) as resp:
            return json.loads(resp.read() or b"true")
    except urllib.error.HTTPError as e:
        reason = e.headers.get("X-Status-Reason") or e.read().decode(errors="replace")[:300]
        raise RuntimeError(f"{url} -> HTTP {e.code}: {reason}") from None


def install_extension(name: str, base_url: str, username: str, password: str, zip_name: str, data_url: bytes) -> None:
    log(name, f"uploading extension {zip_name}")
    uploaded = espo_post(f"{base_url}/api/v1/Extension/action/upload", username, password, data_url, "application/zip")
    log(name, f"installing extension {uploaded['name']} {uploaded['version']}")
    espo_post(f"{base_url}/api/v1/Extension/action/install", username, password,
              json.dumps({"id": uploaded["id"]}).encode(), "application/json")


def set_system_language(name: str, base_url: str, username: str, password: str, language: str) -> None:
    log(name, f"setting system language {language}")
    # EspoCRM rejects unknown language codes with HTTP 400.
    espo_post(f"{base_url}/api/v1/Settings", username, password,
              json.dumps({"language": language}).encode(), "application/json", "PUT")


def totp_code(secret: str) -> str:
    key = base64.b32decode(secret.upper() + "=" * (-len(secret) % 8))
    digest = hmac.new(key, struct.pack(">Q", int(time.time()) // 30), hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    return f"{(struct.unpack('>I', digest[offset:offset + 4])[0] & 0x7FFFFFFF) % 1_000_000:06d}"


def create_training_users(name: str, base_url: str, username: str, password: str) -> list[dict]:
    def call(path: str, data: dict, method: str = "POST") -> dict | bool:
        return espo_post(f"{base_url}/api/v1/{path}", username, password,
                         json.dumps(data).encode(), "application/json", method)

    log(name, "enabling 2FA (TOTP), required for all users including admins")
    call("Settings", {"auth2FA": True, "auth2FAMethodList": ["Totp"], "auth2FAForced": True}, "PUT")
    app_user = espo_post(f"{base_url}/api/v1/App/user", username, password, None, "application/json", "GET")
    if app_user["appParams"].get("auth2FARequired") is not True:
        raise RuntimeError("2FA is not enforced for the admin user (custom auth2FARequired app param not active)")
    users = []
    for spec in TRAINING_USERS:
        log(name, f"creating user {spec['userName']}")
        user_pw = new_password()
        user = call("User", {**spec, "type": "regular", "password": user_pw, "passwordConfirm": user_pw})
        # Same flow as the user's Security dialog; admin password is required by the API.
        setup = call("UserSecurity/action/getTwoFactorUserSetupData",
                     {"id": user["id"], "password": password, "auth2FAMethod": "Totp"})
        secret = setup["auth2FATotpSecret"]
        call(f"UserSecurity/{user['id']}", {"auth2FA": True, "auth2FAMethod": "Totp",
                                            "code": totp_code(secret), "password": password}, "PUT")
        users.append({"name": f"{spec['firstName']} {spec['lastName']}", "username": spec["userName"],
                      "email": spec["emailAddress"], "password": user_pw, "totp_secret": secret})
    return users


def provision(name: str, args: argparse.Namespace, location: str, subnet_id: str) -> dict:
    row = {"vm": name, "public_ip": "", "private_ip": "", "url": "",
           "admin_username": args.espo_admin_username, "admin_password": "",
           "vm_admin_username": args.vm_admin_username, "vm_admin_password": "",
           "status": "", "users": []}
    try:
        log(name, "creating VM")
        row["vm_admin_password"] = new_password()
        create = [
            "vm", "create", "-g", args.resource_group, "-n", name, "-l", location,
            "--image", args.image, "--size", args.size, "--subnet", subnet_id,
            "--public-ip-sku", "Standard", "--admin-username", args.vm_admin_username,
            "--authentication-type", "password", "--admin-password", row["vm_admin_password"],
            "--nsg-rule", "NONE", "-o", "json",
        ]
        if args.disk_controller_type:
            create += ["--disk-controller-type", args.disk_controller_type]
        vm = json.loads(az(*create))
        row["public_ip"] = vm["publicIpAddress"]
        row["private_ip"] = vm["privateIpAddress"]
        row["url"] = f"http://{row['public_ip']}"

        log(name, f"opening port 80 ({row['public_ip']})")
        az("vm", "open-port", "-g", args.resource_group, "-n", name, "--port", "80", "--priority", "1010")

        password = new_password()
        script = build_install_script(row["public_ip"], args.espo_admin_username, password, args.espo_version,
                                      args.manual_upgrade)
        log(name, f"installing EspoCRM {args.espo_version} (takes several minutes)")
        output = az("vm", "run-command", "invoke", "-g", args.resource_group, "-n", name,
                    "--command-id", "RunShellScript", "--scripts", script,
                    "--query", "value[0].message", "-o", "tsv")

        if args.espo_version != "latest" and f"ESPOCRM_INSTALLER_FINISHED={args.espo_version}" not in output.splitlines():
            tail = "\n".join(output.splitlines()[-15:]).replace(password, "[REDACTED]")
            raise RuntimeError(f"EspoCRM installer did not finish successfully:\n{tail}")

        if args.manual_upgrade and "ESPOCRM_MANUAL_UPGRADE_CONFIGURED" not in output.splitlines():
            tail = "\n".join(output.splitlines()[-15:]).replace(password, "[REDACTED]")
            raise RuntimeError(f"Manual upgrade configuration did not finish successfully:\n{tail}")

        if not wait_for_http(row["url"]):
            tail = "\n".join(output.splitlines()[-15:]).replace(password, "[REDACTED]")
            raise RuntimeError(f"EspoCRM not reachable at {row['url']}. Installer output tail:\n{tail}")

        row["admin_password"] = password
        if args.espo_version != "latest":
            version_script = (
                'set -e\nversion=$(docker exec espocrm bin/command version)\n'
                'printf "ESPOCRM_VERSION=%s\\n" "$version"'
            )
            version_output = az("vm", "run-command", "invoke", "-g", args.resource_group, "-n", name,
                                "--command-id", "RunShellScript", "--scripts", version_script,
                                "--query", "value[0].message", "-o", "tsv")
            if f"ESPOCRM_VERSION={args.espo_version}" not in version_output.splitlines():
                raise RuntimeError(f"Expected EspoCRM {args.espo_version}; version check failed:\n{version_output}")

        set_system_language(name, row["url"], args.espo_admin_username, password, args.language)
        for zip_name, data_url in args.extension_payloads:
            install_extension(name, row["url"], args.espo_admin_username, password, zip_name, data_url)
        row["users"] = create_training_users(name, row["url"], args.espo_admin_username, password)
        row["status"] = "ok"
        log(name, f"ready at {row['url']}")
    except Exception as e:  # noqa: BLE001 - one failed VM must not stop the others
        row["status"] = f"FAILED: {e}"
        log(name, row["status"])
    return row


def write_excel(rows: list[dict], path: Path) -> None:
    wb = Workbook()
    ws = wb.active
    ws.title = "EspoCRM VMs"
    headers = ["VM name", "Public IP", "Private IP", "URL", "Admin username", "Admin password", "Status",
               "VM admin username", "VM admin password"]
    ws.append(headers)
    for r in rows:
        ws.append([r["vm"], r["public_ip"], r["private_ip"], r["url"],
                   r["admin_username"], r["admin_password"], r["status"],
                   r["vm_admin_username"], r["vm_admin_password"]])
    users_ws = wb.create_sheet("Users")
    users_ws.append(["VM name", "URL", "Name", "Username", "Email", "Password", "TOTP secret"])
    for r in rows:
        for u in r["users"]:
            users_ws.append([r["vm"], r["url"], u["name"], u["username"], u["email"], u["password"], u["totp_secret"]])
    for sheet in (ws, users_ws):
        for col in sheet.columns:
            sheet.column_dimensions[col[0].column_letter].width = max(len(str(c.value or "")) for c in col) + 2
    wb.save(path)


def main() -> int:
    p = argparse.ArgumentParser(description="Create N Azure VMs with EspoCRM (HTTP, accessible via IP).")
    p.add_argument("-g", "--resource-group", required=True, help="resource group for the VMs (must exist)")
    p.add_argument("--vnet", required=True, help="name of the existing VNET")
    p.add_argument("--subnet", default="default", help="subnet in the VNET (default: default)")
    p.add_argument("--vnet-resource-group", help="resource group of the VNET (default: --resource-group)")
    p.add_argument("-n", "--count", type=int, required=True, help="number of VMs")
    p.add_argument("--size", default="Standard_D2alds_v7", help="VM size (default: Standard_D2alds_v7)")
    p.add_argument("--image", default="Ubuntu2404", help="VM image (default: Ubuntu2404)")
    p.add_argument("--disk-controller-type", default="NVMe", choices=["NVMe", "SCSI", ""],
                   help="v6/v7 sizes require NVMe (default); pass '' to let Azure decide")
    p.add_argument("--name-prefix", default="espocrm", help="VM names: <prefix>-01, <prefix>-02, ...")
    p.add_argument("--start-index", type=int, default=1, help="first number in VM names (default: 1)")
    p.add_argument("--vm-admin-username", default="azureuser",
                   help="Linux admin user for Bastion (generated password saved in Excel)")
    p.add_argument("--espo-admin-username", default="admin", help="EspoCRM admin username (default: admin)")
    p.add_argument("--espo-version", type=parse_espo_version, default="latest",
                   help="EspoCRM 10.x.y version to pin (default: latest available image)")
    p.add_argument("--language", type=parse_language, default="en_US",
                   help="EspoCRM system language code, e.g. en_US, fr_FR, es_ES (default: en_US)")
    p.add_argument("--manual-upgrade", action=argparse.BooleanOptionalAction, default=True,
                   help="enable adminUpgrade in the internal config (default: enabled; use --no-manual-upgrade to skip)")
    p.add_argument("--extension", action="append", default=[], type=Path,
                   help="extension zip to install after EspoCRM (repeatable, installed in the given order)")
    p.add_argument("-o", "--output", help="Excel file (default: espocrm-vms-<timestamp>.xlsx)")
    args = p.parse_args()

    if not AZ:
        sys.exit("Azure CLI (az) not found on PATH.")
    if args.count < 1:
        sys.exit("--count must be >= 1")
    output = Path(args.output or f"espocrm-vms-{datetime.now():%Y%m%d-%H%M%S}.xlsx")

    args.extension_payloads = []
    for ext in args.extension:
        if not ext.is_file():
            sys.exit(f"Extension file not found: {ext}")
        # Same data-URL format the admin UI sends to Extension/action/upload.
        payload = b"data:application/zip;base64," + base64.b64encode(ext.read_bytes())
        args.extension_payloads.append((ext.name, payload))

    vnet_rg = args.vnet_resource_group or args.resource_group
    location = az("network", "vnet", "show", "-g", vnet_rg, "-n", args.vnet, "--query", "location", "-o", "tsv")
    subnet_id = az("network", "vnet", "subnet", "show", "-g", vnet_rg, "--vnet-name", args.vnet,
                   "-n", args.subnet, "--query", "id", "-o", "tsv")

    names = [f"{args.name_prefix}-{i:02d}" for i in range(args.start_index, args.start_index + args.count)]
    print(f"Creating {len(names)} VM(s) of size {args.size} in {args.resource_group} ({location}), subnet {subnet_id}")

    with ThreadPoolExecutor(max_workers=len(names)) as pool:
        rows = list(pool.map(lambda n: provision(n, args, location, subnet_id), names))

    write_excel(rows, output)
    print(f"\n{'VM':<16}{'URL':<24}{'User':<10}{'Password':<22}Status")
    for r in rows:
        print(f"{r['vm']:<16}{r['url']:<24}{r['admin_username']:<10}{r['admin_password']:<22}{r['status'][:60]}")
    print(f"\nSaved to {output.resolve()}")
    return 0 if all(r["status"] == "ok" for r in rows) else 1


if __name__ == "__main__":
    sys.exit(main())
