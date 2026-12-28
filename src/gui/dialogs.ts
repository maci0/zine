// The dialogs of the page: the common ones (color, open and save, font, print,
// page setup, find and replace), About and Shut Down. app.js loads this script
// with the first of them: see queueDialogMessage there. It uses the names app.js
// defines (div, sendMessage, showDialog and the rest), so it runs as a plain
// script after it, never as a module.
window.__zineDialogsReady = false;

Object.assign(ICON_ROWS, {
  folder16: [
    "................",
    "..jjjj..........",
    ".jkkkkj.........",
    ".jqqqqqjjjjjj...",
    ".jqqqqqqqqqqqK..",
    "jjjjjjjjjjjjjjK.",
    "jkkkkkkkkkkkksK.",
    "jkuuuuuuuqqqqsK.",
    "jkuuuuuqqqqqqsK.",
    "jkuuuqqqqqqqqsK.",
    "jkuqqqqqqqqqqsK.",
    "jkqqqqqqqqqqssK.",
    "jssssssssssssjK.",
    ".KKKKKKKKKKKKKK.",
    "................",
    "................",
  ],
  file16: [
    "..GGGGGGGGK.....",
    "..GWWWWWWWGK....",
    "..GWWWWWWWGvK...",
    "..GWBBBBWWGvFK..",
    "..GWWWWWWWKKKK..",
    "..GWWWWWWWWvvK..",
    "..GWGGGGGGGWvK..",
    "..GWWWWWWWWWvK..",
    "..GWGGGGGGWWvK..",
    "..GWWWWWWWWWvK..",
    "..GWGGGGGGGWvK..",
    "..GWWWWWWWWWvK..",
    "..GWGGGGWWWWvK..",
    "..GWWWWWWWWWvK..",
    "..GvvvvvvvvvvK..",
    "..KKKKKKKKKKKK..",
  ],
  up16: [
    "................",
    "..jjjj..........",
    ".jkkkkj.........",
    ".jqqqqqjjjjjj...",
    ".jqqqqqqqqwqqK..",
    "jjjjjjjjjwxwjjK.",
    "jkkkkkkkwxzzwqK.",
    "jkuuuuuwxzzzzwK.",
    "jkuuuuwxzzzzzzw.",
    "jkuuqqqwwxzzwwK.",
    "jkqqqqqqwxzzwsK.",
    "jssssssswxzzwsK.",
    ".KKKKKKKwxzzwKK.",
    "........wxzzw...",
    ".........www....",
    "................",
  ],
  back16: [
    "................",
    "................",
    ".......H........",
    "......HHK.......",
    ".....HHHK.......",
    "....HHgHKHHHHH..",
    "...HHgggHHHHHHK.",
    "..HHgggggggggHK.",
    ".HHggggggggggHK.",
    "..KHgggggggggHK.",
    "...KHgggHHHHHHK.",
    "....KHgHKKKKKK..",
    ".....KHHK.......",
    "......KHK.......",
    ".......K........",
    "................",
  ],
  desktop: [
    "................................",
    "................................",
    "................................",
    "..FFFFFFFFFFFFFFFFFFFFFFFFFFK...",
    "..FWWWWWWWWWWWWWWWWWWWWWWWWGKG..",
    "..FWFFFFFFFFFFFFFFFFFFFFFFFGKG..",
    "..FWFGGGGGGGGGGGGGGGGGGGGWFGKG..",
    "..FWFGKKKKKKKKKKKKKKKKKKFWFGKG..",
    "..FWFGKBBBBBBBBBBBBBBBBBFWFGKG..",
    "..FWFGKBBWWBByyBFFFFFDBBFWFGKG..",
    "..FWFGKBBWWBByyBFNNNNDBBFWFGKG..",
    "..FWFGKBBBBBBBBBFWWWWDBBFWFGKG..",
    "..FWFGKBBWWBBBBBFWWWWDBBFWFGKG..",
    "..FWFGKBBBBBBBBBDDDDDDBBFWFGKG..",
    "..FWFGKBBBBBBBBBBBBBBBBBFWFGKG..",
    "..FWFGKBBBBBBBBBBBBBBBBBFWFGKG..",
    "..FWFGKFFFFFFFFFFFFFFFFFFWFGKG..",
    "..FWFGKFGGGFFFFFFFFFFFFFFWFGKG..",
    "..FWFGFFFFFFFFFFFFFFFFFFFWFGKG..",
    "..FWFWWWWWWWWWWWWWWWWWWWWWFGKG..",
    "..FWFFFFFFFFFFFFFFFFFFFFFFFGKG..",
    "..FWFFFGGGGGFFFFFFFFFFgggFFGKG..",
    "..FGGGGGGGGGGGGGGGGGGGGGGGGGKG..",
    "..KKKKKKKKKKKKKKKKKKKKKKKKKKKG..",
    "...GGGGGGGGWGGGGGGGKGGGGGGGGGG..",
    "...........WFFFFFFFKG...........",
    "......WWWWWWWWWWWWWWWWWWK.......",
    "......WFFFFFFFFFFFFFFFFFKG......",
    "......WGGGGGGGGGGGGGGGGGKG......",
    "......KKKKKKKKKKKKKKKKKKKG......",
    ".......GGGGGGGGGGGGGGGGGGG......",
    "................................",
  ],
});

