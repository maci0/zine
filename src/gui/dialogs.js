'use strict';
// Common-dialog builders, loaded on first use instead of with the shell:
// nothing on the first paint opens a file, font, print, page-setup, find or
// color dialog, so their bytes wait until the guest asks for one.
// app.js loads this chunk on demand (see queueDialogMessage there) and queues
// the asking message until it arrives; a failed chunk is reported in the
// status line, never a silent missing dialog. This file shares app.js's
// classic-script lexical scope (div, sendMessage, showDialog, ...), so it must load
// as a plain script after app.js, never as a module or in isolation.
window.__zineDialogsReady = false;

/** A one-line text box of the host dialogs. */
function dialogField(id, value, width, attrs) {
    return input({type: 'text', class: 'win2k-edit', id, value, style: 'width:' + width + '; min-height:24px;', ...attrs});
}
/** The inline alert a dialog names its bad field in. */
function errorBox(id, text = '') {
    return div({class: 'dlg-error', id, role: 'alert', style: 'display:none;'}, text);
}
function okCancel(okText, onOk) {
    return [
        button({class: 'win2k-button', style: 'min-width:73px;', 'data-dialog-default': '', onclick: onOk}, okText),
        button({class: 'win2k-button', style: 'min-width:73px;', onclick: () => closeDialog()}, 'Cancel'),
    ];
}
function groupBox(title, child, style = '') {
    return fieldset({style: SUNKEN_BORDER + ' margin:0; padding:4px 8px;' + style},
        legend({style: 'font-size:11px; padding:0 4px;'}, title), child);
}
function labelledColumn(field, text) {
    return div({class: 'fontdlg-col'}, label({for: field.id}, text), field);
}
/** Whole-field parse: "2x" is not 2, and "07" is 7. */
function parseWholeInt(raw) {
    const text = String(raw).trim();
    return /^[+-]?\d+$/.test(text) ? parseInt(text, 10) : NaN;
}
/** A numeric box and its last good value. The 'change' handlers only preview:
 * the default button re-reads every field, so typing without leaving the field
 * (Enter) cannot submit stale numbers the user never saw validated. */
function numberField(id, name, value, width, errorId, lo, hi) {
    return { name, value, lo, hi, el: dialogField(id, String(value), width,
        {inputmode: 'numeric', 'aria-describedby': errorId, 'aria-invalid': 'false'}) };
}
/** The number typed into `field`. A bad one names the field and its range,
 * restores the last good value and returns null, as the FLTK twin's
 * parse_int_field does, instead of silently clamping: typing 0 or 500 for a
 * 1..100 page range used to print a different range than the screen showed. */
function readNumber({ el, name, value, lo, hi }, errorEl) {
    const n = parseWholeInt(el.value);
    if (n >= lo && n <= hi) {
        el.setAttribute('aria-invalid', 'false');
        return n;
    }
    const range = hi === Infinity ? ` ${lo} or more` : isNaN(n) ? '' : ` from ${lo} to ${hi}`;
    errorEl.textContent = `Enter a number${range} for ${name}.`;
    errorEl.style.display = 'block';
    el.setAttribute('aria-invalid', 'true');
    el.value = String(value);
    el.focus();
    return null;
}
function keepNumber(field, n) {
    field.value = n;
    field.el.value = String(n);
}

function showColorDialog(msg) {
    const initial = '#' + (msg.initial & 0xFFFFFF).toString(16).padStart(6, '0');
    const colorInput = input({type: 'color', id: 'color-picker', class: 'win2k-color', value: initial,
        style: 'width:100%;'});
    const answer = (color) => {
        if (sendMessage({type: 'color_selected', color}, 'The color was not chosen.')) hideDialog();
    };
    const cancelColor = () => answer(-1);
    const sendColor = () => answer(parseInt(colorInput.value.slice(1), 16));
    showDialog('Choose Color',
        div({style: 'display:flex; flex-direction:column; gap:10px;'},
            label({for: 'color-picker', style: 'font-size:11px;'}, 'Color:'),
            colorInput,
            div({style: 'display:flex; justify-content:flex-end; gap:6px;'},
                button({class: 'win2k-button', 'data-dialog-default': '', onclick: sendColor}, 'OK'),
                button({class: 'win2k-button', onclick: cancelColor}, 'Cancel'))), true);
    // X/Escape must cancel the chooser like its Cancel button:
    // dismissDialog alone sent cancel_dialog, which the
    // blocking ChooseColor also hears, but only while its
    // handler is installed; routing both dismissals through
    // color_selected keeps one answer path. A failed (offline)
    // cancel leaves the dialog up so the choice is not lost.
    dialogCancel = cancelColor;
    setDialogWidth(260);
}

