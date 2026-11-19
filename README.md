# EspoCRM-knowledge-base
This repository collects all the knowledge, documentation, best practices, tips, templates and manuals developed by 510 for EspoCRM. 

For the general EspoCRM knowledge, see [Wiki](https://github.com/rodekruis/EspoCRM-knowledge-base/wiki).

For specific tools, see docs.

To report a bug or an issue, submit an issue. 

## EspoCRM VMs

[scripts/create-espocrm-vms.py](scripts/create-espocrm-vms.py) creates N Azure VMs in
one resource group, attached to an existing VNET, installs EspoCRM (HTTP, site URL =
public IP), installs optional extensions and creates the configured training users.
Run from the repository root:

```powershell
uv run .\scripts\create-espocrm-vms.py -g my-rg --vnet my-vnet -n 3 --espo-version 10.0.11
# or: pip install openpyxl; python .\scripts\create-espocrm-vms.py ...
```

Useful options (use `--help` for all of them):

- `--espo-version 10.x.y`: pin an EspoCRM version (default: latest image).
- `--language fr_FR`: system language (default: `en_US`).
- `--extension path\to\extension.zip`: install an extension (repeatable, in order).
- `--2fa`: enable and require 2FA (TOTP) for all users, including admins. The admin
  must set up 2FA at first login; the training users get 2FA set up automatically and
  their TOTP secrets are saved in the Excel file. Off by default.

Sign in to Azure CLI first (`az login`) on the intended subscription. Azure requires MFA for create/update/delete operations; on Windows, if `az vm create` fails with `AADSTS50076`, sign in through the browser instead:

```powershell
az config set core.enable_broker_on_windows=false
az account clear
az login
```

The script writes an Excel file (`espocrm-vms-<timestamp>.xlsx`, or `-o`) with the VM and EspoCRM admin credentials and a "Users" sheet with the training users; it contains
plaintext passwords, so store it securely. It opens HTTP port 80 but creates no public
SSH rule or SSH key; use Bastion with the generated VM admin password.