/** A one-line text box, 24px high for WCAG 2.5.8 around the 21px of the era. */
function dialogField(id, value, width, attrs) {
  return input({
    type: "text",
    class: "win2k-edit win2k-field",
    id,
    value,
    style: "width:" + width + "; min-height:24px;",
    ...attrs,
  });
}
/** The inline alert a dialog names its bad field in. */
function errorBox(id) {
  return div({ class: "win2k-error dlg-error", id, role: "alert", style: "display:none;" });
}
/** Show `text` in an error box, or hide the box when there is none. It is
 * emptied too: a field's description is read out even from a hidden element. */
function setError(box, text) {
  box.textContent = text;
  box.style.display = text ? "block" : "none";
}
function pushButton(text: string, onclick: any, attrs?: Record<string, any>) {
  return button({ type: "button", class: "win2k-button", ...attrs, onclick }, text);
}
const defaultButton = (text, onclick) =>
  pushButton(text, onclick, { class: "win2k-button win2k-default", "data-dialog-default": "" });
function okCancel(okText, onOk, onCancel = () => closeDialog()) {
  return [defaultButton(okText, onOk), pushButton("Cancel", onCancel)];
}
function buttonRow(...buttons) {
  return div({ class: "win2k-buttons dlg-buttons dlg-buttons-right" }, buttons);
}
function groupBox(title, ...children) {
  return fieldset({ class: "win2k-groupbox win2k-group" }, legend(title), children);
}
function labelled(field, text) {
  return [label({ for: field.id }, text), field];
}
/** A check box or radio button and its caption. */
function checkRow(box, text) {
  return div({ class: "win2k-label win2k-check" }, box, label({ for: box.id }, text));
}
/** Whole-field parse: "2x" is not 2, and "07" is 7. */
function parseWholeInt(raw) {
  const text = String(raw).trim();
  return /^[+-]?\d+$/.test(text) ? parseInt(text, 10) : NaN;
}
/** A numeric box and its last good value. Enter fires no 'change' first, so the
 * default button reads every field again. */
function numberField(id, name, value, width, errorId, lo, hi) {
  return {
    name,
    value,
    lo,
    hi,
    el: dialogField(id, String(value), width, {
      inputmode: "numeric",
      "aria-describedby": errorId,
      "aria-invalid": "false",
    }),
  };
}
/** The number typed into `field`. For a bad one the message names the field and
 * its range, the last good value comes back into the box and the result is null,
 * as in parse_int_field of the FLTK interface. */
function readNumber({ el, name, value, lo, hi }, errorEl) {
  const n = parseWholeInt(el.value);
  if (n >= lo && n <= hi) {
    el.setAttribute("aria-invalid", "false");
    return n;
  }
  const range = hi === Infinity ? ` ${lo} or more` : Number.isNaN(n) ? "" : ` from ${lo} to ${hi}`;
  setError(errorEl, `Enter a number${range} for ${name}.`);
  el.setAttribute("aria-invalid", "true");
  el.value = String(value);
  el.focus();
  return null;
}
function keepNumber(field, n) {
  field.value = n;
  field.el.value = String(n);
}

// The 48 basic colors of the Windows color dialog, row by row.
const BASIC_COLORS = (
  "ff8080 ffff80 80ff80 00ff80 80ffff 0080ff ff80c0 ff80ff ff0000 ffff00 80ff00 00ff40 00ffff 0080c0 8080c0 ff00ff " +
  "804040 ff8040 00ff00 008080 004080 8080ff 800040 ff0080 800000 ff8000 008000 008040 0000ff 0000a0 800080 8000ff " +
  "400000 804000 004000 004040 000080 000040 400040 400080 000000 808000 808040 808080 408080 c0c0c0 400040 ffffff"
).split(" ");
function showColorDialog(msg) {
  const initial = "#" + (msg.initial & 0xffffff).toString(16).padStart(6, "0");
  const colorInput = input({
    type: "color",
    id: "color-picker",
    class: "win2k-color",
    value: initial,
    oninput: () => markSwatch(),
  });
  const swatches = BASIC_COLORS.map((hex) =>
    button({
      type: "button",
      class: "win2k-swatch color-swatch",
      role: "radio",
      style: "background-color:#" + hex,
      "aria-label":
        "Red " +
        parseInt(hex.slice(0, 2), 16) +
        ", green " +
        parseInt(hex.slice(2, 4), 16) +
        ", blue " +
        parseInt(hex.slice(4), 16),
      onclick: (e) => {
        colorInput.value = "#" + hex;
        markSwatch(e.currentTarget);
      },
    }),
  );
  // The dialog has two pairs of equal colors, so the one that was clicked is marked.
  function markSwatch(clicked?: any) {
    const chosen = clicked || swatches[BASIC_COLORS.indexOf(colorInput.value.slice(1))];
    swatches.forEach((el, i) => {
      el.setAttribute("aria-checked", el === chosen ? "true" : "false");
      el.tabIndex = el === (chosen || swatches[0]) ? 0 : -1;
      if (el === clicked && document.activeElement !== el) swatches[i].focus();
    });
  }
  markSwatch();
  const answer = (color) => {
    if (sendMessage({ type: "color_selected", color }, "The color was not chosen.")) hideDialog();
  };
  // Escape and the close button answer ChooseColor too, with no color.
  const cancelColor = () => answer(-1);
  showDialog(
    "Color",
    div(
      div({ id: "basic-colors-label" }, "Basic colors:"),
      div(
        {
          class: "win2k-swatches color-grid",
          role: "radiogroup",
          "aria-labelledby": "basic-colors-label",
          onkeydown: (e) => {
            const step = { ArrowRight: 1, ArrowLeft: -1, ArrowDown: 8, ArrowUp: -8 }[e.key];
            const next = swatches[swatches.indexOf(e.target) + step];
            if (!step) return;
            e.preventDefault();
            next?.click();
          },
        },
        swatches,
      ),
      div({ class: "color-custom" }, label({ for: "color-picker" }, "Color:"), colorInput),
      buttonRow(okCancel("OK", () => answer(parseInt(colorInput.value.slice(1), 16)), cancelColor)),
    ),
    true,
  );
  dialogCancel = cancelColor;
}

