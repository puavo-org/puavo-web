import { _tr } from "../../common/utils.js";
import { create, getTemplate } from "../../common/dom.js";

import { setupColumnEditor } from "./column_editor.js";
import { FilterEditor } from "../filters/editor/fe_main.js";
import { saveSettings } from "./settings.js";
import * as Export from "./export.js";
import * as Mass from "./mass_operations.js";
import * as Pagination from "./pagination.js";
import * as Table from "./table.js";
import { getTableById } from "./main.js";
import { setupRowSelections } from "./row_selection.js";

// Sets and shows the error message
export function setError(table, html)
{
    const e = table.container.querySelector("div.stError");

    e.innerHTML = `${html}. ${_tr('see_console_for_details')}`;
    e.classList.remove("hidden");
}

export function resetError(table)
{
    const e = table.container.querySelector("div.stError");

    e.innerText = "";
    e.classList.add("hidden");
}

// Rotates the pane open/close toggle arrow
export function toggleArrow(element)
{
    if (!element) {
        console.warning("toggleArrow(): element is NULL");
        return;
    }

    const label = element.parentNode;

    if (!label || label.tagName != "LABEL") {
        console.warning("toggleArrow(): the element's parent is not a label node");
        return;
    }

    // ewww
    label.nextSibling.nextSibling.innerText = element.checked ? "▼" : "▶";
}

export function build(table)
{
    // Can't assume the container DIV already has the required styles
    table.container.classList.add("superTable", "flex-rows", "gap-10px");

    table.container.appendChild(create("div", { cls: ["stError", "hidden"]}));

    const frag = getTemplate("tableControls");

    // Setup event handling for the elements that are visible
    Export.setup(table, frag);
    setupColumnEditor(table, frag);

    // Setup filtering
    if (table.settings.enableFiltering) {
        const enabled  = frag.querySelector(`thead section#filteringControls input#enabled`);

        enabled.checked = table.filters.enabled;
        enabled.addEventListener("click", e => table.toggleFiltersEnabled(e));

        const reverse  = frag.querySelector(`thead section#filteringControls input#reverse`);

        reverse.checked = table.filters.reverse;
        reverse.addEventListener("click", e => table.toggleFiltersReverse(e));

        const show = frag.querySelector("thead section input#editor");

        frag.querySelector("thead div#top input#editor").addEventListener("click", e => {
            table.filterEditor.setVisibility(e.target.checked);
            toggleArrow(e.target);
            saveSettings(getTableById(table.id));
        });

        // Construct the filter editor
        table.filterEditor = new FilterEditor(table,
                                              frag.querySelector("thead div#filteringContainer"),
                                              frag.querySelector("thead div#filteringPreview"),
                                              table.columns.definitions,
                                              table.filters.presets,
                                              table.filters.defaults,
                                              table.filters.advanced);

        // Expand the tool pane immediately
        if (table.settings.show.includes("filters")) {
            show.checked = true;
            table.filterEditor.setVisibility(true);
        }

        toggleArrow(show);
    } else {
        // Remove all filtering stuff from the view
        frag.querySelector("thead section#filteringControls").remove();
        frag.querySelector("div#filteringPreview").remove();
    }

    setupRowSelections(table, frag);
    Mass.setupMassTools(table, frag);

    // Setup pagination
    if (table.settings.enablePagination)
        Pagination.initialize(table, frag);
    else frag.querySelector("section#paging")?.remove();

    // If the tools section is completely empty, remove it
    if (!table.settings.enableExport && !table.settings.enableColumnEditing && !table.settings.enableSelection)
        frag.querySelector("thead section#tools").remove();

    // Insert the empty table template on the page
    table.container.appendChild(frag);

    if (table.settings.dynamicData) {
        // Display the load animation. This gets overwritten with actual data once
        // the table is loaded. Assume the table has less than 1000 columns.
        Table.getBody(table).innerHTML = `<tr><td colspan="999"><img src="/images/spinner.svg" class="spinner"></td></tr>`;
    }
}

// Enable/disable UI elements. Called during updates, mass operations, etc. to
// prevent the user from initiating multiple overlapping/interfering actions.
export function enableUI(table, isEnabled)
{
    if (table.settings.enableExport)
        table.container.querySelector(`button#export`).disabled = !isEnabled;

    if (table.settings.enableColumnEditing)
        table.container.querySelector(`button#columns`).disabled = !isEnabled;

    if (table.settings.enablePagination)
        Pagination.enableControls(table, isEnabled);

    if (table.settings.enableFiltering) {
        const controls = table.container.querySelector("thead tr#controls section#filteringControls");

        for (const id of ["editor", "enabled", "reverse"])
            controls.querySelector(`input#${id}`).disabled = !isEnabled;

        table.filterEditor.enableOrDisable(isEnabled);
    }

    if (table.settings.enableSelection) {
        table.container.querySelector(`button#rows`).disabled = !isEnabled;
        table.container.querySelector("thead tr#controls section#massSpan input").disabled = !isEnabled;
        table.container.querySelector("div.massControls select").disabled = !isEnabled;

        if (isEnabled)
            Mass.updateButtons(table);
        else {
            // Explicitly all disabled
            for (const id of ["start", "stop"])
                table.container.querySelector(`thead tr div#massContainer button#${id}`).disabled = true;
        }

        for (const b of table.container.querySelectorAll("div#massSelects button"))
            b.disabled = !isEnabled;
    }
}