function openFileDialog(msg) {
    const isSave = msg.mode === 'save';
    const dlgTitle = isSave ? 'Save As' : 'Open';
    const dlgAction = isSave ? 'Save' : 'Open';
    let currentPath = msg.path || 'Desktop';
    let pathHistory = [];
    const filenameInput = input({type: 'text', id: 'dialog_filename', class: 'win2k-edit', dir: 'auto',
        'aria-describedby': 'dialog-name-error', 'aria-invalid': 'false'});
    const nameErrorEl = errorBox('dialog-name-error');
    filenameInput.addEventListener('input', hideNameError);
    function showNameError(text) {
        nameErrorEl.textContent = text;
        nameErrorEl.style.display = 'block';
        filenameInput.setAttribute('aria-invalid', 'true');
        filenameInput.focus();
    }
    function hideNameError() {
        nameErrorEl.style.display = 'none';
        filenameInput.setAttribute('aria-invalid', 'false');
    }
    const fileListEl = div({class: 'win2k-edit comdlg-file-list', role: 'listbox', tabindex: '0', 'aria-label': 'Files', 'aria-describedby': 'file-list-hint'});
    const fileListHint = div({id: 'file-list-hint', class: 'sr-only'}, 'Press Enter on a selected folder to open it, or on a selected file to choose it.');
    // The folder name is shown as the "Look in" value; a
    // status role announces it when navigation changes it,
    // so a screen-reader user hears which folder arrived.
    const lookInLabel = div({id: 'dialog-lookin', class: 'win2k-edit comdlg-lookin', dir: 'auto', role: 'status', 'aria-labelledby': 'dialog-lookin-label'});
    // The guest sends filter descriptions ("Text files (*.txt)"),
    // so the pattern lives in the label and narrows the list here.
    const filterOptions = (msg.filters && msg.filters.length > 0)
        ? msg.filters.map(f => option(f))
        : [option('All Files (*.*)')];
    const ftSel = select({id: 'dialog_filetype', class: 'win2k-edit'}, ...filterOptions);
    let listFolders = msg.folders || [];
    let listFiles = msg.files || [];
    // A browse request is in flight: the list must not keep
    // showing the previous folder's entries under the new name,
    // or the user opens a file from the wrong directory.
    let listingPending = false;
    const toolbarButton = (title, picture, onclick) =>
        button({type: 'button', class: 'comdlg-toolbar-btn', title, 'aria-label': title, onclick},
            img({src: "data:image/svg+xml;utf8,<svg viewBox='0 0 16 16' width='16' height='16' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>" + picture + '</svg>', alt: '', width: 16, height: 16}));
    const backBtn = toolbarButton('Go To Last Folder Visited', "  <path d='M10 1L4 8l6 7v-3L7 8l3-4z' fill='%23FFFFFF' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M10 4L7 8l3 4v-1L8 8l2-1z' fill='%23808080'/>", navigateBack);
    const upBtn = toolbarButton('Up One Level', "  <path d='M8 1L2 8h4v7h4V8h4z' fill='%23FFFFFF' stroke='%23404040' stroke-width='1' stroke-linejoin='miter'/> <path d='M8 4L5 8h2v5h2V8h2z' fill='%23D4D0C8'/>", navigateUp);
    // The guest browses drive_c/Desktop, so only that place has
    // a backing path. The other Win2K places are not listed.
    const desktopPlace = button({type: 'button', class: 'comdlg-place-item', title: 'Desktop', dir: 'auto',
        onclick: () => { if (currentPath !== 'Desktop') navigateTo('Desktop'); }},
        img({src: "data:image/svg+xml;utf8,<svg viewBox='0 0 24 24' width='24' height='24' xmlns='http://www.w3.org/2000/svg' shape-rendering='crispEdges'>  <rect x='2' y='2' width='20' height='15' fill='%233A6EA5' stroke='%23404040' stroke-width='1'/> <rect x='3' y='3' width='18' height='11' fill='%230A246A'/> <rect x='3' y='3' width='18' height='1' fill='%232F5D8A'/> <rect x='5' y='6' width='8' height='2' fill='%238BAC0F'/> <path d='M10 17h4v2h-4z' fill='%23D4D0C8' stroke='%23404040' stroke-width='1'/> <path d='M6 20h12v1H6zM6 19h1v2H6zM17 19h1v2h-1z' fill='%23808080'/> <path d='M6 20h1v1H6zM17 20h1v1h-1z' fill='%23FFFFFF'/></svg>", alt: '', width: 24, height: 24}), span('Desktop'));

    function setEnabled(btn, on) {
        btn.style.opacity = on ? '1' : '0.5';
        btn.style.pointerEvents = on ? 'auto' : 'none';
        // A pointer-events-disabled button stays in the tab
        // order and fires on Enter/Space; disable it for real
        // so keyboard and AT see the same state (WCAG 4.1.2).
        btn.disabled = !on;
    }
    /** Show the current folder in "Look in", the toolbar and the places bar. */
    function updateLocation() {
        // Show just the last folder name, like Windows does; the full
        // path goes on the tooltip, since two folders with one name
        // (Desktop/sub and Documents/sub) are otherwise told apart only
        // by leaving and returning.
        const parts = currentPath.split('/');
        lookInLabel.textContent = parts[parts.length - 1] || currentPath;
        lookInLabel.title = currentPath;
        const atRoot = currentPath === 'Desktop';
        setEnabled(backBtn, pathHistory.length > 0);
        setEnabled(upBtn, !atRoot);
        desktopPlace.classList.toggle('active', atRoot);
        // aria-current, not aria-pressed: a place is a navigation
        // target, and pressed belongs to a toggle the same control
        // turns on and off (WCAG 4.1.2).
        if (atRoot) desktopPlace.setAttribute('aria-current', 'true');
        else desktopPlace.removeAttribute('aria-current');
    }
    // The rendered item for each name, and the one carrying the
    // selection. A directory listing can run to thousands of
    // entries, so selecting walks the map rather than querying
    // every row the list holds.
    const itemEls = new Map();
    let selectedItemEl = null;
    function markSelected(el) {
        if (selectedItemEl === el) return;
        if (selectedItemEl) {
            selectedItemEl.classList.remove('selected');
            selectedItemEl.setAttribute('aria-selected', 'false');
        }
        selectedItemEl = el;
        if (el) {
            el.classList.add('selected');
            el.setAttribute('aria-selected', 'true');
        }
    }
    function selectFile(f) {
        filenameInput.value = f;
        hideNameError();
        markSelected(itemEls.get(f));
    }
    let fileOpenSent = false;
    function openSelectedFile() {
        // A double-click's second click and its dblclick both
        // land here; send the choice once, like a launch.
        if (fileOpenSent) return;
        const f = filenameInput.value.trim();
        // An empty name has nothing to open and nothing to
        // explain itself, so say why instead of doing nothing.
        if (!f) { showNameError(isSave
            ? 'Type a file name to save.'
            : 'Type a file name to open.'); return; }
        hideNameError();
        if (!sendMessage({ type: 'open_file', filename: f, dir: currentPath },
            'Not connected. The file was not opened.', showNameError)) return;
        fileOpenSent = true;
        hideDialog();
    }
    function navigateTo(newPath, record = true) {
        if (record) pathHistory.push(currentPath);
        currentPath = newPath;
        updateLocation();
        filenameInput.value = '';
        hideNameError();
        // Show the browse in progress instead of the folder just left.
        listingPending = true;
        listFolders = [];
        listFiles = [];
        renderFileList();
        // Request listing; offline would wait forever.
        if (!sendMessage({ type: 'browse_directory', path: newPath }, 'The folder was not opened.')) {
            listingPending = false;
            renderFileList();
        }
    }
    function openFolder(name) {
        navigateTo(currentPath + '/' + name);
    }
    function navigateBack() {
        if (pathHistory.length === 0) return;
        navigateTo(pathHistory.pop(), false);
    }
    function navigateUp() {
        const parts = currentPath.split('/');
        if (parts.length <= 1) return; // Already at root
        navigateTo(parts.slice(0, -1).join('/'));
    }
    // The patterns depend only on the "Files of type" selection,
    // so they are compiled when it changes instead of once per
    // name. A directory of a few thousand files used to rebuild
    // the same handful of expressions that many times on every
    // filter change and every listing, on the main thread.
    let filterSource = null;
    let filterRegexps = [];
    function activeFilter() {
        const value = ftSel.value || '';
        if (value === filterSource) return filterRegexps;
        filterSource = value;
        const paren = /\(([^)]*)\)/.exec(value);
        filterRegexps = (paren ? paren[1].split(';').map(p => p.trim()).filter(Boolean) : [])
            .map(p => new RegExp('^' + p.normalize('NFC').toLowerCase()
                .replace(/[.+^${}()|[\]\\]/g, '\\$&')
                .replace(/\*/g, '.*')
                .replace(/\?/g, '.') + '$'));
        return filterRegexps;
    }
    /** Does a name pass the active "Files of type" description?
     * The pattern list is the parenthesized part, e.g.
     * "Text files (*.txt;*.asc)". A description without one
     * (or "*.*") shows everything. */
    function filterMatches(name) {
        const patterns = activeFilter();
        if (patterns.length === 0) return true;
        const lower = name.normalize('NFC').toLowerCase();
        return patterns.some(re => re.test(lower));
    }
    function renderFileList() {
        fileListEl.innerHTML = '';
        itemEls.clear();
        selectedItemEl = null;
        if (listingPending) {
            van.add(fileListEl, div({class: 'comdlg-empty'}, 'Reading this folder…'));
            return;
        }
        const files = listFiles.filter(filterMatches);
        if (listFolders.length === 0 && files.length === 0) {
            // An empty folder and a filter that matches nothing are
            // different situations, so they say so.
            van.add(fileListEl, div({class: 'comdlg-empty'},
                listFiles.length === 0
                    ? 'This folder is empty.'
                    : 'No files match the selected type.'));
            return;
        }
        // Folders are places, not files, so a filter never hides them.
        listFolders.forEach(f => addRow(f, 'folder', folderIconSrc, openFolder));
        files.forEach(f => addRow(f, 'file', fileIconSrc, openFile));
    }
    function openFile(name) {
        selectFile(name);
        openSelectedFile();
    }
    /** One name in the list; the second click on the selected row opens it. */
    function addRow(name, type, iconSrc, open) {
        const item = div({
            class: 'file-item',
            role: 'option',
            tabindex: '-1',
            'aria-selected': 'false',
            dir: 'auto',
            'data-name': name,
            'data-type': type,
            title: 'Select, then click again (or double-click) to open ' + name,
            onclick: () => (selectedItemEl === item ? open : selectFile)(name),
            ondblclick: () => open(name),
        }, img({src: iconSrc, alt: '', width: 16, height: 16}), span({class: 'file-item-name'}, name));
        van.add(fileListEl, item);
        itemEls.set(name, item);
    }
    ftSel.addEventListener('change', renderFileList);
    window._fileDialogUpdate = function(folders, files, path) {
        if (path !== undefined) currentPath = path;
        listingPending = false;
        listFolders = folders || [];
        listFiles = files || [];
        renderFileList();
        updateLocation();
    };
    renderFileList();
    updateLocation();
    showDialog(dlgTitle,
        div({class: 'comdlg-body'},
            div({class: 'comdlg-toolbar-row'},
                div({id: 'dialog-lookin-label'}, 'Look ', u('i'), 'n:'),
                lookInLabel,
                div({class: 'comdlg-toolbar-btns'},
                    backBtn,
                    upBtn)),
            div({class: 'comdlg-main'},
                div({class: 'comdlg-places-bar'},
                    desktopPlace),
                fileListEl, fileListHint),
            div({class: 'comdlg-bottom-row'},
                label({for: 'dialog_filename'}, 'File ', u('n'), 'ame:'),
                filenameInput,
                button({class: 'win2k-button', 'data-dialog-default': '', onclick: () => {
                    // If a folder name is typed, navigate into it
                    const val = filenameInput.value.trim();
                    const folderItem = itemEls.get(val);
                    if (folderItem && folderItem.dataset.type === 'folder') {
                        openFolder(val);
                        return;
                    }
                    openSelectedFile();
                }}, dlgAction)),
            nameErrorEl,
            div({class: 'comdlg-bottom-row'},
                label({for: 'dialog_filetype'}, isSave ? ['Save as ', u('t'), 'ype:'] : ['Files of ', u('t'), 'ype:']),
                ftSel,
                button({class: 'win2k-button', onclick: () => closeDialog()}, 'Cancel'))), true
    );
    setDialogWidth(475);
}