function openFileDialog(msg) {
  const isSave = msg.mode === "save";
  const dlgAction = isSave ? "Save" : "Open";
  let currentPath = msg.path || "Desktop";
  const pathHistory = [];
  const filenameInput = input({
    type: "text",
    id: "dialog_filename",
    class: "win2k-edit win2k-field",
    dir: "auto",
    "aria-describedby": "dialog-name-error",
    "aria-invalid": "false",
  });
  const nameErrorEl = errorBox("dialog-name-error");
  filenameInput.addEventListener("input", hideNameError);
  function showNameError(text) {
    setError(nameErrorEl, text);
    filenameInput.setAttribute("aria-invalid", "true");
    filenameInput.focus();
  }
  function hideNameError() {
    setError(nameErrorEl, "");
    filenameInput.setAttribute("aria-invalid", "false");
  }
  const fileListEl = div({
    class: "win2k-listbox comdlg-file-list",
    role: "listbox",
    tabindex: "0",
    "aria-label": "Files",
    "aria-describedby": "file-list-hint",
  });
  const fileListHint = div(
    { id: "file-list-hint", class: "sr-only" },
    "Press Enter on a folder to open it, or on a file to choose it.",
  );
  // A live region, so a screen reader hears which folder arrived.
  const lookInLabel = div({
    id: "dialog-lookin",
    class: "win2k-edit win2k-field comdlg-lookin",
    dir: "auto",
    role: "status",
    "aria-labelledby": "dialog-lookin-label",
    style: `background-image:url("${icon("folder16")}")`,
  });
  // The guest sends descriptions such as "Text files (*.txt)": the pattern is
  // in the text, and activeFilter reads it from there.
  const filterOptions = (msg.filters?.length ? msg.filters : ["All Files (*.*)"]).map((f) => option(f));
  const ftSel = select({ id: "dialog_filetype", class: "win2k-select win2k-edit" }, ...filterOptions);
  let listFolders = msg.folders || [];
  let listFiles = msg.files || [];
  // While a listing is on its way the list is empty: a file of the old folder
  // under the new name would be the wrong one.
  let listingPending = false;
  const toolbarButton = (title, name, onclick) =>
    button(
      { type: "button", class: "win2k-tool comdlg-toolbar-btn", title, "aria-label": title, onclick },
      picture(icon(name), 16),
    );
  const backBtn = toolbarButton("Go To Last Folder Visited", "back16", navigateBack);
  const upBtn = toolbarButton("Up One Level", "up16", navigateUp);
  // The guest browses drive_c/Desktop, so of the places Windows lists only
  // that one has something behind it.
  const desktopPlace = button(
    {
      type: "button",
      class: "win2k-place comdlg-place-item",
      dir: "auto",
      onclick: () => {
        if (currentPath !== "Desktop") navigateTo("Desktop");
      },
    },
    picture(icon("desktop"), 32),
    span("Desktop"),
  );

  /** Show the current folder in "Look in", the toolbar and the places bar. */
  function updateLocation() {
    // The name of the folder, as Windows shows it, with the path in the
    // tooltip: two folders can have the same name.
    const parts = currentPath.split("/");
    lookInLabel.textContent = parts[parts.length - 1] || currentPath;
    lookInLabel.title = currentPath;
    const atRoot = currentPath === "Desktop";
    backBtn.disabled = pathHistory.length === 0;
    upBtn.disabled = atRoot;
    desktopPlace.classList.toggle("active", atRoot);
    if (atRoot) desktopPlace.setAttribute("aria-current", "true");
    else desktopPlace.removeAttribute("aria-current");
  }
  // The row of each name. A folder can hold thousands of files, so a selection
  // looks its row up here and does not search the list.
  const itemEls = new Map();
  let selectedItemEl = null;
  function markSelected(el) {
    if (selectedItemEl === el) return;
    for (const [row, on] of [
      [selectedItemEl, false],
      [el, true],
    ]) {
      if (!row) continue;
      row.classList.toggle("selected", on);
      row.setAttribute("aria-selected", on ? "true" : "false");
    }
    selectedItemEl = el;
  }
  function selectFile(f) {
    filenameInput.value = f;
    hideNameError();
    markSelected(itemEls.get(f));
  }
  let fileOpenSent = false;
  function openSelectedFile() {
    // The second click of a double click and its dblclick both come here.
    if (fileOpenSent) return;
    const f = filenameInput.value.trim();
    if (!f) {
      showNameError(isSave ? "Type a file name to save." : "Type a file name to open.");
      return;
    }
    hideNameError();
    if (
      !sendMessage(
        { type: "open_file", filename: f, dir: currentPath },
        `Not connected. The file was not ${isSave ? "saved" : "opened"}.`,
        showNameError,
      )
    )
      return;
    fileOpenSent = true;
    hideDialog();
  }
  function navigateTo(newPath, record = true) {
    if (record) pathHistory.push(currentPath);
    currentPath = newPath;
    updateLocation();
    filenameInput.value = "";
    hideNameError();
    listFolders = [];
    listFiles = [];
    // Without a connection no listing comes, so there is nothing to wait for.
    listingPending = sendMessage({ type: "browse_directory", path: newPath }, "The folder was not opened.");
    renderFileList();
  }
  function openFolder(name) {
    navigateTo(currentPath + "/" + name);
  }
  function navigateBack() {
    if (pathHistory.length > 0) navigateTo(pathHistory.pop(), false);
  }
  function navigateUp() {
    const parts = currentPath.split("/");
    if (parts.length > 1) navigateTo(parts.slice(0, -1).join("/"));
  }
  // Compiled when the choice changes, not once for each of the names.
  let filterSource = null;
  let filterRegexps = [];
  function activeFilter() {
    const value = ftSel.value || "";
    if (value === filterSource) return filterRegexps;
    filterSource = value;
    const paren = /\(([^)]*)\)/.exec(value);
    filterRegexps = (
      paren
        ? paren[1]
            .split(";")
            .map((p) => p.trim())
            .filter(Boolean)
        : []
    ).map(
      (p) =>
        new RegExp(
          "^" +
            p
              .normalize("NFC")
              .toLowerCase()
              .replace(/[.+^${}()|[\]\\]/g, "\\$&")
              .replace(/\*/g, ".*")
              .replace(/\?/g, ".") +
            "$",
        ),
    );
    return filterRegexps;
  }
  /** Whether a name passes the chosen "Files of type": one of the patterns in
   * its parentheses, as in "Text files (*.txt;*.asc)". Without any, every name
   * does. */
  function filterMatches(name) {
    const patterns = activeFilter();
    const lower = name.normalize("NFC").toLowerCase();
    return patterns.length === 0 || patterns.some((re) => re.test(lower));
  }
  function renderFileList() {
    itemEls.clear();
    selectedItemEl = null;
    const files = listFiles.filter(filterMatches);
    const note = listingPending
      ? "Reading this folder…"
      : listFolders.length + files.length > 0
        ? ""
        : listFiles.length === 0
          ? "This folder is empty."
          : "No files match the selected type.";
    // A folder is a place and not a file, so no filter hides it.
    fileListEl.replaceChildren(
      ...(note
        ? [div({ class: "comdlg-empty" }, note)]
        : [
            ...listFolders.map((f) => FileRow(f, "folder", openFolder)),
            ...files.map((f) => FileRow(f, "file", openFile)),
          ]),
    );
  }
  function openFile(name) {
    selectFile(name);
    openSelectedFile();
  }
  /** One name in the list. A second click on the selected row opens it. */
  function FileRow(name, type, open) {
    const item = div(
      {
        class: "file-item",
        role: "option",
        tabindex: "-1",
        "aria-selected": "false",
        dir: "auto",
        "data-name": name,
        "data-type": type,
        onclick: () => (selectedItemEl === item ? open : selectFile)(name),
        ondblclick: () => open(name),
      },
      picture(icon(type + "16"), 16),
      span({ class: "file-item-name" }, name),
    );
    itemEls.set(name, item);
    return item;
  }
  // Left and Right go to the next column; the other keys are in onListKey.
  fileListEl.addEventListener("keydown", (e) => {
    const rows = [...itemEls.values()];
    const at = rows.indexOf(e.target);
    if (at < 0 || (e.key !== "ArrowLeft" && e.key !== "ArrowRight")) return;
    e.preventDefault();
    e.stopPropagation();
    const column = rows.filter((row) => row.offsetLeft === rows[0].offsetLeft).length;
    rows[at + (e.key === "ArrowRight" ? column : -column)]?.focus();
  });
  ftSel.addEventListener("change", renderFileList);
  window._fileDialogUpdate = (folders, files, path) => {
    if (path !== undefined) currentPath = path;
    listingPending = false;
    listFolders = folders || [];
    listFiles = files || [];
    renderFileList();
    updateLocation();
  };
  renderFileList();
  updateLocation();
  showDialog(
    isSave ? "Save As" : "Open",
    div(
      { class: "comdlg-body" },
      div(
        { class: "comdlg-toolbar-row" },
        div({ id: "dialog-lookin-label" }, isSave ? ["Save ", u("i"), "n:"] : ["Look ", u("i"), "n:"]),
        lookInLabel,
        backBtn,
        upBtn,
      ),
      div({ class: "win2k-places comdlg-places-bar" }, desktopPlace),
      fileListEl,
      fileListHint,
      div(
        { class: "comdlg-fields" },
        label({ for: "dialog_filename" }, "File ", u("n"), "ame:"),
        filenameInput,
        defaultButton(dlgAction, () => {
          // The name of a folder opens the folder.
          const val = filenameInput.value.trim();
          if (itemEls.get(val)?.dataset.type === "folder") openFolder(val);
          else openSelectedFile();
        }),
        nameErrorEl,
        label({ for: "dialog_filetype" }, isSave ? ["Save as ", u("t"), "ype:"] : ["Files of ", u("t"), "ype:"]),
        ftSel,
        pushButton("Cancel", () => closeDialog()),
      ),
    ),
    true,
  );
}

