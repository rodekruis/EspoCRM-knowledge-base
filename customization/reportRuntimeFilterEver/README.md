# Start report runtime filters on "Ever" instead of "Current Year"

EspoCRM v10 with the Advanced Pack (built and tested against EspoCRM 10.0.11).

When a report has a **Date** or **DateTime** field as a runtime filter, the Advanced Pack starts that filter on **Current Year**. For a filter on `createdAt` this hides older records, and users don't always notice. This guide explains why that happens, why there is no setting for it, and provides a small extension that makes **Ever** the starting value for `createdAt`. It works for all users, both on the report page and in Report dashlets. Users can still pick another period afterwards, and their choice is remembered as usual.

## Why a code change is needed

We checked the EspoCRM documentation, the EspoCRM source code and the Advanced Pack client code before choosing this approach.

| Question | Finding |
|---|---|
| Is there a report or dashlet setting for the starting value? | No. The report editor only lets you choose *which* fields are runtime filters, not their starting value. The Report dashlet options have no such setting either. |
| Where does "Current Year" come from? | The Advanced Pack view `modules/advanced/views/report/runtime-filters`, method `getFilterDefaultData(name)`. For date and datetime fields it returns `{type: 'currentYear', field: name}`. |
| Is there a hidden option? | The same method first checks `filtersParams[name].defaultType`, but this is not exposed in the report editor or in metadata, so we can't set it in a supported way. |
| What is "Ever" internally? | The filter type `ever`. For `createdAt` it returns the same records as no filter, because every record has a creation date. |
| Where is the user's choice stored? | **Report page:** in the browser's localStorage under `espo-state-report-filters-{reportId}`, through EspoCRM's [storage.js](https://github.com/espocrm/espocrm/blob/10.0.11/client/src/storage.js). **Report dashlet:** in the dashlet option `filtersData`, saved in the user's preferences (`dashletsOptions`), in a dashboard template, in a portal, or in the default dashboard in Settings. Users on a dashboard template get the template's options through `forcedDashletsOptions` ([AppService.php](https://github.com/espocrm/espocrm/blob/10.0.11/application/Espo/Tools/App/AppService.php#L134)). |

So changing only the starting value is not enough: filters that were already remembered or saved in a dashlet as Current Year stay on Current Year. That is why the extension has two parts.

The Advanced Pack is closed source, so these findings come from its client code as installed on our dev instance. We can't link to it.

## What the extension does

1. **Browser script** ([report-created-at-ever.js](extension/files/client/custom/modules/report-created-at-ever/src/report-created-at-ever.js)), loaded on every page through `app.client.scriptList` ([client.json](extension/files/custom/Espo/Modules/ReportCreatedAtEver/Resources/metadata/app/client.json)).
   - Wraps `getFilterDefaultData`: for `createdAt` it returns `{type: 'ever'}` instead of Current Year. All other fields keep the normal behaviour.
   - Once per browser, changes `createdAt` filters already remembered as Current Year to Ever. A flag in localStorage makes sure this only runs once, so later choices are left alone.
   - If a future Advanced Pack version renames the method, the script does nothing except log a warning in the browser console. Reports keep working with the normal Current Year default.
2. **Dashlet migration** ([DashletMigrator.php](extension/files/custom/Espo/Modules/ReportCreatedAtEver/Tools/DashletMigrator.php)).
   - Changes `createdAt` from Current Year to Ever in Report dashlets saved in user preferences, dashboard templates, portals and the default dashboard in Settings.
   - Runs once automatically on install ([AfterInstall.php](extension/scripts/AfterInstall.php)) and then sets the config parameter `reportCreatedAtEverMigrated`, so reinstalling or upgrading the extension doesn't undo choices users made later.
   - Can be run again by hand with the console command `php command.php report-created-at-ever`. Add `--dry-run` to only see what would change.

All files are in a module (`custom/Espo/Modules/ReportCreatedAtEver` and `client/custom/modules/report-created-at-ever`), so they survive EspoCRM upgrades and can be removed cleanly by uninstalling the extension.

## Install

1. Build the package: `python build.py`. This creates `report-created-at-ever-1.0.0.zip`.
2. In EspoCRM go to **Administration > Extensions** and upload the ZIP.
3. Check the log for a line starting with `Report createdAt Ever:`. It lists how many dashlets were changed.
4. Ask users to reload the page.

## Test

1. Add `createdAt` as a runtime filter to a test report.
2. Open the report in a private browser window: the filter starts on **Ever**.
3. A Report dashlet that was saved with Current Year shows **Ever** after the install.
4. Pick another period, reload: your choice is kept.

## Things to know

- **Other date fields:** to use Ever for all date and datetime runtime filters, remove the `name === FIELD &&` condition in the browser script.
- **Advanced Pack upgrades:** the script depends on an internal method of the Advanced Pack. After each Advanced Pack upgrade, repeat test step 2 and check the browser console for a warning.
- **Open browser tabs:** a dashboard tab that was open during the install can save the old dashlet options back. If that happens, run `php command.php report-created-at-ever` again.
- **Load time:** the script loads the Advanced Pack client code at startup instead of on first use. This only affects the first page load, after that the browser caches it.
