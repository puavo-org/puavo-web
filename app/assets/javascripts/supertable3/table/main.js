import { SortOrder, DEFAULT_ROWS_PER_PAGE, BATCH_SIZE } from "./constants.js";
import { loadSettings, saveSettings } from "./settings.js";
import { isNullOrUndefined, isObject } from "./utils.js";
import * as Data from "./data";
import { onWorkerMessage } from "./mass_operations.js";
import * as Table from "./table.js";
import * as UI from "./ui.js";

// These formatters are exported into the public namespace
export const ST_DATE_FORMATTER = Intl.DateTimeFormat(getTimeFormatterLocale(), {
    weekday: "short",
    year: "numeric",
    month: "numeric",
    day: "numeric",
    timeZone: document.documentElement.dataset.intlTimezone
});

export const ST_TIMESTAMP_FORMATTER = Intl.DateTimeFormat(getTimeFormatterLocale(), {
    weekday: "short",
    year: "numeric",
    month: "numeric",
    day: "numeric",
    hour: "numeric",
    minute: "numeric",
    second: "numeric",
    hour12: false,
    timeZone: document.documentElement.dataset.intlTimezone
});

// Table registry for worker thread message routing
const superTableRegistry = {};

function registerSuperTable(id, table)
{
    console.log(`Registering SuperTable instance "${id}"`);

    if (id in superTableRegistry) {
        console.error(`registerSuperTable(): Instance ID "${id}" already used!`);
        return false;
    }

    superTableRegistry[id] = table;
    return true;
}

export const getTableById = id => superTableRegistry[id];

// Sets up the message routing for the worker thread
function setupWorkerThreadMessageRouting(worker)
{
    worker.onmessage = e => {
        if (e.data.id in superTableRegistry)
            return onWorkerMessage(superTableRegistry[e.data.id], e);

        console.error(`setupWorkerThreadMessageRouting(): table ID "${e.data.id}" not registered, don't know where to route the message "${e.data.message}"`);
    };
}

// Validates the parameters passed to the table class
function validateParameters(container, settings)
{
    if (isNullOrUndefined(container)) {
        console.error("this.container is null or undefined");
        return false;
    }

    const fatalError = msg => container.innerHTML = `<p class="stError">${msg}</p>`;

    if (!isObject(settings.columnDefinitions) || Object.keys(settings.columnDefinitions).length == 0) {
        fatalError("settings.columnDefinitions is missing or invalid (not an object)");
        return false;
    }

    if (!Array.isArray(settings.defaultColumns) || settings.defaultColumns.length == 0) {
        fatalError("settings.defaultColumns is missing, not an array, or empty");
        return false;
    }

    if (!isObject(settings.defaultSorting)) {
        fatalError("settings.defaultSorting is missing or invalid (not an object)");
        return false;
    }

    // Ensure we have at least one data source
    if (isNullOrUndefined(settings.staticData) && isNullOrUndefined(settings.dynamicData)) {
        fatalError("No data source defined (staticData and dynamicData are both missing)");
        return false;
    }

    // The default columns parameter MUST be correct at all times
    for (const c of settings.defaultColumns) {
        if (!(c in settings.columnDefinitions)) {
            fatalError(`Default column "${c}" is not in the column definitions`);
            return false;
        }
    }

    // The default sorting column and direction must be valid
    if (!(settings.defaultSorting.column in settings.columnDefinitions)) {
        fatalError(`Invalid default sorting column "${settings.defaultSorting.column}"`);
        return false;
    }

    if (![SortOrder.ASCENDING, SortOrder.DESCENDING].includes(settings.defaultSorting.dir)) {
        fatalError(`Invalid or unknown default sorting direction "${settings.defaultSorting.dir}".`);
        return false;
    }

    return true;
}