function openFontDialog(msg) {
  const fonts = [
    "Arial",
    "Arial Black",
    "Comic Sans MS",
    "Courier New",
    "Fixedsys",
    "Georgia",
    "Impact",
    "Lucida Console",
    "Microsoft Sans Serif",
    "MS Sans Serif",
    "Palatino Linotype",
    "System",
    "Tahoma",
    "Terminal",
    "Times New Roman",
    "Trebuchet MS",
    "Verdana",
  ];
  const styles = ["Regular", "Italic", "Bold", "Bold Italic"];
  const sizes = [8, 9, 10, 11, 12, 14, 16, 18, 20, 22, 24, 26, 28, 36, 48, 72];
  let selFont = msg.face || "Lucida Console";
  let selSize = msg.size || 10;
  // Index into `styles`: bit 0 is italic, bit 1 is bold.
  let selStyle = (msg.bold ? 2 : 0) + (msg.italic ? 1 : 0);
  const isBold = () => selStyle >= 2;
  const isItalic = () => selStyle % 2 === 1;
  const fontErrorEl = errorBox("font-error");
  const errorAttrs = { "aria-describedby": "font-error", "aria-invalid": "false" };
  const fontInput = dialogField("fontdlg-font-input", selFont, "100%", errorAttrs);
  const styleInput = dialogField("fontdlg-style-input", styles[selStyle], "100%", errorAttrs);
  const sizeInput = dialogField("fontdlg-size-input", String(selSize), "100%", { ...errorAttrs, inputmode: "numeric" });
  const inputs = [fontInput, styleInput, sizeInput];
  function markInvalid(el) {
    for (const x of inputs) x.setAttribute("aria-invalid", x === el ? "true" : "false");
  }
  function hideFontError() {
    setError(fontErrorEl, "");
    markInvalid(null);
  }
  const previewEl = div(
    { class: "win2k-sample fontdlg-preview", role: "img", "aria-label": "Font preview" },
    "AaBbYyZz",
  );
  function updatePreview() {
    previewEl.style.fontFamily = "'" + selFont + "', sans-serif";
    previewEl.style.fontSize = Math.min(selSize, 48) + "pt";
    previewEl.style.fontWeight = isBold() ? "bold" : "normal";
    previewEl.style.fontStyle = isItalic() ? "italic" : "normal";
    previewEl.setAttribute(
      "aria-label",
      "Preview in " + selFont + (isBold() ? " Bold" : "") + (isItalic() ? " Italic" : "") + ", " + selSize + " point",
    );
  }
  function selectListItem(listEl, value) {
    for (const el of listEl.children) {
      const on = el.textContent === String(value);
      el.classList.toggle("selected", on);
      el.setAttribute("aria-selected", on ? "true" : "false");
      // The next arrow key starts from here.
      if (on) {
        listEl.setAttribute("aria-activedescendant", el.id);
        el.scrollIntoView({ block: "nearest" });
      }
    }
  }
  /** A list under its box. The list keeps the focus: see makeListboxKey. */
  function fontList(key, name, items, inputEl, choose) {
    const listEl = div({ class: "win2k-listbox fontdlg-list", role: "listbox", tabindex: "0", "aria-label": name });
    const pick = (el) => {
      const value = el.textContent;
      choose(value);
      inputEl.value = value;
      selectListItem(listEl, value);
      updatePreview();
    };
    listEl.addEventListener("keydown", makeListboxKey(listEl, pick));
    van.add(
      listEl,
      items.map((item) =>
        div(
          {
            id: "fontdlg-" + key + "-" + String(item).replace(/[^A-Za-z0-9_-]/g, ""),
            class: "win2k-listbox-item fontdlg-list-item",
            role: "option",
            tabindex: "-1",
            onclick: (e) => pick(e.currentTarget),
          },
          String(item),
        ),
      ),
    );
    return listEl;
  }
  const fontListEl = fontList("font", "Font", fonts, fontInput, (v) => {
    selFont = v;
  });
  const styleListEl = fontList("style", "Font style", styles, styleInput, (v) => {
    selStyle = styles.indexOf(v);
  });
  const sizeListEl = fontList("size", "Size", sizes, sizeInput, (v) => {
    selSize = parseInt(v, 10);
  });
  // A box is read when it changes and again by OK, since Enter fires no
  // 'change' first. A bad entry is named, and the last good one comes back.
  function refuse(inputEl, value, text) {
    inputEl.value = String(value);
    setError(fontErrorEl, text);
    markInvalid(inputEl);
    inputEl.focus();
    return false;
  }
  function accept(listEl, value) {
    hideFontError();
    selectListItem(listEl, value);
    updatePreview();
    return true;
  }
  function readFont() {
    const face = fontInput.value.trim();
    if (!face) return refuse(fontInput, selFont, "Type a font name.");
    selFont = face;
    return accept(fontListEl, face);
  }
  function readSize() {
    const n = parseWholeInt(sizeInput.value);
    if (!(n >= 1 && n <= 72)) return refuse(sizeInput, selSize, "Enter a size from 1 to 72.");
    selSize = n;
    return accept(sizeListEl, n);
  }
  function readStyle() {
    const i = styles.indexOf(styleInput.value.trim());
    if (i < 0)
      return refuse(
        styleInput,
        styles[selStyle],
        "Choose a style: " + styles.join(", ") + ". Restored " + styles[selStyle] + ".",
      );
    selStyle = i;
    return accept(styleListEl, styles[i]);
  }
  for (const [inputEl, read] of [
    [fontInput, readFont],
    [sizeInput, readSize],
    [styleInput, readStyle],
  ]) {
    inputEl.addEventListener("change", read);
    inputEl.addEventListener("input", hideFontError);
  }
  function onOK() {
    if (
      readFont() &&
      readSize() &&
      readStyle() &&
      sendMessage(
        { type: "font_chosen", face: selFont, size: selSize, bold: isBold(), italic: isItalic() },
        "The font was not chosen.",
      )
    )
      hideDialog();
  }
  updatePreview();
  showDialog(
    "Font",
    div(
      { class: "fontdlg-body" },
      div(labelled(fontInput, "Font:"), fontListEl),
      div(labelled(styleInput, "Font style:"), styleListEl),
      div(labelled(sizeInput, "Size:"), sizeListEl),
      div({ class: "dlg-buttons-column" }, okCancel("OK", onOK)),
      fontErrorEl,
      groupBox("Sample", previewEl),
    ),
    true,
  );
  // Before the dialog takes the focus: this names the active row of each list.
  selectListItem(fontListEl, selFont);
  selectListItem(styleListEl, styles[selStyle]);
  selectListItem(sizeListEl, String(selSize));
}

