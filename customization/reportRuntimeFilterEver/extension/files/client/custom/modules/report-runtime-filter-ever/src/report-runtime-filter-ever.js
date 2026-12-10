/**
 * Makes "Ever" the starting value of Date/DateTime runtime filters in Advanced Pack reports (instead of
 * "Current Year"), for all users, while still letting users pick another period afterwards.
 *
 * Loaded on every page through app.client.scriptList
 * (see custom/Espo/Modules/ReportRuntimeFilterEver/Resources/metadata/app/client.json).
 */
(() => {
    // Espo Storage key format: 'espo-' + type + '-' + name; the report stores filters under ('state', 'report-filters-{id}').
    const STATE_KEY_PREFIX = 'espo-state-report-filters-';
    const JSON_PREFIX = '__JSON__:';

    // Kept under the same 'espo-state-' prefix so it is cleared together with the remembered report filters.
    // Bump the version suffix to run the migration again in every browser.
    const MIGRATION_FLAG_KEY = 'espo-state-custom-report-runtime-filter-ever-v1';

    /**
     * One-time conversion of filters already remembered in this browser from Current Year to Ever.
     */
    function migrateRememberedFilters(storage) {
        if (storage.getItem(MIGRATION_FLAG_KEY)) {
            return;
        }

        const keys = [];

        for (let i = 0; i < storage.length; i++) {
            const key = storage.key(i);

            if (key && key.startsWith(STATE_KEY_PREFIX)) {
                keys.push(key);
            }
        }

        keys.forEach(key => {
            const raw = storage.getItem(key) || '';

            let data;

            try {
                data = JSON.parse(raw.startsWith(JSON_PREFIX) ? raw.slice(JSON_PREFIX.length) : raw);
            } catch (e) {
                return;
            }

            if (!data || typeof data !== 'object') {
                return;
            }

            let changed = false;

            Object.values(data).forEach(item => {
                if (item && item.type === 'currentYear') {
                    item.type = 'ever';
                    changed = true;
                }
            });

            if (changed) {
                storage.setItem(key, JSON_PREFIX + JSON.stringify(data));
            }
        });

        storage.setItem(MIGRATION_FLAG_KEY, '1');
    }

    /**
     * Changes the built-in starting value (used when nothing is remembered) from Current Year to Ever.
     */
    function patchDefault(View) {
        const original = View && View.prototype && View.prototype.getFilterDefaultData;

        if (typeof original !== 'function') {
            console.warn('Report runtime filter "Ever" default not applied: getFilterDefaultData not found.');

            return;
        }

        View.prototype.getFilterDefaultData = function (name) {
            const data = original.call(this, name);
            const explicitType = this.filtersParams && this.filtersParams[name] && this.filtersParams[name].defaultType;

            if (data && data.type === 'currentYear' && !explicitType) {
                return {...data, type: 'ever'};
            }

            return data;
        };
    }

    try {
        migrateRememberedFilters(window.localStorage);
    } catch (e) {
        console.warn('Report runtime filter "Ever" migration failed.', e);
    }

    Espo.loader.requirePromise('modules/advanced/views/report/runtime-filters')
        .then(patchDefault)
        .catch(e => console.warn('Report runtime filter "Ever" default not applied.', e));
})();
