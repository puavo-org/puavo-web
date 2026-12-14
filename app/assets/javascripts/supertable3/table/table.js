// Various high-level table operations

import { _tr } from "../../common/utils.js";
import { buildTable } from "./table_builder.js";
import { getTableById } from "./main.js";
import * as Pagination from "./pagination.js";
import * as Data from "./data";
import * as UI from "./ui.js";

// Returns true if the table is "busy", ie. it's updating itself, or a mass operation is underway.
// The table data or rows must not be modified while it's busy.
export const isBusy = table => table.updating || table.processing;

// Retrieves the table body element
export const getBody = table => table.container.querySelector("table.stTable tbody#data");

// Retrieves the actual table rows
export const getRows = table => getBody(table).querySelectorAll("tr");

// Updates the "status bar" numbers (total rows, selected rows, etc.) and
// some selection-dependent button states
export function updateStats(table)
{
    const totalRows = table.data.transformed.length,
          visibleRows = table.data.current.length;

    let parts = [];

    parts.push(_tr("status.visible_rows", { visible: visibleRows, total: totalRows }));

    if (table.settings.enableFiltering)
        parts.push(_tr("status.filtered_rows", { count: totalRows - visibleRows }));

    if (table.settings.enableSelection)
        parts.push(_tr("status.selected_rows", { count: table.data.selectedItems.size }));

    table.container.querySelector("table.stTable thead tr#controls section#stats").innerText = parts.join(", ");
}

// Enables or disables the table itself, ie. makes everything in it not clickable. This is done
// when a mass operation starts, to prevent the user from modifying the table in any way, or
// clicking any buttons in it. You don't want to disturb the table during mass operations...
export function enableTable(table, isEnabled)
{
    const headers = table.container.querySelector("table.stTable thead tr#headers"),
          body = getBody(table);

    // TODO: This is a hack. All links need to be disabled and this is the only quick way I know that works.
    headers.classList.toggle("user-select-none", !isEnabled);
    body.classList.toggle("user-select-none", !isEnabled);
    headers.classList.toggle("pointer-events-none", !isEnabled);
    body.classList.toggle("pointer-events-none", !isEnabled);
}

export function beginUpdate(table)
{
    Data.clearRowSelections(table.data);
    table.updating = true;
    UI.enableUI(table, false);
    enableTable(table, false);
}

export function endUpdate(table)
{
    table.updating = false;
    UI.enableUI(table, true);
    enableTable(table, true);
    updateStats(table);
}

// Takes the currently cached transformed data, filters, sorts and displays it
export function updateTable(table)
{
    console.log("updateTable(): table update begins");

    UI.enableUI(table, false);
    table.updating = true;

    const t0 = performance.now();

    // Filter
    let filtered = [];

    if (table.settings.enableFiltering && table.filters.enabled && table.filters.program) {
        filtered = Data.filterRows(table.columns.definitions,
                                   table.data.transformed,
                                   table.filters.program,
                                   table.filters.reverse);
    } else {
        // Filtering is not enabled, build an array that contains all rows
        filtered = Array.from(Array(table.data.transformed.length).keys());
    }

    const t1 = performance.now();

    // Sort
    const t2 = performance.now();

    const collator = new Intl.Collator(
        table.settings.locale,
        {
            usage: "sort",
            sensitivity: "accent",
            ignorePunctuation: true,
            numeric: true,                  // I really like this one
        }
    );

    table.data.current = Data.sortRows(table.columns.definitions, table.sorting, collator, table.data.transformed, filtered);

    const t3 = performance.now();

    console.log(`Data filtering: ${t1 - t0} ms`);
    console.log(`Data sorting: ${t3 - t2} ms`);

    if (table.settings.enablePagination) {
        Pagination.calculatePagination(table.data, table.paging);
        Pagination.updatePageCounter(table);
        Pagination.enableControls(table);
    }

    // Rebuild the table
    buildTable(table);
    endUpdate(table);

    console.log("updateTable(): table update complete");
}

// Takes the plain text returned by the server and, if possible, turns it into JSON
// and transforms it into usable data. Does not rebuild the table.
function parseServerResponse(table, textData, startTime)
{
    console.log("parseServerResponse(): begin");

    const t0 = performance.now();
    let raw = null;

    // try...catch won't work as expected inside fetch(), so do all JSON parsing and error handling here
    try {
        raw = JSON.parse(textData);
    } catch (e) {
        // The server responded with something that isn't JSON
        UI.enableUI(table, true);
        UI.setError(table, e);
        console.log(e);

        return false;
    }

    console.log(`parseServerResponse(): JSON parsing took ${performance.now() - t0} ms`);
    Data.transformRawData(table, raw);

    console.log("parseServerResponse(): done");
    return true;
}

// Retrieve data from the server and process it
export function fetchDataAndUpdate(table)
{
    beginUpdate(table);

    const startTime = performance.now();

    // Static or dynamic data?
    if (table.settings.staticData) {
        console.log("fetchDataAndUpdate(): static data only");

        Data.transformRawData(table, table.settings.staticData);
        updateTable(table);
        endUpdate(table);
        return;
    }

    // Don't pass the table to the promise chain to avoid unnecessary references
    const tableID = table.id;

    // Do a network request for the data
    let networkError = null;

    console.log("fetchDataAndUpdate(): sending a network request");

    fetch(table.settings.dynamicData)
        .then(response => {
            if (response.status != 200) {
                networkError = response.status;
                throw new Error(response);
            }

            if (!response.ok) {
                UI.setError(getTableById(tableID), _tr('network_error') + response.statusText);
                throw new Error(response);
            }

            return response;
        })
        .then(response => response.text())
        .then(textData => {
            console.log(`fetchDataAndUpdate(): network request: ${performance.now() - startTime} ms`);

            const t = getTableById(tableID);

            if (parseServerResponse(t, textData))
                updateTable(t);
        }).catch(error => {
            const t = getTableById(tableID);

            if (networkError === null)
                UI.setError(t, error);
            else UI.setError(t, _tr('network_error') + networkError);

            console.log(error);
            endUpdate(t);
        });
}
