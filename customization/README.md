# EspoCRM customizations

Developer-focused examples and guides for extending EspoCRM. The examples include custom PHP classes, metadata, and client-side code; adapt them to your instance and back up existing files before applying changes.

## Guides and examples

- [Conditional options](conditionalOptions/README.md) — scripts and instructions for dependent enum options, including CSV-based cascading selections.
- [Duplicate checking](duplication/dupecheck.md) — add duplicate checks for custom fields, with an example implementation for Contacts.
- [Field validation](fieldValidation/fieldValidation.md) — customize a field view to validate values with a regular expression.
- [Global filters](globalFilters/globalFilter.md) — create a custom primary filter that is available to all users.
- [Report date runtime filters on "All"](reportRuntimeFilterAll/README.md) — extension that adds an "All" (no filter) option to Date/DateTime runtime filters of Advanced Pack reports and Report dashlets, and makes it the starting value instead of Current Year.
- [Non-deletable entities and fields](entities_nondeletable.md) — mark custom entities or fields as non-custom so they cannot be deleted in the interface.

## Data retention exports

The [data retention folder](dataRetention/) contains CSV exports for a BPMN flowchart and a report. A copy of the BPMN flowchart export is also available at the [customization root](Export_BpmnFlowchart_DataRetention.csv).