function showPrintDialog(msg) {
  const minPage = msg.min || 1;
  const maxPage = msg.max || 100;
  const from = numberField("print-from-input", "From", msg.from || 1, "48px", "print-range-error", minPage, maxPage);
  const to = numberField("print-to-input", "To", msg.to || 1, "48px", "print-range-error", minPage, maxPage);
  const copies = numberField("print-copies-input", "Copies", msg.copies || 1, "48px", "print-range-error", 1, 999);
  const rangeError = errorBox("print-range-error");
  function refreshRangeError() {
    const bad = from.value > to.value;
    setError(rangeError, bad ? 'The "To" page cannot be before the "From" page.' : "");
    for (const field of [from, to]) field.el.setAttribute("aria-invalid", bad ? "true" : "false");
    if (bad) from.el.focus();
    return bad;
  }
  function updateField(field) {
    const n = readNumber(field, rangeError);
    if (n !== null) keepNumber(field, n);
    return n !== null;
  }
  const fields = [from, to, copies];
  for (const field of fields)
    field.el.addEventListener("change", () => {
      if (updateField(field)) refreshRangeError();
    });
  function sendPrint() {
    // Read every field before the first refusal, so each bad one is marked.
    if (!fields.map(updateField).every(Boolean) || refreshRangeError()) return;
    if (
      sendMessage(
        { type: "print_chosen", from: from.value, to: to.value, copies: copies.value },
        "The print settings were not sent.",
      )
    )
      hideDialog();
  }
  showDialog(
    "Print",
    div(
      { class: "printdlg-body" },
      groupBox(
        "Print range",
        div({ class: "dlg-row" }, labelled(from.el, "From:"), labelled(to.el, "To:")),
        div(`Enter page numbers from ${minPage} to ${maxPage}.`),
      ),
      groupBox("Copies", div({ class: "dlg-row" }, labelled(copies.el, "Number of copies:"))),
      rangeError,
      buttonRow(okCancel("Print", sendPrint)),
    ),
    true,
  );
}

