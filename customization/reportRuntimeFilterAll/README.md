# Start report date runtime filters on "All" instead of "Current Year"

EspoCRM v10 with the Advanced Pack. Version 1.0.1 was installed and verified on EspoCRM 10.0.11 with Advanced Pack 3.13.6.

When a report has a **Date** or **DateTime** field as a runtime filter, the Advanced Pack starts that filter on **Current Year**. This hides older records, and users don't always notice. This guide explains why that happens and why there is no setting for it. It also provides a small extension that adds an **All** option to these filters and makes it the starting value. All means no filter at all: every record is shown, including records where the date is empty. It works for all users, on the report page and in Report dashlets. Users can still pick Ever, Current Year or any other period, and their choice is remembered as usual.

## Why a code change is needed

We checked the EspoCRM documentation, the EspoCRM source code and the Advanced Pack client code before choosing this approach.

| Question | Finding |
|---|---|
| Is there a report or dashlet setting for the starting value? | No. The report editor only lets you choose *which* fields are runtime filters, not their starting value. The Report dashlet options have no such setting either. |
| Where does "Current Year" come from? | The Advanced Pack view `modules/advanced/views/report/runtime-filters`, method `getFilterDefaultData(name)`. For `date`, `datetime` and `datetimeOptional` fields it returns `{type: 'currentYear', field: name}`. |
| Is there a hidden option? | The same method first checks `filtersParams[name].defaultType`, but this is only filled in for the Advanced Pack's internal reports, not in the report editor or metadata, so we can't set it in a supported way. |
| Why not just use Ever? | Ever is not "no filter". EspoCRM turns the filter type `ever` into "field is not empty" ([ItemGeneralConverter.php](https://github.com/espocrm/espocrm/blob/10.0.11/application/Espo/Core/Select/Where/ItemGeneralConverter.php#L918)). For `createdAt` that is every record, but for a date that can be empty, Ever leaves those records out. |
| Can a filter be "off"? | Yes. The runtime-filters view collects each filter with `fieldView.fetchSearch() \|\| null`, and EspoCRM's SearchManager skips empty filters (`if (!defs) continue;`, [search-manager.ts](https://github.com/espocrm/espocrm/blob/10.0.11/client/src/search-manager.ts#L196)). A filter whose value is `null` adds no condition. The date field has no option that produces `null`, so we add one. |
| Where is the user's choice stored? | **Report page:** in the browser's localStorage under `espo-state-report-filters-{reportId}`, through EspoCRM's [storage.js](https://github.com/espocrm/espocrm/blob/10.0.11/client/src/storage.js). **Report dashlet:** in the dashlet option `filtersData`, saved in the user's preferences (`dashletsOptions`), in a dashboard template, in a portal, or in the default dashboard in Settings. Users on a dashboard template get the template's options through `forcedDashletsOptions` ([AppService.php](https://github.com/espocrm/espocrm/blob/10.0.11/application/Espo/Tools/App/AppService.php#L134)). In both places a stored `null` falls back to the starting value when the filter is shown again. |

So changing only the starting value is not enough: filters that were already remembered or saved in a dashlet as Current Year stay on Current Year. That is why the extension has two parts.

The Advanced Pack is closed source, so these findings come from its client code as installed on our dev instance. We can't link to it.

## What the extension does

1. **Browser script** ([report-runtime-filter-all.js](extension/files/client/custom/modules/report-runtime-filter-all/src/report-runtime-filter-all.js)), loaded on every page through `app.client.scriptList` ([client.json](extension/files/custom/Espo/Modules/ReportRuntimeFilterAll/Resources/metadata/app/client.json)). It wraps two methods of the Advanced Pack runtime-filters view:
   - `createFilter`: adds **All** at the top of the period list of every Date/DateTime runtime filter. When All is selected, the filter sends nothing, so no condition is applied. Ever, Is Empty, Current Year and the other periods stay available. List view search elsewhere in EspoCRM is not changed.
   - `getFilterDefaultData`: wherever it would start a filter on Current Year, it starts on All instead. A `defaultType` set by an internal report is respected.
   - Once per browser, it changes runtime filters already remembered as Current Year to All. A flag in localStorage makes sure this only runs once, so later choices are left alone.
   - If a future Advanced Pack version renames these methods, the script does nothing except log a warning in the browser console. Reports keep working with the normal Current Year default.
2. **Label** for the new option: "All" ([en_US](extension/files/custom/Espo/Modules/ReportRuntimeFilterAll/Resources/i18n/en_US/Global.json)) and "Alles" ([nl_NL](extension/files/custom/Espo/Modules/ReportRuntimeFilterAll/Resources/i18n/nl_NL/Global.json)), under `options.dateSearchRanges` like the built-in periods.
3. **Dashlet migration** ([DashletMigrator.php](extension/files/custom/Espo/Modules/ReportRuntimeFilterAll/Tools/DashletMigrator.php)).
   - Changes runtime filters from Current Year to All in Report dashlets saved in user preferences, dashboard templates, portals and the default dashboard in Settings.
   - Runs once automatically on install ([AfterInstall.php](extension/scripts/AfterInstall.php)) and then sets the config parameter `reportRuntimeFilterAllMigratedV2`. Version 1.0.1 uses a new marker so upgrading from 1.0.0 also updates dashlet filters still saved as Current Year; this one-time migration can reset a deliberate Current Year choice made since 1.0.0. After the migration, reinstalling or upgrading does not rerun it.
   - Can be run again by hand with the console command `php command.php report-runtime-filter-all`. Add `--dry-run` to only see what would change.

All files are in a module (`custom/Espo/Modules/ReportRuntimeFilterAll` and `client/custom/modules/report-runtime-filter-all`), so they survive EspoCRM upgrades and can be removed cleanly by uninstalling the extension. The module order is set to 16, after Advanced Pack (order 15), so the Advanced Pack bundle is registered before the script patches its report view.

## Install

1. Build the package: `python build.py`. This creates `report-runtime-filter-all-1.0.1.zip`.
2. In EspoCRM go to **Administration > Extensions** and upload the ZIP.
3. Check the log for a line starting with `Report Runtime Filter All:`. It lists how many dashlet filters were changed.
4. Ask users to reload the page.

## Test

1. Use a test report with two Date or DateTime runtime filters, for example `createdAt` and a date field that is empty on some records.
2. Open the report in a private browser window: both filters start on **All**, and the record count equals the count without any filter, including records with an empty date.
3. Pick **Ever** on the second filter: records with an empty date disappear. Pick **All** again: they come back.
4. A Report dashlet that was saved with Current Year shows all records after the install, and its options show **All**.
5. Pick another period, reload: your choice is kept.
6. Open a normal list view and its date filter: there is no All option there.

## Things to know

- **Converted choices:** the one-time conversion can't tell the built-in default from a deliberate choice, so a user who had picked Current Year themselves also gets All. They can pick Current Year again, and from then on it is kept.
- **Advanced Pack upgrades:** the script depends on internal methods of the Advanced Pack. After each Advanced Pack upgrade, repeat test steps 2 and 3 and check the browser console for a warning.
- **Open browser tabs:** a dashboard tab that was open during the install can save the old dashlet options back. If that happens, run `php command.php report-runtime-filter-all` again.
- **Load time:** module order ensures the Advanced Pack bundle is registered first. The script then loads that bundle to patch the report runtime-filter view; the browser caches it after the first page load.