function openFontDialog(msg) {
    const fonts = [
        'Arial', 'Arial Black', 'Comic Sans MS', 'Courier New',
        'Fixedsys', 'Georgia', 'Impact', 'Lucida Console',
        'Microsoft Sans Serif', 'MS Sans Serif', 'Palatino Linotype',
        'System', 'Tahoma', 'Terminal', 'Times New Roman',
        'Trebuchet MS', 'Verdana'
    ];
    const styles = ['Regular', 'Italic', 'Bold', 'Bold Italic'];
    const sizes = [8, 9, 10, 11, 12, 14, 16, 18, 20, 22, 24, 26, 28, 36, 48, 72];
    let selFont = msg.face || 'Lucida Console';
    let selSize = msg.size || 10;
    // Index into `styles`: bit 0 is italic, bit 1 is bold.
    let selStyle = (msg.bold ? 2 : 0) + (msg.italic ? 1 : 0);
    const isBold = () => selStyle >= 2;
    const isItalic = () => selStyle % 2 === 1;
    const fontErrorEl = errorBox('font-error');
    const errorAttrs = {'aria-describedby': 'font-error', 'aria-invalid': 'false'};
    const fontInput = dialogField('fontdlg-font-input', selFont, '160px', errorAttrs);
    const styleInput = dialogField('fontdlg-style-input', styles[selStyle], '100px', errorAttrs);
    const sizeInput = dialogField('fontdlg-size-input', String(selSize), '50px', {...errorAttrs, inputmode: 'numeric'});
    function showFontError(text, el) {
        fontErrorEl.textContent = text;
        fontErrorEl.style.display = 'block';
        [fontInput, styleInput, sizeInput].forEach(x => x.setAttribute('aria-invalid', x === el ? 'true' : 'false'));
        el.focus();
    }
    function hideFontError() {
        fontErrorEl.style.display = 'none';
        [fontInput, styleInput, sizeInput].forEach(x => x.setAttribute('aria-invalid', 'false'));
    }
    const previewEl = div({class: 'fontdlg-preview', role: 'img', 'aria-label': 'Font preview', style: 'min-height:60px;'}, 'AaBbYyZz');
    function updatePreview() {
        previewEl.style.fontFamily = "'" + selFont + "', sans-serif";
        previewEl.style.fontSize = Math.min(selSize, 48) + 'pt';
        previewEl.style.fontWeight = isBold() ? 'bold' : 'normal';
        previewEl.style.fontStyle = isItalic() ? 'italic' : 'normal';
        // The sample glyphs alone name nothing for a reader who cannot
        // see the rendering (WCAG 1.1.1); the label carries the choice.
        previewEl.setAttribute('aria-label', 'Preview in ' + selFont + (isBold() ? ' Bold' : '') + (isItalic() ? ' Italic' : '') + ', ' + selSize + ' point');
    }
    function selectListItem(listEl, value) {
        listEl.querySelectorAll('.fontdlg-list-item').forEach(el => {
            const on = el.textContent === String(value);
            el.classList.toggle('selected', on);
            el.setAttribute('aria-selected', on ? 'true' : 'false');
            if (on) {
                // Keep the activedescendant in step with the
                // chosen row, from typing or pointer as well
                // as arrows, so the next arrow starts there.
                listEl.setAttribute('aria-activedescendant', el.id);
                el.scrollIntoView({block: 'nearest'});
            }
        });
    }
    // The options carry aria-activedescendant via
    // the listbox container: keyboard focus stays on the
    // listbox and arrows move the active descendant, which
    // is the pattern the file list above uses through
    // onListKey. Enter picks the option under the descendant.
    function fontList(key, name, width, items, inputEl, choose) {
        const listEl = div({class: 'fontdlg-list', role: 'listbox', tabindex: '0', 'aria-label': name, style: 'width:' + width + ';'});
        const pick = (el) => {
            const value = el.textContent;
            choose(value);
            inputEl.value = value;
            selectListItem(listEl, value);
            updatePreview();
        };
        listEl.addEventListener('keydown', makeListboxKey(listEl, pick));
        van.add(listEl, items.map(item => div({id: 'fontdlg-' + key + '-' + String(item).replace(/[^A-Za-z0-9_-]/g, ''),
            class: 'fontdlg-list-item', role: 'option', tabindex: '-1', onclick: (e) => pick(e.currentTarget)}, String(item))));
        return listEl;
    }
    const fontListEl = fontList('font', 'Font', '160px', fonts, fontInput, (v) => { selFont = v; });
    const styleListEl = fontList('style', 'Font style', '100px', styles, styleInput, (v) => { selStyle = styles.indexOf(v); });
    const sizeListEl = fontList('size', 'Size', '50px', sizes, sizeInput, (v) => { selSize = parseInt(v); });
    sizeInput.addEventListener('change', () => {
        const v = parseWholeInt(sizeInput.value);
        if (v >= 1 && v <= 72) {
            selSize = v; hideFontError();
            selectListItem(sizeListEl, String(v)); updatePreview();
        } else {
            // Name the fix instead of silently reverting:
            // the typed text looked accepted until it vanished.
            showFontError('Enter a size from 1 to 72.', sizeInput);
            sizeInput.value = String(selSize);
        }
    });
    sizeInput.addEventListener('input', hideFontError);
    fontInput.addEventListener('change', () => {
        if (!fontInput.value.trim()) {
            fontInput.value = selFont;
            showFontError('Type a font name.', fontInput);
            return;
        }
        hideFontError();
        selFont = fontInput.value.trim();
        selectListItem(fontListEl, selFont);
        updatePreview();
    });
    // The style box accepts the same four names the list offers;
    // an unknown name reverts, and says so in the shared error
    // region (WCAG 3.3.1, 4.1.3) instead of silently snapping back
    // the way the font and size boxes used to.
    styleInput.addEventListener('change', () => {
        const i = styles.indexOf(styleInput.value.trim());
        if (i < 0) {
            styleInput.value = styles[selStyle];
            showFontError('Choose a style: ' + styles.join(', ') + '. Restored ' + styles[selStyle] + '.', styleInput);
            return;
        }
        hideFontError();
        selStyle = i;
        selectListItem(styleListEl, styles[i]);
        updatePreview();
    });
    styleInput.addEventListener('input', hideFontError);
    function onOK() {
        // Re-read the typed boxes: Enter on OK does not fire
        // 'change' first, so the selection variables alone
        // used to submit the previous font/size the user
        // believed they had replaced.
        const face = fontInput.value.trim();
        if (!face) { showFontError('Type a font name.', fontInput); return; }
        selFont = face;
        const n = parseWholeInt(sizeInput.value);
        if (!(n >= 1 && n <= 72)) {
            sizeInput.value = String(selSize);
            showFontError('Enter a size from 1 to 72.', sizeInput);
            return;
        }
        selSize = n;
        hideFontError();
        const si = styles.indexOf(styleInput.value.trim());
        if (si < 0) {
            showFontError('Choose a style: ' + styles.join(', ') + '.', styleInput);
            return;
        }
        selStyle = si;
        if (sendMessage({ type: 'font_chosen', face: selFont, size: selSize, bold: isBold(), italic: isItalic() },
            'The font was not chosen.')) hideDialog();
    }
    updatePreview();
    showDialog('Font',
        div({class: 'fontdlg-body'},
            div({class: 'fontdlg-col-row'},
                div({class: 'fontdlg-col', style: 'flex:1;'},
                    label({for: 'fontdlg-font-input'}, 'Font:'), fontInput, fontListEl),
                div({class: 'fontdlg-col'},
                    label({for: 'fontdlg-style-input'}, 'Font st' + 'yle:'), styleInput, styleListEl),
                div({class: 'fontdlg-col'},
                    label({for: 'fontdlg-size-input'}, 'Size:'), sizeInput, sizeListEl)),
            fontErrorEl,
            div({style: 'display:flex; gap:8px; align-items:flex-start; margin-bottom:8px;'},
                groupBox('Sample', previewEl, ' flex:1;'),
                div({style: 'display:flex; flex-direction:column; gap:4px;'}, okCancel('OK', onOK)))), true
    );
    setDialogWidth(440);
    // Scroll to initial selections. This also seeds each
    // listbox's aria-activedescendant, which must be set
    // before the dialog takes focus, not 50ms after it.
    selectListItem(fontListEl, selFont);
    selectListItem(styleListEl, styles[selStyle]);
    selectListItem(sizeListEl, String(selSize));
}

