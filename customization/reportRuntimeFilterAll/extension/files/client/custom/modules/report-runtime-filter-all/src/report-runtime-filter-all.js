/**
 * Adds an "All" option (no filter) to Date/DateTime runtime filters in Advanced Pack reports and makes it the
 * starting value instead of "Current Year", for all users. Users can still pick Ever or any other period afterwards.
 *
 * Loaded on every page through app.client.scriptList
 * (see custom/Espo/Modules/ReportRuntimeFilterAll/Resources/metadata/app/client.json).
 */
(() => {
    // Not a real search type: a filter set to it is sent as null, which the report and SearchManager skip.
    const ALL = 'all';

    // Espo Storage key format: 'espo-' + type + '-' + name; the report stores filters under ('state', 'report-filters-{id}').
    const STATE_KEY_PREFIX = 'espo-state-report-filters-';
    const JSON_PREFIX = '__JSON__:';

    // Kept under the same 'espo-state-' prefix so it is cleared together with the remembered report filters.
    // Bump the version suffix to run the migration again in every browser.
    const MIGRATION_FLAG_KEY = 'espo-state-custom-report-runtime-filter-all-v2';

    /**
     * One-time conversion of filters already remembered in this browser from Current Year to All.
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

            Object.keys(data).forEach(name => {
                if (data[name] && data[name].type === 'currentYear') {
                    data[name] = null;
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
     * Date/DateTime field views are the only ones whose search types include 'ever'.
     */
    function addAllOption(fieldView) {
        if (!fieldView || !Array.isArray(fieldView.searchTypeList)) {
            return;
        }

        if (!fieldView.searchTypeList.includes('ever') || fieldView.searchTypeList.includes(ALL)) {
            return;
        }

        fieldView.searchTypeList = [ALL, ...fieldView.searchTypeList];

        const originalFetchSearch = fieldView.fetchSearch;

        fieldView.fetchSearch = function () {
            if (this.fetchSearchType() === ALL) {
                return null;
            }

            return originalFetchSearch.apply(this, arguments);
        };
    }

    function patch(View) {
        const proto = View && View.prototype;

        if (!proto || typeof proto.getFilterDefaultData !== 'function' || typeof proto.createFilter !== 'function') {
            console.warn('Report runtime filter "All" not applied: Advanced Pack runtime-filters view has changed.');

            return false;
        }

        const originalGetFilterDefaultData = proto.getFilterDefaultData;
        const originalCreateFilter = proto.createFilter;

        proto.getFilterDefaultData = function (name) {
            const data = originalGetFilterDefaultData.call(this, name);
            const explicitType = this.filtersParams && this.filtersParams[name] && this.filtersParams[name].defaultType;

            if (data && data.type === 'currentYear' && !explicitType) {
                return {...data, type: ALL};
            }

            return data;
        };

        // The field view is created (not yet rendered) when createFilter resolves.
        proto.createFilter = async function (name) {
            const result = await originalCreateFilter.apply(this, arguments);
            const key = `filter-${name}`;

            if (this.hasView(key)) {
                addAllOption(this.getView(key).getView('field'));
            }

            return result;
        };

        return true;
    }

    // Module order loads Advanced Pack's bundle registration before this request.
    Espo.loader.requirePromise('modules/advanced/views/report/runtime-filters')
        .then(View => {
            if (!patch(View)) {
                return;
            }

            try {
                migrateRememberedFilters(window.localStorage);
            } catch (e) {
                console.warn('Report runtime filter "All" migration failed.', e);
            }
        })
        .catch(e => console.warn('Report runtime filter "All" not applied.', e));
})();
