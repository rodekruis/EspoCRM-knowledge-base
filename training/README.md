# EspoCRM administrator training
 
A five-day, hands-on training for National Society (NS) IT and IM staff who administer EspoCRM. The slide decks exist in English and French, one deck per day. This guide covers what you need to run them: the agenda, the learning objectives, the setup, and how to create the training instances.

## Material

- [Slides (English)](https://rodekruis.sharepoint.com/sites/510-Staff-DataandDigitalLiteracy/_layouts/15/guestaccess.aspx?share=IgCyezHJMo9PSpuE3lWe9XBlAQB_SCPXaEKl9V2Vgi1a7No&e=Dfyatm)
- [Slides (French)](https://rodekruis.sharepoint.com/sites/510-Staff-DataandDigitalLiteracy/_layouts/15/guestaccess.aspx?share=IgBsPiNjVaIeTaVdmxmEcZMpAX0ozRUgDueRhRQey_vyxc4&e=vr9f86)
- [Script to create the VMs](https://github.com/rodekruis/EspoCRM-knowledge-base/blob/main/training/create-espocrm-vms-training.py)

## Learning objectives
 
The training covers three levels of administration. Levels 1 and 2 target routine tasks; level 3 is an introduction, so that participants can handle routine server tasks and know when to ask for help.
 
### Level 1: user support (Day 1)
 
By the end, participants can:
 
- log in with two-factor authentication (2FA) and help a user who has lost their phone;
- create a user with a team, a default team and a role;
- deactivate a user instead of removing them, and explain why;
- reset a password through the right channel.

### Level 2: system configuration (Days 1 to 3)
 
By the end, participants can:
 
- design an entity on paper with the programme team, then create it with fields, options and relationships;
- choose the right field type (Enum, Integer, Date, Link) to keep data clean;
- configure layouts, search filters, mass update and bottom panels;
- add dynamic logic (visible, required, read-only);
- set up teams and roles, and test who sees what;
- write formulas, build workflows and flowcharts (Advanced Pack);
- configure outbound email, notifications and email templates;
- build list and grid reports and share a dashboard with a team.

### Level 3: server administration (Day 4)
 
By the end, participants can:
 
- explain the four layers (virtual machine, Linux, Docker, EspoCRM) and what cron does;
- enable and check a backup, and restore from it;
- prepare and run an upgrade with a written checklist;
- use Action History to find out who did what;
- assess their own hosting with the BRAIN+S grid.
Days 4 and 5 also cover digital transformation, user-centred design, data responsibility (import and export), working with AI, and connecting KoboToolbox.

## Agenda
 
Times are proposals. Breaks are fixed: coffee 10:45, lunch 13:00, afternoon 15:30. Every day from Day 2 opens with a 15-minute quiz on the previous day, then 15 minutes on the questions participants left on post-its.
 
| Day | Content | Exercises (duration) |
|---|---|---|
| 1. Introduction, login, entities and fields | Welcome; NS use cases (10 min per NS); login and 2FA; users; entities, relationships and fields | 1. Account life cycle (45 min, pairs); 2. Model a distribution (75 min) |
| 2. Layouts, dynamic logic, roles and teams | Layouts and panels; dynamic logic; roles, teams and access | 3. Make the distribution usable (60 min); 4. Three conditions (45 min); 5. Who should see what? (60 min) |
| 3. Automation and reports | Formulas; workflows and flowcharts; email and notifications; reports and dashboards | 6. Two formulas (45 min); 7. Three flowcharts (60 min); 8. Email alert (45 min); 9. Dashboard (60 min) |
| 4. Server, hosting, user-centred digital and data | Server layers and cron; backups and upgrades; hosting options; digital transformation; user-centred design; data responsibility | 10. Upgrade checklist (75 min); hosting discussion with BRAIN+S (55 min); 11. Tricky import, anonymised export (60 min) |
| 5. AI, KoboToolbox and closing | Working with AI; Kobo REST service and kobo-connect; resources; evaluation and certificates | 12. Document the distribution with AI (30 min, pairs) |
 
Exercises 2 to 11 work on one running case: each NS group builds a **Distribution** entity (kits distributed after floods) and keeps improving it all week. Groups that fall behind can continue from a neighbouring group's instance.
 
Each deck starts with a hidden slide listing what is essential that day and what can be dropped if time runs short. Read it before each day.
 
Known timing gap: on Day 4 the agenda gives data responsibility 15 minutes (16:30 to 16:45), but the notes plan 60 minutes. Decide where the time comes from before the training.
 
## Setup
 
### Before the training
 
- **Create one EspoCRM instance per participant**, plus one for the facilitators and one spare. Create them with the script below.
- **Share credentials**: generated via the script, send them via e-mail to participants (instances will be deleted at the end of the training).
- **Authenticator app**: ask participants to install one (Google Authenticator, Microsoft Authenticator or Authy) before Day 1. 2FA is enforced on every instance, including for the admin.
- **Collect NS use cases**: send the Day 1 use-case template to each NS with a deadline. Fill in the placeholder slides ("[National Society]", "[NS 1]" and so on) when they come back.
- **Replace placeholders in the decks**: venue and dates on the title slides, demo address and user name (Day 1), co-facilitating NS, evaluation form link or QR code (Day 5), AI tool (Day 5).
 
### Exercise data and other material
 
- `Exercise files/Day4_Exercise11_distributions_to_import.csv` (French: `Fichiers exercices/J4_Exercice11_distributions_a_importer.csv`): 31 rows, semicolon delimiter, UTF-8 with BOM. It contains planted errors and personal data on purpose. The answer key is in the speaker notes of the exercise 11 slide.
- A printed access matrix (people in rows, entities in columns) for exercise 5.
- Post-its, a flipchart for the hosting table (Day 4) and the challenges board (Day 1).
- Bastion access to each VM for exercise 10 (see below).
- A KoboToolbox project and account for the Day 5 demo, and an AI tool that can read images, allowed by the NSs' rules.

## Creating the instances with the script
 
[`training/create-espocrm-vms-training.py`](https://github.com/rodekruis/EspoCRM-knowledge-base/blob/main/training/create-espocrm-vms-training.py) creates N Azure VMs in one resource group on an existing VNET. For each VM it:
 
- installs EspoCRM with the official installer, over HTTP on the public IP;
- sets the system language and installs any extensions you pass;
- enables 2FA (TOTP) and makes it **required for all users, including the admin**;
- creates two regular training users, **Paul Mbarga** (`paulmbarga`) and **Fatou Rakoto** (`fatourakoto`), with random passwords and 2FA already set up. These are the two users in exercise 1.
- installs the advanced pack
It writes everything to an Excel file with two sheets: **EspoCRM VMs** (URL, admin credentials, VM admin credentials, status) and **Users** (training users' passwords and TOTP secrets). The file holds plain-text passwords: store it securely and delete it after the training.
 
### Prerequisites
 
- Azure CLI, signed in to the right subscription. On Windows, to get the MFA prompt in the browser:
```powershell
az config set core.enable_broker_on_windows=false
az account clear
az login
```
 
- An existing resource group and VNET. Use a resource group dedicated to the training, so you can delete everything afterwards.
- Python with `openpyxl` (`uv run` installs it, or `pip install openpyxl`).
### Main flags
 
| Flag | Default | Use it for |
|---|---|---|
| `-g`, `--resource-group` | required | Resource group for the VMs |
| `--vnet` | required | Existing VNET (`--subnet`, `--vnet-resource-group` if needed) |
| `-n`, `--count` | required | Number of instances |
| `--espo-version` | `latest` | Pin an older 10.x.y version so groups have something to upgrade in exercise 10 |
| `--language` | `en_US` | `fr_FR` for a French-language training (the French decks' labels and screenshots assume it) |
| `--manual-upgrade` | enabled | Set `adminUpgrade` to `true` in `data/config-internal.php`; use `--no-manual-upgrade` to leave it unchanged |
| `--extension` | none | Path to an extension zip, for example the Advanced Pack. Repeatable, installed in the given order |
| `--name-prefix`, `--start-index` | `espocrm`, `1` | Name a second batch without clashing with the first |
| `--size` | `Standard_D2alds_v7` | VM size |
| `-o`, `--output` | `espocrm-vms-<timestamp>.xlsx` | Excel file name |
 
2FA enforcement has no flag: it is always on. That matches Day 1, where everyone sets up 2FA at first login.
 
### Examples
 
English training, five groups plus a facilitator instance and a spare, Advanced Pack installed, on an older version for the upgrade exercise:
 
```bash
uv run training/create-espocrm-vms-training.py \
  -g rg-espocrm-training --vnet vnet-espocrm-training -n 7 \
  --espo-version 10.0.11 \
  --extension ./advanced-pack.zip \
  -o training-instances.xlsx
```
 
French training: add `--language fr_FR`.
 
Pick a version below the current release for `--espo-version` (10.0.11 is the example in the script; check the EspoCRM releases page).
 
The script exits with code 0 only if every VM reports "ok". Check the Status column in the Excel file.
 
### Access and the upgrade exercise
 
- **Web**: `http://<public-ip>`, from the Excel file. It is HTTP only, so use fictitious data only.
- **Server (exercise 10)**: there is no public SSH. Connect through **Azure Bastion** over the VNET, with the VM admin user (`azureuser` by default) and the generated password from the Excel file.
- **Upgrading a pinned instance**: the script pins the version in the Docker Compose image tags. Change the image tags to the target version before running `sudo /var/www/espocrm/command.sh upgrade`, otherwise the upgrade keeps the pinned version. Rehearse this once on the spare instance.

### After the training
 
The script has no delete option. Delete the VMs (or the dedicated resource group) in Azure, and delete the Excel files.
 