function showPrintDialog(msg) {
    const minPage = msg.min || 1;
    const maxPage = msg.max || 100;
    const from = numberField('print-from-input', 'From', msg.from || 1, '50px', 'print-range-error', minPage, maxPage);
    const to = numberField('print-to-input', 'To', msg.to || 1, '50px', 'print-range-error', minPage, maxPage);
    const copies = numberField('print-copies-input', 'Copies', msg.copies || 1, '50px', 'print-range-error', 1, 999);
    const orderError = 'The "To" page cannot be before the "From" page.';
    const rangeError = errorBox('print-range-error', orderError);
    function refreshRangeError() {
        const bad = from.value > to.value;
        rangeError.textContent = orderError;
        rangeError.style.display = bad ? 'block' : 'none';
        from.el.setAttribute('aria-invalid', bad ? 'true' : 'false');
        to.el.setAttribute('aria-invalid', bad ? 'true' : 'false');
        if (bad) from.el.focus();
        return bad;
    }
    function updateField(field) {
        const n = readNumber(field, rangeError);
        if (n !== null) keepNumber(field, n);
        return n !== null;
    }
    const fields = [from, to, copies];
    fields.forEach(field => field.el.addEventListener('change', () => { if (updateField(field)) refreshRangeError(); }));
    function sendPrint() {
        // Every field is read before any refusal, so each bad one is marked.
        if (!fields.map(updateField).every(Boolean) || refreshRangeError()) return;
        if (sendMessage({ type: 'print_chosen', from: from.value, to: to.value, copies: copies.value },
            'The print settings were not sent.')) hideDialog();
    }
    showDialog('Print',
        div({class: 'fontdlg-body'},
            div({class: 'fontdlg-col-row', style: 'align-items:flex-end; gap:10px; padding:8px 0;'},
                fields.map(field => labelledColumn(field.el, field.name + ':'))),
            rangeError,
            div({style: 'display:flex; justify-content:flex-end; gap:8px; margin-top:10px;'}, okCancel('Print', sendPrint))), true
    );
    setDialogWidth(360);
}