function showPageSetupDialog(msg) {
  const margins = ["left", "top", "right", "bottom"].map((side) =>
    numberField(
      "ps-" + side + "-input",
      side[0].toUpperCase() + side.slice(1),
      msg[side] ?? 1000,
      "64px",
      "ps-margin-error",
      0,
      Infinity,
    ),
  );
  const marginError = errorBox("ps-margin-error");
  const paperW = msg.paperW || 8500,
    paperH = msg.paperH || 11000;
  let orientation = msg.orientation || 0;
  // A small page with the margins as a dotted line, drawn from what is typed.
  const pageArea = div();
  const page = div({ class: "win2k-paper pagesetup-page", "aria-hidden": "true" }, pageArea);
  function drawPage() {
    const [w, h] = orientation ? [paperH, paperW] : [paperW, paperH];
    const scale = 96 / Math.max(w, h, 1);
    setSize(page, Math.round(w * scale), Math.round(h * scale));
    pageArea.style.inset = [1, 2, 3, 0].map((i) => Math.min(48, Math.round(margins[i].value * scale)) + "px").join(" ");
  }
  function readMargin(field) {
    const n = readNumber(field, marginError);
    if (n === null) return n;
    setError(marginError, "");
    keepNumber(field, n);
    drawPage();
    return n;
  }
  for (const field of margins) field.el.addEventListener("change", () => readMargin(field));
  function sendPageSetup() {
    const values = [];
    for (const field of margins) {
      // Stop here, or the next good field would hide the message.
      const n = readMargin(field);
      if (n === null) return;
      values.push(n);
    }
    const [left, top, right, bottom] = values;
    if (
      sendMessage(
        { type: "page_setup_chosen", left, top, right, bottom, paperW, paperH, orientation },
        "The page setup was not sent.",
      )
    )
      hideDialog();
  }
  const landscapeChk = input({
    type: "checkbox",
    class: "win2k-checkbox",
    id: "ps-landscape",
    checked: !!msg.orientation,
    onchange: (e) => {
      orientation = e.target.checked ? 1 : 0;
      drawPage();
    },
  });
  drawPage();
  showDialog(
    "Page Setup",
    div(
      { class: "pagesetup-body" },
      div({ class: "pagesetup-preview" }, page),
      groupBox("Orientation", checkRow(landscapeChk, "Landscape")),
      groupBox(
        `Margins (${msg.units || "0.001 in"})`,
        div(
          { class: "pagesetup-margins" },
          margins.map((field) => labelled(field.el, field.name + ":")),
        ),
      ),
      marginError,
      buttonRow(okCancel("OK", sendPageSetup)),
    ),
    true,
  );
}

