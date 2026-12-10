/**
 * Makes "Ever" the starting value of the createdAt runtime filter in Advanced Pack reports,
 * for all users, while still letting users pick another period afterwards.
 *
 * Loaded on every page through app.client.scriptList (see custom/Espo/Modules/ReportCreatedAtEver/Resources/metadata/app/client.json).
 */
(() => {
    const FIELD = 'createdAt';

    // Espo Storage key format: 'espo-' + type + '-' + name; the report stores filters under ('state', 'report-filters-{id}').
    const STATE_KEY_PREFIX = 'espo-state-report-filters-';
    const JSON_PREFIX = '__JSON__:';

    // Kept under the same 'espo-state-' prefix so it is cleared together with the remembered report filters.
    // Bump the version suffix to run the migration again in every browser.
    const MIGRATION_FLAG_KEY = 'espo-state-custom-report-created-at-ever-v1';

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

            const item = data && data[FIELD];

            if (!item || item.type !== 'currentYear') {
                return;
            }

            item.type = 'ever';

            storage.setItem(key, JSON_PREFIX + JSON.stringify(data));
        });

        storage.setItem(MIGRATION_FLAG_KEY, '1');
    }

    /**
     * Changes the built-in starting value (used when nothing is remembered) from Current Year to Ever.
     */
    function patchDefault(View) {
        const original = View && View.prototype && View.prototype.getFilterDefaultData;

        if (typeof original !== 'function') {
            console.warn('Report createdAt "Ever" default not applied: getFilterDefaultData not found.');

            return;
        }

        View.prototype.getFilterDefaultData = function (name) {
            const data = original.call(this, name);
            const explicitType = this.filtersParams && this.filtersParams[name] && this.filtersParams[name].defaultType;

            if (name === FIELD && data && data.type === 'currentYear' && !explicitType) {
                return {type: 'ever', field: name};
            }

            return data;
        };
    }

    try {
        migrateRememberedFilters(window.localStorage);
    } catch (e) {
        console.warn('Report createdAt "Ever" migration failed.', e);
    }

    Espo.loader.requirePromise('modules/advanced/views/report/runtime-filters')
        .then(patchDefault)
        .catch(e => console.warn('Report createdAt "Ever" default not applied.', e));
})();