export class SuperTable {

constructor(container, settings, worker = null)
{
    this.id = settings.id;
    this.container = container;

    if (worker) {
        setupWorkerThreadMessageRouting(worker);
        this.worker = worker;
    }

    if (!validateParameters(this.container, settings))
        return;

    // Register this table instance for worker thread message routing
    if (!registerSuperTable(settings.id, this))
        return;

    // ----------------------------------------------------------------------------------------------
    // Data

    // Main settings
    this.settings = {
        // Sorting locale
        locale: settings.locale ?? "en-US",

        // Prefix for CSV exporting
        csvPrefix: settings.csvPrefix ?? "unknown",

        // Load settings, apply defaults if omitted
        enableExport: settings.enableExport ?? true,
        enableColumnEditing: settings.enableColumnEditing ?? true,
        enableSelection: settings.enableSelection ?? true,
        enableFiltering: settings.enableFiltering ?? true,
        enablePagination: settings.enablePagination ?? true,

        // Static source for data
        staticData: settings.staticData ?? null,

        // URL where to get data dynamically
        dynamicData: settings.dynamicData,

        // Which expanding tool panes are open (names)
        show: [],
    };

    // User-supplied functions and callbacks
    this.user = {
        // There are two modes: direct LDAP ingestion, and custom. The custom is the old mechanism where you
        // converted the data to an easily-usable format server-side and used it as-is. The direct LDAP ingestion
        // mode can directly handle raw dumps of LDAP's arrays-of-arrays format. For every table, you must choose
        // which mode you'll be in, and you can't have both at the same time.
        datamode: settings.datamode ?? "direct",        // either "direct" or "custom"

        // Direct LDAP ingestion callbacks
        preparseFunction: typeof(settings.preparseFunction) == "function" ? settings.preparseFunction : null,
        postparseFunction: typeof(settings.postparseFunction) == "function" ? settings.postparseFunction : null,

        // Custom parser callbacks
        preFilterFunction: typeof(settings.preFilterFunction) == "function" ? settings.preFilterFunction : null,

        // Optional callback functions for populating the rightmost "actions" column and
        // handling middle mouse clicks.
        actions: typeof(settings.actions) == "function" ? settings.actions : null,
        open: typeof(settings.openCallback) == "function" ? settings.openCallback : null,

        // Mass row selections
        massSelects: Array.isArray(settings.massSelects) ? settings.massSelects : [],

        // Mass operations
        massOperations: Array.isArray(settings.massOperations) ? settings.massOperations : [],

        // The URL where mass operations are sent to
        massOperationsEndpoint: typeof(settings.massOperationsEndpoint) == "string" ? settings.massOperationsEndpoint : null,
    };

    // Current table data
    this.data = {
        // Data that has been transformed from the almost-raw database dump. The transformation
        // is done only once, when the data is loaded from the server (either static or dynamic).
        // The transformed data contains multiple copies of every value, each with different
        // meanings and uses (some data is displayed to the user and it gets "pretty-printed"
        // and formatted nicely, while other data is used only for sorting and filtering, and so
        // on). This is an array of objects. Each array element is one row in the table, and
        // the object members can be in whatever order they happen to be; it does not have to
        // match the table column order. Always access this array through "current" array below!
        transformed: [],

        // A lookup table to "transformed". Stores the indexes of the currently visible table
        // rows (pagination is ignored), in the order they are (based on the current sorting
        // column and order). So always write "this.data.transformed[this.data.current[N]]"
        // when you need to access row data.
        current: [],

        // Item IDs (puavoIds) for mass tools. The ID ordering does not matter.
        selectedItems: new Set(),
        successItems: new Set(),
        failedItems: new Set(),
    };

    // Current table columns
    this.columns = {
        definitions: settings.columnDefinitions,
        order: settings.columnOrder || [],
        defaults: [...settings.defaultColumns],
        current: [...settings.defaultColumns],      // overridden if saved settings exist
        defaultSorting: settings.defaultSorting,
    };

    // Current sorting
    this.sorting = {...settings.defaultSorting};    // overridden if saved settings exist

    // Current filters
    this.filters = {
        enabled: false,
        reverse: false,
        advanced: false,
        presets: settings.filterPresets || [{}, {}],
        defaults: settings.defaultFilter || [[], []],
        filters: null,                              // overridden if saved settings exist
        string: null,                               // ditto
        program: null,                              // the current (compiled) filter program
    };

    // Pagination state
    this.paging = {
        rowsPerPage: settings.defaultRowsPerPage ?? DEFAULT_ROWS_PER_PAGE,
        numPages: 0,
        currentPage: 0,
        firstRowIndex: 0,     // used to compute table row numbers during selections and mass operations
        lastRowIndex: 0,
    };

    // Index of the previously clicked table row (in the current page), -1 if nothing.
    // Used when doing Shift+LMB range selections.
    this.previousRow = -1;

    // A child class that implements the filter editor. Everything it does happens inside its
    // own container DIV element that is shown or hidden independently of the editor.
    this.filterEditor = null;

    // Current mass operation data
    this.massOperation = {
        // The user-supplied definition for this mass operation
        definition: null,

        // The user-supplied handler class that actually does the mass operation (the SuperTable
        // code only sets up everything, its the user code that actually does the operation)
        handler: null,

        // Used during an on-going mass operation to track the state of each selected table row
        singleShot: false,
        parameters: null,
        rows: [],
        pos: 0,
        prevPos: 0,
    };

    // State
    this.updating = false;
    this.processing = false;
    this.stopRequested = false;

    // ----------------------------------------------------------------------------------------------

    // There's no point in permitting row selection if there are no mass tools
    if (this.settings.enableSelection && (this.user.massOperations.length == 0 || this.user.massOperationsEndpoint == null)) {
        console.warn("Row selection has been enabled, but no mass operations (or the mass operations endpoint) have been defined. Disabling row selection.");
        this.settings.enableSelection = false;
    }

    // If the web worker thread is not present, disable mass tools
    if (this.settings.enableSelection && !this.worker) {
        console.warn("No worker thread present, row selections disabled");
        this.settings.enableSelection = false;
    }

    // Load stored settings
    loadSettings(this);

    // Validate the current sorting column and ensure it is in the currently visible columns
    if (!this.columns.current.includes(this.sorting.column)) {
        // FIXME: What happens if the first column has ColumnFlag.NOT_SORTABLE flag?
        // FIXME: What happens if there are no sortable columns at all?
        console.warn(`The initial sorting column "${this.sorting.column}" isn't visible, ` +
                     `using the first available ("${this.columns.current[0]}")`);
        this.sorting.column = this.columns.current[0];
    }

    // ----------------------------------------------------------------------------------------------
    // Build the user interface

    UI.build(this);

    // ----------------------------------------------------------------------------------------------
    // Setup filtering. Can't do this earlier, because the filter editor object won't
    // exist before buildUI() is finished.

    if (this.settings.enableFiltering) {
        let advanced = this.filters.string;

        if (typeof(advanced) != "string" || advanced == "")
            advanced = settings.initialFilter;

        this.filterEditor.setTraditionalFilters(this.filters.filters);
        this.filterEditor.setAdvancedFilter(advanced);

        // Can't call setFilter() here, because it attempts to update the table...
        // and we don't have any table data yet!
        this.filters.program = this.filterEditor.getFilterProgram();

        this.filterEditor.updatePreview();
    }

    // ----------------------------------------------------------------------------------------------
    // Do the initial data fetch and table update

    saveSettings(this);

    Table.fetchDataAndUpdate(this);
}

// --------------------------------------------------------------------------------------------------
// --------------------------------------------------------------------------------------------------
// FILTERS

// Called from the filter editor whenever a change to the filters have been made
saveFilters()
{
    this.filters.filters = this.filterEditor.getTraditionalFilters();
    this.filters.string = this.filterEditor.getAdvancedFilter();
    this.filters.advanced = this.filterEditor.isAdvancedMode();

    saveSettings(this);
    this.filterEditor.updatePreview();
}

// Called when a filtering settings have changed enough to force the table to be updated
updateFiltering()
{
    this.filters.program = this.filterEditor.getFilterProgram();

    if (this.filters.enabled) {
        Data.clearRowSelections(this.data);
        Table.updateTable(this);
    }
}

toggleFiltersEnabled(e)
{
    this.filters.enabled = e.target.checked;
    saveSettings(this);

    Data.clearRowSelections(this.data);
    Table.updateTable(this);
}

toggleFiltersReverse(e)
{
    this.filters.reverse = e.target.checked;
    saveSettings(this);

    if (this.filters.enabled) {
        Data.clearRowSelections(this.data);
        Table.updateTable(this);
    }
}

}   // class SuperTable