function openFindDialog(msg) {
  const isReplace = msg.mode === "replace";
  // Beside the boxes: a one-line box drops a line break the guest put in the
  // text, but the search keeps it until the text is edited.
  let findText = msg.findText || "";
  let replaceText = msg.replaceText || "";
  const findInput = dialogField("find-input", findText, "100%", { "aria-describedby": "find-error" });
  const replaceInput = dialogField("replace-input", replaceText, "100%", {
    oninput: (e) => {
      replaceText = e.target.value;
    },
  });
  const matchCaseCheck = input({ type: "checkbox", class: "win2k-checkbox", id: "find-match-case" });
  const searchUp = input({ type: "radio", class: "win2k-radio", name: "find-dir", id: "find-up" });
  const findError = errorBox("find-error");
  findInput.addEventListener("input", () => {
    findText = findInput.value;
    setError(findError, "");
    findInput.setAttribute("aria-invalid", "false");
  });
  function sendFindAction(action) {
    if (action !== "close" && findText === "") {
      setError(findError, "Type the text to find.");
      findInput.setAttribute("aria-invalid", "true");
      findInput.focus();
      return false;
    }
    return sendMessage(
      {
        type: "find_action",
        action,
        findText,
        replaceText,
        matchCase: matchCaseCheck.checked,
        searchDown: !searchUp.checked,
      },
      "The command was not sent.",
    );
  }
  // The dialog is the guest's, so its Cancel button tells the guest.
  function closeFindDialog() {
    if (sendFindAction("close")) hideDialog();
  }
  showDialog(
    isReplace ? "Replace" : "Find",
    div(
      { class: "finddlg-body" },
      div(
        div(
          { class: "finddlg-fields" },
          labelled(findInput, "Find what:"),
          findError,
          isReplace ? labelled(replaceInput, "Replace with:") : [],
        ),
        div(
          { class: "finddlg-options" },
          checkRow(matchCaseCheck, "Match case"),
          isReplace
            ? ""
            : groupBox(
                "Direction",
                div(
                  { class: "dlg-row" },
                  checkRow(searchUp, "Up"),
                  checkRow(
                    input({ type: "radio", class: "win2k-radio", name: "find-dir", id: "find-down", checked: true }),
                    "Down",
                  ),
                ),
              ),
        ),
      ),
      div(
        { class: "dlg-buttons-column" },
        defaultButton("Find Next", () => sendFindAction("find_next")),
        isReplace
          ? [
              pushButton("Replace", () => sendFindAction("replace")),
              pushButton("Replace All", () => sendFindAction("replace_all")),
            ]
          : [],
        pushButton("Cancel", closeFindDialog),
      ),
    ),
    true,
  );
  dialogCancel = closeFindDialog;
  dialogKind = "find";
}