function showPageSetupDialog(msg) {
    const margins = ['left', 'top', 'right', 'bottom'].map(side => numberField('ps-' + side + '-input',
        side[0].toUpperCase() + side.slice(1), msg[side] || 1000, '70px', 'ps-margin-error', 0, Infinity));
    const marginError = errorBox('ps-margin-error');
    function readMargin(field) {
        const n = readNumber(field, marginError);
        if (n !== null) marginError.style.display = 'none';
        return n;
    }
    margins.forEach(field => field.el.addEventListener('change', () => {
        const n = readMargin(field);
        if (n !== null) keepNumber(field, n);
    }));
    function sendPageSetup() {
        const values = [];
        for (const field of margins) {
            // Stop at the first bad field: a valid one
            // after it must not hide its error again.
            const n = readMargin(field);
            if (n === null) return;
            values.push(n);
        }
        margins.forEach((field, i) => keepNumber(field, values[i]));
        const [left, top, right, bottom] = values;
        if (sendMessage({ type: 'page_setup_chosen', left, top, right, bottom,
            paperW: msg.paperW || 8500, paperH: msg.paperH || 11000, orientation },
            'The page setup was not sent.')) hideDialog();
    }
    let orientation = msg.orientation || 0;
    // Seeded from the guest orientation: opened unchecked, a landscape setup
    // reaching OK untouched would show portrait with nothing on screen saying so.
    const landscapeChk = input({type: 'checkbox', id: 'ps-landscape', checked: !!msg.orientation, style: 'margin-right:4px;',
        onchange: (e) => { orientation = e.target.checked ? 1 : 0; }});
    showDialog('Page Setup',
        div({class: 'fontdlg-body'},
            div({style: 'font-size:11px; margin-bottom:6px;'}, 'Margins (' + (msg.units || '0.001 in') + '):'),
            div({class: 'fontdlg-col-row', style: 'align-items:flex-end; gap:10px; margin-bottom:10px;'},
                margins.map(field => labelledColumn(field.el, field.name + ':'))),
            marginError,
            div({style: 'font-size:11px; margin-bottom:6px;'}, 'Orientation:'),
            div({style: 'display:flex; align-items:center; gap:6px; margin-bottom:10px;'},
                landscapeChk, label({for: 'ps-landscape'}, 'Landscape')),
            div({style: 'display:flex; justify-content:flex-end; gap:8px;'}, okCancel('OK', sendPageSetup))), true
    );
    setDialogWidth(420);
}