/** Open a dialog the guest knows nothing of: it closes here, without a message. */
function showOwnDialog(title, content) {
  showDialog(title, content, true);
  dialogKind = "own";
  dialogCancel = hideDialog;
}

for (const [k, v] of Object.entries({
  show_color_dialog: showColorDialog,
  open_file_dialog: openFileDialog,
  open_font_dialog: openFontDialog,
  show_print_dialog: showPrintDialog,
  show_page_setup_dialog: showPageSetupDialog,
  open_find_dialog: openFindDialog,
})) {
  DIALOG_BUILDERS.set(k, v);
}

DIALOG_BUILDERS.set("about", () => {
  const row = (name, value) => (value ? [div(name), div({ dir: "auto" }, value)] : []);
  showOwnDialog(
    "About Zine",
    div(
      { class: "aboutdlg-body" },
      div(
        {
          class: "aboutdlg-banner",
          style: `--blocks: url("${wallpaper("#445c04", "#64800a", "#c0dc40", "#8bac0f")}")`,
        },
        picture(icon("zine"), 64),
        div(div({ class: "aboutdlg-name" }, "Zine"), "Runs Win98 and Win2K programs"),
      ),
      div(
        div(
          "Zine runs 32-bit programs of the Win98 and Win2K era on Linux, macOS and in the browser, without Windows or Wine.",
        ),
        div(
          { class: "aboutdlg-copyright" },
          "Copyright \u00a9 2026 Marcel W. Wysocki and Zine contributors. MIT License.",
        ),
        div({ class: "popup-separator" }),
        div(
          { class: "aboutdlg-facts" },
          row("Program:", canvasGuestTitle),
          row("Display:", canvasGuestSize && canvasGuestSize + " pixels"),
        ),
      ),
      buttonRow(defaultButton("OK", hideDialog)),
    ),
  );
});

DIALOG_BUILDERS.set("shut_down", () => {
  const actions = [
    ["Shut down", "Asks the program to close. Zine ends when the program ends.", closeWindow],
    ["Reconnect", "Connects this page to Zine again. The program keeps running.", connect],
  ];
  const what = div({ class: "shutdowndlg-what", id: "shutdown-what" }, actions[0][1]);
  const choice = select(
    {
      id: "shutdown-choice",
      class: "win2k-select win2k-edit",
      "aria-describedby": "shutdown-what",
      onchange: () => {
        what.textContent = actions[choice.selectedIndex][1];
      },
    },
    actions.map(([name]) => option(name)),
  );
  showOwnDialog(
    "Shut Down Zine",
    div(
      { class: "shutdowndlg-body" },
      picture(icon("shutdown"), 32),
      div(label({ for: "shutdown-choice" }, "What do you want Zine to do?"), choice, what),
      buttonRow(
        okCancel(
          "OK",
          () => {
            const [, , run] = actions[choice.selectedIndex];
            hideDialog();
            (run as () => void)();
          },
          hideDialog,
        ),
      ),
    ),
  );
});

/** The keys of a listbox that keeps the focus itself and names its active row
 * with aria-activedescendant: arrows move that row and the selection, Enter and
 * Space hand it to `onPick`. */
function makeListboxKey(listEl, onPick) {
  return (e) => {
    const rows = [...listEl.querySelectorAll('[role="option"]')];
    if (rows.length === 0) return;
    const curId = listEl.getAttribute("aria-activedescendant");
    let at = rows.findIndex((el) => el.id && el.id === curId);
    if (at < 0) at = rows.findIndex((el) => el.classList.contains("selected"));
    if ((e.key === "Enter" || e.key === " ") && at >= 0) {
      e.preventDefault();
      onPick(rows[at]);
      return;
    }
    const target = listKeyTarget(e.key, at, rows.length);
    if (target === undefined) return;
    e.preventDefault();
    const next = rows[clampRow(target, rows.length)];
    listEl.setAttribute("aria-activedescendant", next.id);
    for (const el of rows) {
      const on = el === next;
      el.classList.toggle("selected", on);
      if (el.hasAttribute("aria-selected")) el.setAttribute("aria-selected", on ? "true" : "false");
    }
    next.scrollIntoView({ block: "nearest" });
  };
}

window.__zineDialogsReady = true;
if (window.__zineDialogsLoaded) window.__zineDialogsLoaded();