function openFindDialog(msg) {
    const isReplace = msg.mode === 'replace';
    // min-height matches every other host dialog field: the
    // 20px default sat under the 24px target floor (WCAG 2.5.8).
    // win2k-edit like every sibling host-dialog field (file, font, print,
    // page setup): without it these two kept the browser's rounded,
    // unpainted well beside era bevelled buttons and labels.
    // Kept beside the boxes: a line break the guest seeded is dropped by a
    // one-line box, but still searched for until the text is edited.
    let findText = msg.findText || '';
    let replaceText = msg.replaceText || '';
    const findInput = dialogField('find-input', findText, '100%', {'aria-describedby': 'find-error'});
    const replaceInput = dialogField('replace-input', replaceText, '100%',
        {oninput: (e) => { replaceText = e.target.value; }});
    const matchCaseCheck = input({type: 'checkbox', id: 'find-match-case'});
    const searchUp = input({type: 'radio', name: 'find-dir', id: 'find-up'});
    // An empty search used to POST anyway: "Find Next" with
    // no text did nothing visible, so the user could not
    // tell an empty field from a failed search. Name it in
    // place, the way the file/print dialogs do, and keep
    // focus there so typing the text is the next action.
    const findError = errorBox('find-error', 'Type text to find.');
    findInput.addEventListener('input', () => {
        findText = findInput.value;
        findError.style.display = 'none';
        findInput.setAttribute('aria-invalid', 'false');
    });
    function sendFindAction(action) {
        if (action !== 'close' && findText.trim() === '') {
            findError.style.display = 'block';
            findInput.setAttribute('aria-invalid', 'true');
            findInput.focus();
            return false;
        }
        return sendMessage({
            type: 'find_action', action,
            findText, replaceText,
            matchCase: matchCaseCheck.checked, searchDown: !searchUp.checked
        }, 'The command was not sent.');
    }
    // The find dialog is the guest's, so closing it reports a
    // close the way its own Cancel button does.
    function closeFindDialog() {
        if (sendFindAction('close')) hideDialog();
    }
    const textRow = (text, field) => div({style: 'display:flex; align-items:center; gap:8px; margin-bottom:8px;'},
        label({for: field.id, style: 'min-width:80px;'}, text), field);
    const actionButton = (text, onclick, attrs) =>
        button({class: 'win2k-button', style: 'min-width:80px;', ...attrs, onclick}, text);
    showDialog(isReplace ? 'Replace' : 'Find',
        div({style: 'display:flex; gap:12px;'},
            div({style: 'flex:1;'},
                textRow('Find what:', findInput),
                findError,
                isReplace ? textRow('Replace with:', replaceInput) : '',
                div({style: 'display:flex; align-items:center; gap:16px; margin-top:4px;'},
                    div({style: 'display:flex; align-items:center; gap:4px;'}, matchCaseCheck, label({for: 'find-match-case'}, 'Match case')),
                    isReplace ? '' : groupBox('Direction',
                        div({style: 'display:flex; gap:12px;'},
                            div(searchUp, label({for: 'find-up'}, 'Up')),
                            div(input({type: 'radio', name: 'find-dir', id: 'find-down', checked: true}), label({for: 'find-down'}, 'Down')))))),
            div({style: 'display:flex; flex-direction:column; gap:4px;'},
                actionButton('Find Next', () => sendFindAction('find_next'), {'data-dialog-default': ''}),
                isReplace ? [
                    actionButton('Replace', () => sendFindAction('replace')),
                    actionButton('Replace All', () => sendFindAction('replace_all')),
                ] : [],
                actionButton('Cancel', closeFindDialog))), true
    );
    dialogCancel = closeFindDialog;
    setDialogWidth(isReplace ? 420 : 380);
}

window.__zineDialogsReady = true;
if (window.__zineDialogsLoaded) window.__zineDialogsLoaded();
